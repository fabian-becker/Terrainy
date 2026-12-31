@tool
extends RefCounted

## Read-only questions about the committed terrain: heights, slope, holes, texture blend, fields,
## and the ground below a node in the stack. [TerrainGenerator] documents each of them where it
## exposes it.

const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const BelowSampler = preload("res://addons/terrainy/gen/eval/below_sampler.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")

var _host = null
var _state = null

func _init(host, state) -> void:
	_host = host
	_state = state

func height_at(world_pos: Vector3) -> float:
	return _host.global_position.y + (local_height_at(Vector2(world_pos.x, world_pos.z))
		if _inside(world_pos) else _host.base_height)

func local_height_at(world_xz: Vector2) -> float:
	if _state.final == null:
		return _host.base_height
	var g: Vector2 = _host.get_grid().sample_of(world_xz)
	return _state.final.sample_bilinear(g.x, g.y)

func height_range_in_rect(world_rect: Rect2) -> Vector2:
	if _state.final == null or _state.grid == null:
		return Vector2.ZERO
	var r: Rect2i = _state.grid.rect_for_world(world_rect, 1).intersection(_state.final.rect)
	if r.size.x <= 0 or r.size.y <= 0:
		return Vector2.ZERO
	return _state.final.extract(r).min_max()

func normal_at(world_pos: Vector3, eps: float) -> Vector3:
	eps = maxf(eps, 0.001)
	var hl := height_at(world_pos - Vector3(eps, 0, 0))
	var hr := height_at(world_pos + Vector3(eps, 0, 0))
	var hd := height_at(world_pos - Vector3(0, 0, eps))
	var hu := height_at(world_pos + Vector3(0, 0, eps))
	return Vector3((hl - hr) / (2.0 * eps), 1.0, (hd - hu) / (2.0 * eps)).normalized()

func slope_deg_at(world_pos: Vector3) -> float:
	var map = _state.final
	if map == null or _state.grid == null:
		return 0.0
	var g: Vector2 = _state.grid.sample_of(Vector2(world_pos.x, world_pos.z))
	var inv2c: float = 0.5 / maxf(_state.grid.cell, 0.0001)
	var dx: float = (map.sample_bilinear(g.x + 1.0, g.y) - map.sample_bilinear(g.x - 1.0, g.y)) * inv2c
	var dz: float = (map.sample_bilinear(g.x, g.y + 1.0) - map.sample_bilinear(g.x, g.y - 1.0)) * inv2c
	return rad_to_deg(atan(sqrt(dx * dx + dz * dz)))

func hole_at(world_pos: Vector3) -> bool:
	if _state.holes == null:
		return false
	var grid = _host.get_grid()
	var g: Vector2 = grid.sample_of(Vector2(world_pos.x, world_pos.z))
	if g.x < 0 or g.y < 0 or g.x > grid.samples - 1 or g.y > grid.samples - 1:
		return false
	return _state.holes.sample_bilinear(g.x, g.y) >= 0.5

func texture_blend_at(world_pos: Vector3) -> Dictionary:
	var out := {}
	if _state.palette_capture.is_empty():
		return out
	var slope := acos(clampf(normal_at(world_pos, 1.0).y, 0.0, 1.0))
	var claims := PackedFloat32Array()
	var add := PackedFloat32Array()
	var sup := PackedFloat32Array()
	var world: Rect2 = _host.get_terrain_world_rect()
	var planes: Dictionary = _state.planes
	var uv := Vector2((world_pos.x - world.position.x) / world.size.x, (world_pos.z - world.position.y) / world.size.y)
	if planes.get("has_claims", false) and int(planes.get("size", 0)) > 0:
		for img in planes["claims"]:
			claims.append(_sample_plane(img, uv).r)
	if planes.get("has_modulation", false):
		for img in planes["modulation"]:
			var texel := _sample_plane(img, uv)
			add.append(texel.r)
			sup.append(texel.g)
	var w := MaterialBuilder.blend_weights(_state.palette_capture, height_at(world_pos), slope, claims, add, sup)
	for i in w.size():
		out[i] = w[i]
	return out

