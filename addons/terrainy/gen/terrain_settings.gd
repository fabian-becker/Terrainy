@tool
extends Node3D

## The settings of a [TerrainGenerator]: what the Inspector shows, what a scene saves, and the
## script-only tuning knobs. It decides what a value may be and reports a change; what a change does
## to the terrain is the generator's part, in the methods under "Hooks".

signal terrain_resized
signal texture_layers_changed

enum CollisionQuality { EXACT, BALANCED, FAST }

const MIN_RESOLUTION := 16
const MAX_RESOLUTION := 4096
## Smallest allowed world-space cell size (meters). Only guards against zero/negative input.
const MIN_CELL_SIZE := 0.05

enum Quality { LOW, BALANCED, HIGH }

const QUALITY_SETTINGS := {
	Quality.LOW: {"lod_pixel_error": 3.0, "lod_levels": 4, "texture_array_size": 1024},
	Quality.BALANCED: {"lod_pixel_error": 1.5, "lod_levels": 3, "texture_array_size": 2048},
	Quality.HIGH: {"lod_pixel_error": 0.75, "lod_levels": 3, "texture_array_size": 4096},
}

## Settings most terrains never need. The Inspector shows them with [member show_advanced], and any
## one of them that is not at its default without it, so nothing hidden changes a terrain.
const ADVANCED_SETTINGS := ["preserve_cell_size", "terrain_resolution", "chunk_size", "auto_update", "min_height",
	"max_height", "view_distance", "cast_shadows", "collision_range", "navigation_mesh_template",
	"navigation_range", "paint_layer_grid", "paint_bundle_path"]

@export_group("Terrain")
## Meters per side (square terrain). Growing it keeps [member cell_size] (see
## [member preserve_cell_size]), so a bigger terrain gets more cells instead of coarser ones.
@export_range(1.0, 65536.0, 0.5, "or_greater", "suffix:m") var terrain_size: float = 256.0:
	set(value):
		value = maxf(value, 1.0)
		if is_equal_approx(value, terrain_size):
			return
		var old := terrain_size
		terrain_size = value
		_retune_sizing()
		_on_sizing_changed(old, paint_layer_grid)
		update_gizmos()

## Meters per grid cell. This is the quality knob: it derives [member terrain_resolution] from
## [member terrain_size], and it is what stays fixed when the terrain is resized. Detail therefore
## never depends on how big the terrain is - only the chunk count does.
@export_range(0.05, 64.0, 0.01, "or_greater", "suffix:m") var cell_size: float = 1.0:
	set(value):
		value = maxf(value, MIN_CELL_SIZE)
		if is_equal_approx(value, cell_size):
			return
		cell_size = value
		if _sizing_lock > 0:
			return
		if _retune_sizing(true):
			request_rebuild()
			terrain_resized.emit()

## Starting height of the composite.
@export var base_height: float = 0.0:
	set(value):
		base_height = value
		request_rebuild()
		update_gizmos()

## Combined into every relief source's seed: the generator owns determinism.
@export var noise_seed: int = 0:
	set(value):
		noise_seed = value
		# The placement RNG is seeded from this seed as well (`scatter_builder.gd`: `hash([noise_seed,
		# scatter.noise_seed])`), so a reseed has to re-scatter even when the composed heights come out
		# identical - the props would otherwise keep the previous seed's transforms forever (IX16).
		# The chunks are only *queued*; the refresh key decides per chunk whether to re-place.
		_setting_changed(&"noise_seed")
		request_rebuild()

## Detail of the drawn surface: how early distant chunks get coarser and how large the terrain's
## textures may be. Heights, collision and navigation are the same at every level; detail of the
## ground itself is [member cell_size]. Sets [member lod_pixel_error], [member lod_levels] and
## [member texture_array_size]; assign those from a script afterwards to fine-tune.
@export var quality: Quality = Quality.BALANCED:
	set(value):
		quality = value
		var settings: Dictionary = QUALITY_SETTINGS[value]
		for key in settings:
			set(key, settings[key])

@export_group("Texturing")
@export var texture_layers: Array[TerrainyTextureLayer] = []:
	set(value):
		var previous: Array = texture_layers.duplicate()
		for layer in texture_layers:
			if layer and layer.layer_changed.is_connected(_on_texture_layer_changed):
				layer.layer_changed.disconnect(_on_texture_layer_changed)
		texture_layers = value
		for layer in texture_layers:
			if layer and not layer.layer_changed.is_connected(_on_texture_layer_changed):
				layer.layer_changed.connect(_on_texture_layer_changed)
		_palette_changed(previous)
		request_rebuild()
		texture_layers_changed.emit()

