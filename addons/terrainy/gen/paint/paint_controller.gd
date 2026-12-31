extends RefCounted

## Paint layers: discovery, brush strokes, resampling and `.tpaint` persistence.
##
## Extracted from TerrainGenerator so the node keeps the composition pipeline and this class
## keeps everything about painted *data*. It does not own the recompose: after a stroke it calls
## back into the host, which knows how to rebuild the terrain under the touched rect.
##
## The host is duck-typed (a TerrainGenerator) and must provide:
##
##   properties: terrain_size, paint_layer_grid, paint_section, paint_bundle_path, paint_bundle,
##               use_gpu_paint
##   methods:    get_terrain_world_rect() -> Rect2
##               local_height_at(Vector2) -> float
##               notify_paint_rect_changed(layer, px_rect) -> void
##
## It emits:
##
##   rebuild_requested(immediate)   the host queues a rebuild
##   resample_requested(...)        the host re-emits `paint_resample_requested`

const PaintStamper = preload("res://addons/terrainy/gen/paint/paint_stamper.gd")
const GpuPaint = preload("res://addons/terrainy/gen/build/gpu/gpu_paint.gd")
const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")

const PAINT_SAVE_DEBOUNCE_MS := 1500

signal rebuild_requested(immediate: bool)
signal resample_requested(old_size: float, new_size: float, old_grid: int, new_grid: int)

var _host = null
var _gpu_paint = null
## Brush batches the GPU paint kernel applied. Diagnostics only: [method TerrainGenerator.
## get_diagnostics] reports "paint_used" from this, because `GpuPaint.is_available()` is not use.
var gpu_stamps: int = 0
var _save_due_msec: int = 0
## Painted data that no file holds: set by a stroke / resample, cleared only by a save that reached
## the disk. A failed debounced save used to clear the due stamp and drop `save()`'s return, so a
## tool that paints before the scene has a path lost the whole session without a line of output
## (IX11). The flag is what makes that state visible; the diagnostic is printed once per cause.
var unsaved: bool = false
## Path the last failed save could not write to ("" when the generator has no path at all).
var unsaved_path: String = ""
var last_save_error: Error = OK
## Diagnostics: attempts, failures, and how many of those were reported (one per error + path).
var save_attempts: int = 0
var save_failures: int = 0
var save_reports: int = 0
var _save_reported: String = ""
# Sizing change waiting for the editor's "resample?" answer.
var _sizing_pending: Dictionary = {}
## Strokes refused because the layer addresses a palette slot that does not exist (IX07). One entry
## per layer - the error is loud once, the counter keeps counting.
var refused_strokes: int = 0
var refused_targets: Array = []
## Bundle loads that had to resample (authored at another terrain size / paint grid) and loads of a
## record written before the authoring header existed (IX10). Diagnostics, also read by the tests.
var resampled_bundles: int = 0
var legacy_bundles: int = 0
var _warned_legacy_bundle: bool = false
var _refused_layers: Dictionary = {}

func _init(host) -> void:
	_host = host

# --- Layers ---------------------------------------------------------------------------------

func layers() -> Array:
	var out: Array = []
	for child in _host.get_children():
		if child is TerrainPaintLayer:
			out.append(child)
	return out

func find(layer_name: String) -> TerrainPaintLayer:
	for layer in layers():
		if String(layer.name) == layer_name or layer.layer_uid == layer_name:
			return layer
	return null

func has_painted_layers() -> bool:
	for layer in layers():
		if layer.has_data():
			return true
	return false

func clear_layers() -> void:
	for layer in layers():
		layer.clear()

## Add a paint layer child (editor tool / scripts). Returns it.
func add_layer(kind: int, layer_name: String = "") -> TerrainPaintLayer:
	var layer := TerrainPaintLayer.new()
	layer.kind = kind
	layer.name = layer_name if not layer_name.is_empty() else "Paint%s" % TerrainPaintLayer.PaintKind.keys()[kind].capitalize().replace(" ", "")
	_host.add_child(layer, true)
	if Engine.is_editor_hint() and _host.is_inside_tree() and _host.get_tree().edited_scene_root:
		layer.owner = _host.get_tree().edited_scene_root
	return layer