func fields_at(world_pos: Vector3) -> Array[TerrainFieldNode]:
	var out: Array[TerrainFieldNode] = []
	if _state.plan == null:
		return out
	for unit in _state.plan.all_units():
		if unit.kind != CompositionPlan.UnitKind.FIELD:
			continue
		var weight: float = unit.snap.weight_at(world_pos.x, world_pos.z)
		if weight > 0.0 and unit.mask != null:
			# Slope/elevation masks need the real height AND the real slope: passing 0 deg made a
			# slope mask never match in the query API (the same snapshot matches it during the compose).
			weight *= unit.mask.value_at(world_pos.x, world_pos.z,
				height_at(world_pos) - _host.global_position.y, slope_deg_at(world_pos))
		if weight > 0.0:
			var node := instance_from_id(unit.node_id) as TerrainFieldNode
			if node:
				out.append(node)
	return out

# --- The ground below a node -----------------------------------------------------------------

## False while there is no ground to report: before the first rebuild, and while the committed
## composition is one isolated node.
func knows_ground_below() -> bool:
	return _state.plan != null and _state.procedural != null and _host.preview_isolate_node == null

func heights_below(node: Node, world_points: PackedVector3Array) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(world_points.size())
	var gy: float = _host.global_position.y
	out.fill(gy + _host.base_height)
	if _state.plan == null or _state.procedural == null or world_points.is_empty():
		return out
	var anchor := _stack_anchor(node)
	var grid = _state.grid
	if anchor == null or grid == null or var_to_str(grid.signature()) != _state.eval_grid_signature:
		return _heights_at(world_points)
	var before := {}
	_composables_before(_host, anchor, before)
	var global_node: bool = anchor is TerrainComposableNode and anchor.space == TerrainTypes.Space.GLOBAL
	var lower = BelowSampler.lower_plan(_state.plan, before, global_node)
	var inside := PackedInt32Array()
	var points := PackedVector2Array()
	for i in world_points.size():
		if _inside(world_points[i]):
			inside.append(i)
			points.append(Vector2(world_points[i].x, world_points[i].z))
	var heights := BelowSampler.sample(lower, _state.eval_cache, grid, points, _host.base_height,
		_host.min_height, _host.max_height)
	if heights.size() != points.size():
		return _heights_at(world_points)
	for k in inside.size():
		out[inside[k]] = gy + heights[k]
	return out

## Mark the routes the terrain has moved under; returns how many there are.
func refresh_route_markers() -> int:
	if not knows_ground_below():
		return 0
	var stale := 0
	for unit in _state.plan.all_units():
		if unit.kind != CompositionPlan.UnitKind.FIELD:
			continue
		var field := instance_from_id(unit.node_id) as TerrainFieldNode
		if field != null and field.is_inside_tree() and field.has_laid_route() and field.update_route_stale():
			stale += 1
	return stale

# --- Helpers ---------------------------------------------------------------------------------

func _inside(world_pos: Vector3) -> bool:
	var w: Rect2 = _host.get_terrain_world_rect()
	return world_pos.x >= w.position.x and world_pos.z >= w.position.y \
		and world_pos.x <= w.end.x and world_pos.z <= w.end.y

func _heights_at(world_points: PackedVector3Array) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	for point in world_points:
		out.append(height_at(point))
	return out

static func _sample_plane(img: Image, uv: Vector2) -> Color:
	var s := img.get_size()
	return img.get_pixelv(Vector2i(clampi(int(uv.x * s.x), 0, s.x - 1), clampi(int(uv.y * s.y), 0, s.y - 1)))

## The node the stack is cut in front of for [param node]: its topmost composable ancestor below
## the generator (or itself), else [param node] as it is (a plain folder). Null for a node that
## is not below the generator.
func _stack_anchor(node: Node) -> Node:
	if node == null or not is_instance_valid(node) or node == _host or not _host.is_ancestor_of(node):
		return null
	var anchor := node
	var at := node
	while at != _host:
		if at is TerrainComposableNode:
			anchor = at
		at = at.get_parent()
	return anchor

## Collect into [param out] (node id -> true) every composable node that comes before
## [param anchor] in scene order, the way the plan scan walks the tree. True once the anchor is
## reached; its own subtree is not entered.
static func _composables_before(node: Node, anchor: Node, out: Dictionary) -> bool:
	for child in node.get_children():
		if child == anchor:
			return true
		if child is TerrainGenerator:
			continue
		if child is TerrainComposableNode:
			out[child.get_instance_id()] = true
		if _composables_before(child, anchor, out):
			return true
	return false