## Replaces the auto material. A ShaderMaterial still receives the weight-plane uniforms.
@export var custom_material: Material:
	set(value):
		custom_material = value
		_setting_changed(&"custom_material")

@export_group("Collision")
## Collision is always maintained (also in exported builds). Detail of holed chunks' trimesh.
@export var collision_quality: CollisionQuality = CollisionQuality.EXACT:
	set(value):
		collision_quality = value
		_setting_changed(&"collision_quality")

@export_flags_3d_physics var collision_layer: int = 1:
	set(value):
		collision_layer = value
		_setting_changed(&"collision_layer")

@export_flags_3d_physics var collision_mask: int = 1:
	set(value):
		collision_mask = value
		_setting_changed(&"collision_mask")

@export_group("Navigation")
## Auto-rebake the per-chunk navigation regions (debounced) after terrain edits.
@export var navigation_enabled: bool = true:
	set(value):
		navigation_enabled = value
		notify_property_list_changed()
		_setting_changed(&"navigation_enabled")

@export_group("Advanced")
## Show chunk, streaming, sizing and paint settings here. Not saved with the scene.
@export_custom(PROPERTY_HINT_NONE, "", PROPERTY_USAGE_EDITOR) var show_advanced: bool = false:
	set(value):
		show_advanced = value
		notify_property_list_changed()

## Keep [member cell_size] when [member terrain_size] changes: the cell count follows the new
## world size, so 4096 m at 1 m cells means 4096 cells (and 8x more chunks), not 16 m cells.
## Off restores the 0.x fixed-cell-count behaviour, where resizing coarsens the whole terrain.
@export var preserve_cell_size: bool = true:
	set(value):
		if value == preserve_cell_size:
			return
		preserve_cell_size = value
		notify_property_list_changed()
		if value and _retune_sizing():
			request_rebuild()
			terrain_resized.emit()

## Cells per side; the vertex grid is terrain_resolution + 1 samples (256 cells over 256 m =
## 1 m cells). Changing it re-evaluates every configuration; paint layers keep their own grid.
## [member cell_size] is updated to `terrain_size / terrain_resolution`.
@export_range(16, 4096, 1) var terrain_resolution: int = 256:
	set(value):
		value = clampi(value, MIN_RESOLUTION, MAX_RESOLUTION)
		if value == terrain_resolution:
			return
		terrain_resolution = value
		_sync_cell_size()
		if _sizing_lock > 0:
			return
		request_rebuild()
		terrain_resized.emit()

## Cells per chunk side (the stage-7 rebuild unit).
@export_range(8, 1024, 1) var chunk_size: int = 128:
	set(value):
		chunk_size = clampi(value, 8, 1024)
		_setting_changed(&"chunk_size")
		request_rebuild()

## Rebuild automatically after every edit. Off: call [method rebuild_now] / [method force_rebuild] yourself.
@export var auto_update: bool = true

## Final safety clamp of the composite (generator-local meters).
@export var min_height: float = -1000.0:
	set(value):
		min_height = value
		request_rebuild()
		update_configuration_warnings()

## Upper end of the safety clamp (see [member min_height]).
@export var max_height: float = 1000.0:
	set(value):
		max_height = value
		request_rebuild()
		update_configuration_warnings()

## Release chunks farther away than this (meters, measured XZ to the chunk bounds) instead of
## drawing them: mesh, collision shape, navigation mesh and scatter instances are freed, so a large
## terrain only costs what the camera can see. They are rebuilt from the current composition when
## they come back. 0 (default) keeps every chunk resident, which is the pre-streaming behaviour.
@export_range(0.0, 65536.0, 16.0, "or_greater", "suffix:m") var view_distance: float = 0.0:
	set(value):
		view_distance = maxf(value, 0.0)
		_setting_changed(&"view_distance")

## Shadow casting for the chunk meshes. `cast_shadows` is read when a mesh is applied, so changing
## it has to mark the chunks dirty - otherwise the existing meshes keep the old setting until an
## unrelated rebuild re-meshes them.
@export var cast_shadows: GeometryInstance3D.ShadowCastingSetting = GeometryInstance3D.SHADOW_CASTING_SETTING_ON:
	set(value):
		if value == cast_shadows:
			return
		cast_shadows = value
		_mark_all_chunks()