# --- Strokes --------------------------------------------------------------------------------

## Apply a batch of brush stamps to [param layer] (CPU or GPU kernel) and hand the touched rect
## to the host for a local recompose. Returns the touched paint pixel rect.
##
## A TEXTURE layer whose palette target does not exist is refused here, before a single pixel is
## written: one error per layer, no data, no revision (IX07). The alternative was a stroke that
## lands in the layer, is saved into the `.tpaint`, and never reaches a claim plane.
func apply_stamps(layer: TerrainPaintLayer, stamps: Array) -> Rect2i:
	if layer == null or stamps.is_empty():
		return Rect2i()
	if int(layer.kind) == TerrainPaintLayer.PaintKind.TEXTURE:
		var palette_size: int = _host.palette_size()
		var index: int = layer.resolved_texture_index()
		if index < 0 or index >= palette_size:
			refuse_stroke(layer, index, palette_size)
			return Rect2i()
	var world: Rect2 = _host.get_terrain_world_rect()
	var rect := Rect2i()
	if _host.use_gpu_paint and GpuPaint.is_available():
		if _gpu_paint == null:
			_gpu_paint = GpuPaint.new()
		rect = _gpu_paint.apply_to_layer(layer, stamps, world, _host.local_height_at)
		if rect.size.x > 0 and rect.size.y > 0:
			gpu_stamps += 1
	if rect.size == Vector2i.ZERO:
		rect = PaintStamper.apply_to_layer(layer, stamps, world, _host.local_height_at)
	if rect.size.x <= 0:
		return rect
	layer.revision += 1
	layer.patch_float_cache(rect)
	_host.notify_paint_rect_changed(layer, rect)
	return rect

## Refuse a TEXTURE stroke that addresses a palette slot nothing allocates. One error per target
## (a brush that fires every frame must not spam the console), every refusal counted.
func refuse_stroke(layer: TerrainPaintLayer, index: int, palette_size: int) -> void:
	refuse_target(String(layer.name), layer.layer_uid, index, palette_size)

## The layer-less entry point: the brush refuses before a layer exists (the index names no palette
## entry, so there is nothing to create).
func refuse_target(layer_name: String, uid: String, index: int, palette_size: int) -> void:
	refused_strokes += 1
	var key := uid if not uid.is_empty() else "%s|%d" % [layer_name, index]
	if _refused_layers.has(key):
		return
	_refused_layers[key] = true
	refused_targets.append({"layer": layer_name, "uid": uid, "index": index, "palette": palette_size})
	var label := ("layer '%s'" % layer_name) if not layer_name.is_empty() else "the brush"
	push_error(("Terrainy paint: %s addresses palette layer %d, but the palette has %d entries - "
		+ "the stroke was refused (nothing painted). Re-target it to a palette layer.")
		% [label, index, palette_size])

# --- Resampling -----------------------------------------------------------------------------

## Remember the sizing the first pending change started from. A SECOND property change inside the
## same dialog must not overwrite it: `cancel_paint_resample()` has to roll back to the sizing before
## the first change, not to the last intermediate one (IX29).
func store_pending(old_size: float, old_grid: int) -> void:
	if not _sizing_pending.is_empty():
		return
	_sizing_pending = {"old_size": old_size, "old_grid": old_grid}

func has_pending() -> bool:
	return not _sizing_pending.is_empty()

func pending() -> Dictionary:
	return _sizing_pending

func clear_pending() -> void:
	_sizing_pending = {}

## Resample every paint layer so strokes keep their world XZ anchoring after terrain_size or
## paint_layer_grid changed. interpolation: 0 = bilinear, 1 = nearest.
func resample(old_size: float, old_grid: int, interpolation: int = 0) -> void:
	_sizing_pending = {}
	var new_grid: int = _host.paint_layer_grid
	var new_size: float = _host.terrain_size
	for layer in layers():
		var src: Image = layer.get_data()
		if src == null:
			continue
		var image := resample_image(src, int(layer.kind), old_size, old_grid, new_size, new_grid, interpolation)
		if image == null:
			continue
		layer.set_data(image)
	schedule_save()
	rebuild_requested.emit(false)

