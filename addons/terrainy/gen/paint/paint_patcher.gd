@tool
extends RefCounted

## Keeps the committed terrain in step with the paint between two rebuilds: a stroke recomposes only
## the rect it touched, a texture stroke only its part of the control planes. It also keeps the books
## that let the next rebuild stay on the dirty-rect path, and pins texture strokes to their palette
## layer before the palette moves.

const PaintStage = preload("res://addons/terrainy/gen/paint/paint_stage.gd")
const ControlMaps = preload("res://addons/terrainy/gen/build/control_maps.gd")
const HeightRange = preload("res://addons/terrainy/gen/eval/height_range.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")

var _host = null
var _state = null

func _init(host, state) -> void:
	_host = host
	_state = state

# --- Palette addressing ----------------------------------------------------------------------

## Index of [param layer] in the composed palette (authored `texture_layers` first, then the
## contribution-owned layers the plan appended). -1 when it is not part of it.
func palette_index_of(layer: TerrainyTextureLayer) -> int:
	if layer == null:
		return -1
	var index: int = _host.texture_layers.find(layer)
	return index if index >= 0 else _state.palette.find(layer)

## The palette layer at [param index], or null when nothing is allocated there. Authored layers
## occupy the first slots, contribution-owned layers come after them.
func palette_layer_at(index: int) -> TerrainyTextureLayer:
	if index < 0:
		return null
	if index < _host.texture_layers.size():
		return _host.texture_layers[index]
	if index < _state.palette.size():
		return _state.palette[index] as TerrainyTextureLayer
	return null

func palette_size() -> int:
	return maxi(_state.palette.size(), _host.texture_layers.size())

## Pin every index-addressed TEXTURE paint layer to the palette resource its index names right now,
## so the next palette edit moves the slots and leaves the strokes on their own layers (IX07).
## [param previous] is the palette that was in effect before a `texture_layers` assignment (empty
## when the palette is being introduced, e.g. a scene load).
func pin_texture_bindings(layers: Array, previous: Array = []) -> void:
	var pinned := 0
	for layer in layers:
		if int(layer.kind) != TerrainPaintLayer.PaintKind.TEXTURE or layer.texture_layer != null:
			continue
		var index: int = layer.texture_layer_index
		var target = previous[index] if index >= 0 and index < previous.size() else palette_layer_at(index)
		if target is TerrainyTextureLayer and layer.pin_texture_layer(target):
			pinned += 1
	if pinned > 0:
		# The resolved index may have moved, which is part of the paint signature.
		_state.invalidate_paint()

# --- Strokes ---------------------------------------------------------------------------------

## [param layer] announced a change. Its revision stays pending until a stroke rect reports it (see
## [member TerrainState.paint_unrected]).
func layer_announced(layer: TerrainPaintLayer) -> void:
	_state.paint_unrected[layer.layer_uid] = layer.revision

## Strokes since the last commit: `{valid, rect, struct}` -- whether the stroked grid rect is all
## that changed in the paint, that rect, and the committed paint setup it is relative to. Not valid
## while a layer announced a data revision that no stroke rect accounted for (`set_data`, `clear`).
func dirty_state() -> Dictionary:
	return {"valid": _state.paint_dirty_valid and _state.paint_unrected.is_empty(),
		"rect": _state.paint_dirty, "struct": _state.paint_struct_signature}

## Bring the terrain up to date under the changed pixels [param px_rect] of [param layer]. False when
## there is no terrain yet: the first build will include them.
func apply_rect(layer: TerrainPaintLayer, px_rect: Rect2i) -> bool:
	_state.paint_epoch += 1
	if _state.final == null or _state.procedural == null:
		_state.paint_dirty_valid = false
		_host.request_rebuild()
		return false
	var grid = _host.get_grid()
	var world_rect := PaintStage.paint_rect_to_world(px_rect, layer.grid_size(), _host.get_terrain_world_rect())
	var stroked: Rect2i = grid.rect_for_world(world_rect, 2)
	if stroked.size.x > 0 and stroked.size.y > 0:
		_state.paint_dirty = stroked if not _state.paint_dirty.has_area() else _state.paint_dirty.merge(stroked)
	# This rect accounts for the revision the layer announced just before it (an undo), not for an
	# older announcement a stroke has since bumped past.
	if int(_state.paint_unrected.get(layer.layer_uid, -1)) == layer.revision:
		_state.paint_unrected.erase(layer.layer_uid)
	var context: Dictionary = _host.composition_context(grid)
	var layers: Array = []
	for l in _host.get_paint_layers():
		if l.enabled:
			layers.append(l.make_snapshot(context, false))
	match int(layer.kind):
		TerrainPaintLayer.PaintKind.TEXTURE:
			_repaint_planes(world_rect, layers)
		TerrainPaintLayer.PaintKind.MASK:
			# Painted masks can gate fields/modifiers anywhere: recompose.
			_state.paint_dirty_valid = false
			_state.compose_signature = ""
			_host.request_rebuild(true)
		_:
			if stroked.size.x > 0:
				_repaint_heights(stroked, layers)
	_state.paint_signature = ""  # next full rebuild re-runs the paint stage
	return true