## Physics range in meters from the camera: only chunks inside it keep a collision shape. `0`
## (default) keeps collision for every chunk, which is what 1.x did. A large terrain that only
## needs collision around the player can set this to a few hundred meters and stop paying for
## HeightMapShape3D updates on chunks the player can never reach.
@export_range(0.0, 65536.0, 1.0, "or_greater", "suffix:m") var collision_range: float = 0.0:
	set(value):
		# The applier re-tests every chunk each frame while the range is on, so no extra dirty
		# flag is needed: shapes appear/disappear on the next frame's step.
		collision_range = maxf(value, 0.0)

@export var navigation_mesh_template: NavigationMesh:
	set(value):
		navigation_mesh_template = value
		_setting_changed(&"navigation_mesh_template")

## Bake navigation only within this radius of the LOD camera (or the generator when there is none).
## `0` bakes every chunk, which is the old behaviour - and at 1024 chunks it is ~11 minutes of baking
## at ~1.3 s each. Chunks outside the radius stay dirty and are baked when they come into range.
@export_range(0.0, 65536.0, 1.0, "or_greater", "suffix:m") var navigation_range: float = 0.0

## Paint grid pixels across terrain_size (independent of terrain_resolution).
@export_range(64, 8192, 1) var paint_layer_grid: int = 1024:
	set(value):
		value = clampi(value, 64, 8192)
		if value == paint_layer_grid:
			return
		var old := paint_layer_grid
		paint_layer_grid = value
		_on_sizing_changed(terrain_size, old)

## Explicit bundle path override. Leave empty for the normal behaviour: the referenced bundle
## below, else `res://<scene>_terrainy.tpaint` next to the edited scene.
@export_file("*.tpaint") var paint_bundle_path: String = ""

# --- Saved, not in the Inspector

## The scene's paint bundle, held as a resource reference and not only as a path. A resource
## reference in the `.tscn` is a dependency the exporter follows and the runtime can load; a
## bare path string is neither, which silently dropped all paint from exported builds.
@export_storage var paint_bundle: TerrainPaintBundle = null

## This generator's section key inside the bundle.
@export_storage var paint_section: String = ""

# --- Script-only settings: working defaults, not in the Inspector and not saved ---------------

## Preview only this node's subtree (everything else flat). Never saved with the scene.
var preview_isolate_node: Node3D:
	set(value):
		preview_isolate_node = value
		request_rebuild()

## Largest side, in pixels, of the texture arrays the auto material samples. Larger source textures are downscaled.
var texture_array_size: int = 2048:
	set(value):
		if value == texture_array_size:
			return
		texture_array_size = value
		_setting_changed(&"texture_array_size")
		# The cap sizes the claim planes and the uploaded arrays, so it is part of the plan: a
		# change has to re-plan them. The material alone left the planes at min(old cap,
		# samples) until an unrelated edit forced a compose (IX08).
		request_rebuild()

## Triangle cap for a holed chunk's trimesh collision (0 = no cap; the quality setting decides).
var collision_triangle_budget: int = 0:
	set(value):
		collision_triangle_budget = maxi(value, 0)
		_setting_changed(&"collision_triangle_budget")

## Triangle cap for one navigation bake source (0 = no cap).
var navigation_triangle_budget: int = 0:
	set(value):
		value = maxi(value, 0)
		if value == navigation_triangle_budget:
			return
		navigation_triangle_budget = value
		_setting_changed(&"navigation_triangle_budget")

## Quiet time after the last edit before navigation re-bakes, so a drag bakes once instead of every frame.
var navigation_debounce_ms: int = 600:
	set(value):
		value = clampi(value, 0, 10000)
		if value == navigation_debounce_ms:
			return
		navigation_debounce_ms = value
		_setting_changed(&"navigation_debounce_ms")

## Chunks per side of one navigation region. A region per chunk makes the navigation map re-sync per
## chunk (~0.7 s each even with an instant bake) and floods the editor with gizmos; 4 means one region
## and one bake per 16 chunks, with a quarter of the seams.
var navigation_tile_chunks: int = 4