## Float channels of a paint image in the layout [method TerrainPaintLayer.get_float_channels]
## returns (one channel, two for HEIGHT_ABSOLUTE).
static func channels_of(image: Image, kind: int) -> Array:
	return TerrainPaintLayer.channels_of(image, kind)

## World-anchored resample of one paint image: (old_size, old_grid) -> (new_size, new_grid). The
## value at a world XZ is preserved, both footprints are centred on the generator. Shared by
## [method resample] (a live resize) and the bundle load (a record authored at another size, IX10).
static func resample_image(src: Image, kind: int, old_size: float, old_grid: int,
		new_size: float, new_grid: int, interpolation: int = 0) -> Image:
	if src == null or old_grid <= 0 or new_grid <= 0:
		return null
	var channels := channels_of(src, kind)
	var out_channels: Array = []
	for _c in channels.size():
		var buf := PackedFloat32Array()
		buf.resize(new_grid * new_grid)
		out_channels.append(buf)
	var old_px := old_size / float(old_grid)
	var new_px := new_size / float(new_grid)
	var old_origin := -old_size * 0.5
	var new_origin := -new_size * 0.5
	for y in new_grid:
		var wz := new_origin + (y + 0.5) * new_px
		var fy := (wz - old_origin) / old_px - 0.5
		for x in new_grid:
			var wx := new_origin + (x + 0.5) * new_px
			var fx := (wx - old_origin) / old_px - 0.5
			if fx < -0.5 or fy < -0.5 or fx > old_grid - 0.5 or fy > old_grid - 0.5:
				continue
			for c in channels.size():
				var v: float
				if interpolation == 1:
					v = channels[c][clampi(int(round(fy)), 0, old_grid - 1) * old_grid + clampi(int(round(fx)), 0, old_grid - 1)]
				else:
					v = Raster.sample_buffer(channels[c], Vector2i(old_grid, old_grid), fx, fy)
				out_channels[c][y * new_grid + x] = v
	var size := Vector2i(new_grid, new_grid)
	if kind == TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE:
		return TerrainPaintLayer.absolute_image(size, out_channels[0], out_channels[1])
	var image := Image.create_from_data(new_grid, new_grid, false, Image.FORMAT_RF, out_channels[0].to_byte_array())
	if kind != TerrainPaintLayer.PaintKind.HEIGHT_DELTA:
		image.convert(Image.FORMAT_R8)
	return image

# --- Persistence ----------------------------------------------------------------------------

func schedule_save() -> void:
	unsaved = true
	_save_due_msec = Time.get_ticks_msec() + PAINT_SAVE_DEBOUNCE_MS
	_host.set_process(true)

func has_pending_save() -> bool:
	return _save_due_msec > 0

## Run the debounced save if it is due. Returns true when the save reached the file.
##
## The due stamp is dropped whether the save worked or not - a failed save must not retry every
## frame - but the failure is kept: [member unsaved] stays set, the error is returned to the caller
## and one error names what is missing. Only a save that writes clears the flag (IX11).
func poll(now_msec: int) -> bool:
	if _save_due_msec == 0 or now_msec < _save_due_msec:
		return false
	return save() == OK

## Report a save that did not reach the disk: sticky flag + one diagnostic per (error, path).
func _report_save_error(err: Error, path: String) -> void:
	last_save_error = err
	unsaved_path = path
	if has_painted_layers():
		unsaved = true
	if err == ERR_FILE_CORRUPT:
		# `_write()` already named the path and the reason (IX09): one message, not two.
		return
	var key := "%d|%s" % [err, path]
	if _save_reported == key:
		return
	_save_reported = key
	save_reports += 1
	if path.is_empty():
		push_error(("Terrainy paint: the stroke could not be saved - this generator has no paint "
			+ "bundle path yet (the scene has never been saved and `paint_bundle_path` is empty), "
			+ "so the paint lives only in memory. Save the scene once and it will be written. "
			+ "(%s)") % error_string(err))
	else:
		push_error(("Terrainy paint: writing '%s' failed with %s, so the paint lives only in "
			+ "memory. The file was left as it is.") % [path, error_string(err)])