func _repaint_heights(grid_rect: Rect2i, layers: Array) -> void:
	var region = PaintStage.apply_region(_state.procedural, _state.grid, layers, grid_rect, _host.get_terrain_world_rect())
	# The compose clamp runs BEFORE the paint stage, so a height stroke could leave the surface outside
	# [min_height, max_height] until the next full rebuild. The repaint region is one stroke rect, so a
	# plain per-sample clamp is enough here (the full-grid path clamps in banded form).
	if _host.min_height > -INF or _host.max_height < INF:
		# The same reading of the pair the compose clamp takes (see [HeightRange]): a repaint must not
		# resolve a swapped range differently from the rebuild that follows it.
		var band := HeightRange.normalised(_host.min_height, _host.max_height)
		var d: PackedFloat32Array = region.data
		for i in d.size():
			d[i] = clampf(d[i], band.x, band.y)
		region.data = d
	_state.final.paste(region)
	_state.final_image.blit_rect(region.to_image(), Rect2i(Vector2i.ZERO, region.rect.size), region.rect.position)
	if _state.plan != null and not _state.plan.holes.is_empty():
		var gen_y: float = _host.global_position.y
		_state.holes = RebuildController.compute_holes(_state.plan.holes, _state.final, _state.grid, gen_y, false)
		_state.nav_holes = RebuildController.compute_holes(_state.plan.holes, _state.final, _state.grid, gen_y, true)
	_host.rebuild_chunks_in(grid_rect)

func _repaint_planes(world_rect: Rect2, layers: Array) -> void:
	var planes: Dictionary = _state.planes
	var palette_count: int = _state.palette_capture.size()
	var world: Rect2 = _host.get_terrain_world_rect()
	var size := ControlMaps.plane_size_for(_state.grid, layers, palette_count, _host.paint_layer_grid,
		_host.texture_array_size)
	var units: Array = planes.get("units", [])
	if size != int(planes.get("size", -1)) or (planes.get("claims", []) as Array).size() != palette_count:
		# `texture_array_size` is the *array size* argument (11th), not `size_override`: passing it as
		# the override forces every plane to the array size even where the composition grid is the
		# documented cap (256 px array over 65 samples gave 256 px planes) and desynchronises the size
		# from `plane_size_for()` that the incremental path below uses.
		var built := ControlMaps.build(_state.grid, world, _state.final, units, _state.unit_weights, layers,
			_state.palette_capture, _host.paint_layer_grid, -1, Rect2i(), _host.texture_array_size)
		built["units"] = units
		_state.set_planes(built)
		_host.update_material()
		return
	var px := world.size.x / float(size)
	var region := Rect2i(Vector2i(((world_rect.position - world.position) / px).floor()) - Vector2i.ONE,
		Vector2i((world_rect.size / px).ceil()) + Vector2i(3, 3))
	var part := ControlMaps.build(_state.grid, world, _state.final, units, _state.unit_weights, layers,
		_state.palette_capture, _host.paint_layer_grid, size, region)
	var area: Rect2i = part["region"]
	var slices := PackedInt32Array()
	var claims: Array = planes["claims"]
	for i in claims.size():
		(claims[i] as Image).blit_rect(part["claims"][i], Rect2i(Vector2i.ZERO, area.size), area.position)
		slices.append(i)
	planes["has_claims"] = planes.get("has_claims", false) or part["has_claims"]
	_host.update_material(slices)