## Mesh cells per chunk side at LOD 0 (0 = every cell). Collision always uses every cell.
var chunk_resolution: int = 0:
	set(value):
		chunk_resolution = maxi(value, 0)
		_mark_all_chunks()

## Apply brush stamps with the paint_apply compute kernel when a RenderingDevice exists.
var use_gpu_paint: bool = true

## Milliseconds a chunk with a hole waits after the last edit before its triangle collider is
## rebuilt; it keeps its previous collider meanwhile. That collider is the expensive one (about
## 80 ms per 128-cell chunk, half of it on the main thread), so dragging a hole or a field over
## holes rebuilds it once instead of on every step. -1: 300 ms in the editor, immediate in a game.
var collision_settle_ms: int = -1

## Build on worker threads. Off builds on the main thread (simpler to debug, stalls the editor).
var use_multithreading: bool = true

## Recompose only the part of the grid an edit can reach (the changed units' footprints, grown by
## the reach of blurs and slope masks) and splice it into the previous terrain. Byte-identical to a
## full recompose; an edit that reaches most of the grid, reorders units or changes the paint,
## holes, palette or grid falls back to the full compose on its own.
var use_dirty_rect_compose: bool = true

## Worker threads used for the per-chunk jobs (mesh arrays, collision soup, pixel slicing).
## 0 = auto: [method effective_worker_threads] returns OS.get_processor_count() - 1, so the main
## thread keeps a core. Raise it only if the terrain work is the only heavy thing in the frame.
## **Only used while [member use_multithreading] is on**: with it off the chunk pipeline builds on the
## main thread, the count is stored and never read, and an explicit value above 1 is reported once
## (`ChunkApplier.worker_threads_inert` + a warning) instead of taking effect.
var max_worker_threads: int = 0

## Main-thread milliseconds per frame for applying finished chunks (0 = no budget).
var chunk_apply_budget_ms: int = 8

## Milliseconds this frame must still have left before the rebuild tail (material refresh + the
## rebuild report) may run. The tail is one budget unit of its own: if the apply window is spent it
## waits for the next frame, so it never rides on top of a full frame (DESIGN.md §7.4).
var tail_budget_ms: int = 2

## Coarser chunk meshes with camera distance. Collision always uses full resolution.
var enable_lod: bool = true

## Camera distances at which each further LOD level (half the mesh resolution) starts. Only used
## when [member lod_auto] is off.
var lod_distances: PackedFloat32Array = PackedFloat32Array([384.0, 768.0, 1536.0])

## Derive the LOD switch distances from [member cell_size], the camera FOV and the viewport instead
## of using [member lod_distances]: level n starts where one cell still covers
## [member lod_pixel_error] pixels. Keeps LOD sane at any terrain scale (fixed distances made every
## chunk of a 4 km terrain jump straight to the coarsest level).
var lod_auto: bool = true:
	set(value):
		lod_auto = value
		_mark_all_chunks()

## Pixel size a single cell may shrink to before the next (half-resolution) LOD level takes over.
var lod_pixel_error: float = 1.5

## Number of derived LOD levels (each one halves the mesh resolution of the previous level).
var lod_levels: int = 3:
	set(value):
		lod_levels = clampi(value, 1, 4)
		_mark_all_chunks()

## Fraction of a LOD switch distance a chunk must travel *past* the boundary before it changes
## level, and `hysteresis` closer than it before it refines again. Without the margin a camera
## hovering on a switch distance rebuilds the same chunk every frame.
var lod_hysteresis: float = 0.15

## Milliseconds a chunk keeps its LOD level after a change. A camera that crosses a switch distance
## and comes back would otherwise rebuild the same chunk twice - orbiting the demo scene measured
## 326 such flips in 20 s, each one a discarded in-flight build plus a new one. 0 disables the brake.
var lod_cooldown_ms: int = 600:
	set(value):
		lod_cooldown_ms = clampi(value, 0, 5000)

## LOD seam handling: a skirt wall extruded down from every chunk border whose neighbour samples the
## shared edge at a different resolution, so a crack between a fine and a coarse chunk is hidden by
## geometry that belongs to this chunk. Costs a few hundred triangles per affected border.
var seam_skirts: bool = true:
	set(value):
		if value == seam_skirts:
			return
		seam_skirts = value
		_mark_all_chunks()