## Godot stores resources by UID in exported path fields and in `Resource.resource_path` after a
## `take_over_path()`. A `uid://` string is not a filesystem path: opening `uid://x.tmp` fails
## with ERR_FILE_CANT_OPEN, which made every scene save fail. Resolve it to the real path;
## returns "" when the UID is unknown so the caller can fall back.
static func resolved_path(value: String) -> String:
	if not value.begins_with("uid://"):
		return value
	var id := ResourceUID.text_to_id(value)
	if ResourceUID.has_id(id):
		return ResourceUID.get_id_path(id)
	return ""

## Resolve the bundle path: the explicit override, else the referenced bundle, else derived from
## the edited scene.
func resolve_bundle_path() -> String:
	var explicit := resolved_path(_host.paint_bundle_path)
	if not explicit.is_empty():
		return explicit
	var bundle: TerrainPaintBundle = _host.paint_bundle
	if bundle != null:
		var bundle_path := resolved_path(bundle.resource_path)
		if not bundle_path.is_empty():
			return bundle_path
	var scene_path: String = _host.scene_file_path
	if scene_path.is_empty() and _host.owner:
		scene_path = _host.owner.scene_file_path
	if scene_path.is_empty() and _host.is_inside_tree() and _host.get_tree().edited_scene_root:
		scene_path = _host.get_tree().edited_scene_root.scene_file_path
	if scene_path.is_empty():
		return ""
	return scene_path.get_basename() + "_terrainy.tpaint"

## Write every paint layer into the scene's bundle, MERGING the sections of other generators of the
## same file. Returns OK, or an error when there is nowhere to save.
##
## The file on disk is the truth for every section this generator does not own: it is re-read on
## every save. Re-saving a cached bundle resource instead made the second scene save of a two-
## generator scene delete the other generator's paint (IX09) - the cached copy never saw it. When
## the existing file cannot be read, the save aborts rather than overwriting something it would
## lose.
##
## A save that does not reach the file keeps [member unsaved] set and reports once which path it
## could not write (IX11); only a save that returns OK clears it.
func save() -> Error:
	_save_due_msec = 0
	save_attempts += 1
	var path := resolve_bundle_path()
	var err := _write(path)
	if err == OK:
		unsaved = false
		unsaved_path = ""
		last_save_error = OK
		_save_reported = ""
	else:
		save_failures += 1
		_report_save_error(err, path)
	return err

func _write(path: String) -> Error:
	if path.is_empty():
		return ERR_UNCONFIGURED
	var paint_layers := layers()
	var section := {}
	for layer in paint_layers:
		if layer.has_data():
			section[layer.layer_uid] = TerrainPaintBundle.record_from_layer(layer)
	var bundle: TerrainPaintBundle = _host.paint_bundle
	if FileAccess.file_exists(path):
		var on_disk := TerrainPaintBundle.load_from_file(path)
		if on_disk == null:
			push_error(("Terrainy paint: '%s' exists but is not a readable Terrainy paint bundle "
				+ "(%d bytes). The save was aborted so the file is not overwritten - move it aside "
				+ "to start a new bundle.") % [path, FileAccess.get_file_as_bytes(path).size()])
			return ERR_FILE_CORRUPT
		if bundle == null:
			bundle = on_disk
		else:
			# Adopt the merged view into the resource the scene already references, so the
			# `.tscn` dependency keeps pointing at the same object.
			bundle.sections = on_disk.sections.duplicate(true)
	elif bundle == null:
		if section.is_empty() and paint_layers.is_empty():
			return OK
		bundle = TerrainPaintBundle.new()
	bundle.set_section(_host.paint_section, section)
	# Keep the bundle reachable as a resource, so the `.tscn` stores the `.tpaint` as a
	# dependency instead of a path string the exporter cannot follow.
	if bundle.resource_path != path:
		bundle.take_over_path(path)
	_host.paint_bundle = bundle
	return bundle.save_to_file(path)