## Skirt depth in meters; 0 derives it from the cell size and the chunk's LOD step.
var seam_skirt_depth: float = 0.0:
	set(value):
		value = maxf(value, 0.0)
		if is_equal_approx(value, seam_skirt_depth):
			return
		seam_skirt_depth = value
		_mark_all_chunks()

## Print slow-phase warnings with their GDScript backtrace. Formatting a warning in a debug build
## costs a backtrace walk - measured 51.7 ms for a short message and ~115 ms for the rebuild report
## on the reference machine - and the rebuild report is produced inside the frame that closes a
## rebuild. Off in game builds (read `last_rebuild_report` instead), on in the editor.
var debug_diagnostics: bool = false:
	set(value):
		debug_diagnostics = value
		_setting_changed(&"debug_diagnostics")

## Print a one-line report (phase times, counters) after every rebuild.
var debug_logging: bool = false:
	set(value):
		debug_logging = value
		_setting_changed(&"debug_logging")

# --- Hooks: implemented by the generator -----------------------------------------------------

func request_rebuild(_immediate: bool = false) -> void:
	pass

func _mark_all_chunks() -> void:
	pass

## [param setting] changed and needs more (or something else) than a rebuild.
func _setting_changed(_setting: StringName) -> void:
	pass

## `texture_layers` was assigned; [param previous] is the palette that was in effect.
func _palette_changed(_previous: Array) -> void:
	pass

## The terrain size or the paint grid changed.
func _on_sizing_changed(_old_size: float, _old_grid: int) -> void:
	pass

func _on_texture_layer_changed() -> void:
	pass

# --- Inspector and sizing --------------------------------------------------------------------

## [member terrain_resolution] follows from [member terrain_size] / [member cell_size] while
## [member preserve_cell_size] is on, so the inspector shows it read-only then; it stays settable from code.
func _validate_property(property: Dictionary) -> void:
	# Only change Inspector visibility: a hidden setting is still saved.
	var key: String = property["name"]
	if key not in ADVANCED_SETTINGS:
		return
	var show := show_advanced
	match key:
		"terrain_resolution":
			# Derived from the size and the cell size unless the author took it over.
			if preserve_cell_size:
				property["usage"] |= PROPERTY_USAGE_READ_ONLY
			else:
				show = true
		"navigation_mesh_template", "navigation_range":
			show = navigation_enabled and (show or not _is_default(key))
		_:
			show = show or not _is_default(key)
	if not show:
		property["usage"] &= ~PROPERTY_USAGE_EDITOR

func _is_default(key: String) -> bool:
	return get(key) == (get_script() as Script).get_property_default_value(key)

## Guards the three sizing properties (size / cell_size / resolution) against re-entrant derivation.
var _sizing_lock: int = 0
## Suppresses the repeated resolution-clamp warning while the requested cell size stays impossible.
var _resolution_clamp_warned: bool = false

## Re-derive the cell count for the current world size and keep [member cell_size] exact.
## Returns true when the resolution changed. Never emits or requests a rebuild: callers do that, so a
## resize reports once instead of once per derived property. [param force] derives the resolution even
## when [member preserve_cell_size] is off (a direct [member cell_size] edit is always explicit).
func _retune_sizing(force: bool = false) -> bool:
	var wanted := terrain_resolution
	if preserve_cell_size or force:
		var requested := roundi(terrain_size / maxf(cell_size, MIN_CELL_SIZE))
		wanted = clampi(requested, MIN_RESOLUTION, MAX_RESOLUTION)
		if requested > MAX_RESOLUTION and not _resolution_clamp_warned:
			_resolution_clamp_warned = true
			push_warning("[Terrainy] terrain_resolution clamped to %d cells: %.3f m per cell requested, %.3f m used (MAX_RESOLUTION is %d)" % [wanted, cell_size, terrain_size / float(wanted), MAX_RESOLUTION])
		elif requested <= MAX_RESOLUTION:
			_resolution_clamp_warned = false
	var changed := wanted != terrain_resolution
	_sizing_lock += 1
	terrain_resolution = wanted
	cell_size = terrain_size / float(terrain_resolution)
	_sizing_lock -= 1
	return changed

## Pull [member cell_size] from the current size/resolution pair without re-deriving the resolution.
func _sync_cell_size() -> void:
	_sizing_lock += 1
	cell_size = terrain_size / float(terrain_resolution)
	_sizing_lock -= 1