## Load this generator's paint layers from the bundle. Missing data leaves layers empty.
##
## The record's authoring header decides how the pixels are placed (IX10): a record captured at
## another terrain size / paint grid is resampled so its strokes keep their world position; a record
## written before the header existed keeps the old rect-verbatim restore and is announced once.
func load() -> void:
	# Prefer the bundle the engine loaded for this scene (it is a resource dependency of the
	# `.tscn`); fall back to reading the resolved path directly.
	var bundle: TerrainPaintBundle = _host.paint_bundle
	var path := ""
	if bundle == null:
		path = resolve_bundle_path()
		if path.is_empty():
			return
		bundle = TerrainPaintBundle.load_from_file(path)
	if bundle == null:
		return
	var section := bundle.get_section(_host.paint_section)
	for layer in layers():
		var record: Dictionary = section.get(layer.layer_uid, {})
		if record.is_empty():
			continue
		var image := TerrainPaintBundle.image_from_record(record)
		if image == null:
			continue
		layer.revision = int(record.get("revision", layer.revision))
		var content: Rect2i = record.get("content_rect", Rect2i(-1, -1, 0, 0))
		_restore_texture_binding(layer, record)
		var authoring := TerrainPaintBundle.authoring_of(record)
		if not authoring.known:
			legacy_bundles += 1
			if not _warned_legacy_bundle:
				_warned_legacy_bundle = true
				push_warning(("Terrainy paint: a bundle record has no authoring size (it was written "
					+ "before the field existed) - its content rect is restored as stored, which "
					+ "only lands correctly if the terrain size and paint grid are unchanged. "
					+ "Resave the scene to record them."))
			layer.set_data(image, content, false)
			continue
		var authored_size := float(authoring.terrain_size)
		var authored_grid := int(authoring.paint_grid)
		# The pixels are the truth about the canvas: a record whose stored grid disagrees with its
		# own image bytes is resampled from the image it actually carries.
		if authored_grid != image.get_width():
			authored_grid = image.get_width()
		if not is_equal_approx(authored_size, _host.terrain_size) or authored_grid != _host.paint_layer_grid:
			var resampled := resample_image(image, int(layer.kind), authored_size, authored_grid,
				_host.terrain_size, _host.paint_layer_grid)
			if resampled != null:
				image = resampled
				content = TerrainPaintLayer.compute_content_rect(image)
				resampled_bundles += 1
				push_warning(("Terrainy paint: layer '%s' was authored at %.1f m / %d px and was "
					+ "resampled to %.1f m / %d px on load so its strokes stay where they were "
					+ "painted.") % [layer.name, authored_size, authored_grid,
					_host.terrain_size, _host.paint_layer_grid])
		layer.set_data(image, content, false)

## Restore a TEXTURE layer's palette binding from its record (IX07). The stored resource path is
## the identity, the display name the fallback, and the index the last resort - an index that is in
## range is adopted as the layer it names *now*, which keeps an old bundle painting the same layer.
func _restore_texture_binding(layer: TerrainPaintLayer, record: Dictionary) -> void:
	if int(layer.kind) != TerrainPaintLayer.PaintKind.TEXTURE:
		return
	var params: Dictionary = record.get("params", {})
	var index := int(params.get("texture_layer_index", layer.texture_layer_index))
	var target: TerrainyTextureLayer = null
	var stored_path := String(params.get("texture_layer_path", ""))
	if not stored_path.is_empty():
		if ResourceLoader.exists(stored_path):
			var resource = load(stored_path)
			if resource is TerrainyTextureLayer:
				target = resource
	target = _palette_layer_named(String(params.get("texture_layer_name", "")), target)
	if target == null:
		target = _host.palette_layer_at(index)
	if target != null:
		layer.pin_texture_layer(target, index)
		return
	layer.texture_layer_index = index
	if index >= _host.palette_size():
		push_warning(("Terrainy paint: layer '%s' addresses palette layer %d, but the palette has "
			+ "%d entries - its strokes will be refused until it is re-targeted.")
			% [layer.name, index, _host.palette_size()])

## The palette layer called [param layer_name], or [param fallback] when there is no unique match.
func _palette_layer_named(layer_name: String, fallback: TerrainyTextureLayer = null) -> TerrainyTextureLayer:
	if layer_name.is_empty():
		return fallback
	var found: TerrainyTextureLayer = null
	for i in _host.palette_size():
		var candidate = _host.palette_layer_at(i)
		if candidate == null or String(candidate.layer_name) != layer_name:
			continue
		if found != null and found != candidate:
			return fallback  # ambiguous: two layers share the name
		found = candidate
	return found if found != null else fallback
