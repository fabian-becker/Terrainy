@tool
extends EditorNode3DGizmoPlugin

## Domain + elevation gizmos (port of the 0.7 gizmo_handle system, generalized to the field
## model).
##
## TerrainFieldNode / TerrainHeightmapNode: footprint outline, full-weight (falloff) outline,
## live profile cross-section, handles for width / depth / height / falloff. Corridors expose
## full width at the two edges, a handle on every route point that slides along the terrain (see
## [RouteTool]) and grade pins on curve-driven routes; a laid route whose terrain has moved under
## it is drawn in a warning colour. TerrainFlattenModifier: footprint on its resolved target
## plane. TerrainHoleNode: volume outline. TerrainGenerator: the `base_height` datum plane.
##
## Gizmos are anchored at the field's resolved elevation, not at node-local y = 0:
## `TerrainFieldNode.elevation_anchor_world_y()` reports where `profile * profile_height` starts
## (on `base_height` for additive blends, the node level for target blends, the route for
## `Curve` corridors). Drawing at 0 left every gizmo buried under the terrain whenever the
## generator had a base height, which made the River (a `Curve` corridor) the only node whose
## gizmo appeared to be "3D aware".

const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const RouteTool = preload("res://addons/terrainy/editor/route_tool.gd")

enum Handle { SIZE_X, SIZE_Z, HEIGHT, FALLOFF, BASE_HEIGHT, EDGE_A, EDGE_B, FIRST_GRADE }
## Route point i has two handles: its grade pin, [constant Handle.FIRST_GRADE] + i (up and down),
## and the point itself, FIRST_POINT + i (along the terrain).
const FIRST_POINT := 4096

# Lift pins clear of the surface and the separate profile-height handle.
const PIN_HEIGHT := 1.5

var undo_redo: EditorUndoRedoManager = null

## Node instance id -> its handle positions (node-local) from the last redraw. The viewport grab
## tool reads them so a press on a handle stays the gizmo's.
var _handle_points := {}

func _init() -> void:
	create_material("domain", Color(0.55, 0.95, 0.6, 0.9))
	create_material("falloff", Color(0.55, 0.95, 0.6, 0.35))
	create_material("profile", Color(1.0, 0.85, 0.35, 0.95))
	create_material("hole", Color(1.0, 0.4, 0.4, 0.9))
	create_material("datum", Color(0.45, 0.7, 1.0, 0.7))
	create_material("stale", Color(1.0, 0.5, 0.25, 0.95))
	create_handle_material("handles")

func _get_gizmo_name() -> String:
	return "terrainyField"

func _has_gizmo(node: Node3D) -> bool:
	return node is TerrainGenerator or node is TerrainFieldNode \
		or node is TerrainModifier or node is TerrainHoleNode or node is TerrainScatterNode

func _add_handles(gizmo: EditorNode3DGizmo, points: PackedVector3Array, material: Material, ids: PackedInt32Array) -> void:
	gizmo.add_handles(points, material, ids)
	var id := gizmo.get_node_3d().get_instance_id()
	var known: PackedVector3Array = _handle_points.get(id, PackedVector3Array())
	known.append_array(points)
	_handle_points[id] = known

## True when [param screen] is within [param radius] pixels of one of [param node]'s handles.
func handle_near(node: Node3D, camera: Camera3D, screen: Vector2, radius: float = 16.0) -> bool:
	var xform := node.global_transform
	for point in _handle_points.get(node.get_instance_id(), PackedVector3Array()):
		var world: Vector3 = xform * point
		if not camera.is_position_behind(world) and camera.unproject_position(world).distance_to(screen) <= radius:
			return true
	return false

func _redraw(gizmo: EditorNode3DGizmo) -> void:
	gizmo.clear()
	var node := gizmo.get_node_3d()
	if _handle_points.size() > 512:
		for id in _handle_points.keys():
			if not is_instance_id_valid(id):
				_handle_points.erase(id)
	_handle_points.erase(node.get_instance_id())
	if node is TerrainGenerator:
		_draw_generator(gizmo, node)
		return
	if node is TerrainHoleNode:
		_draw_hole(gizmo, node)
		return
	if node is TerrainFlattenModifier:
		_draw_flatten(gizmo, node)
		return
	if node is TerrainModifier or node is TerrainScatterNode:
		_draw_mask(gizmo, node)
		return
	var field := node as TerrainFieldNode
	match field.domain_kind:
		TerrainTypes.DomainKind.REGION:
			_draw_region(gizmo, field)
		TerrainTypes.DomainKind.CORRIDOR:
			_draw_corridor(gizmo, field)
		_:
			_draw_global(gizmo, field)

# --- Field domains --------------------------------------------------------------------------

func _draw_region(gizmo: EditorNode3DGizmo, field: TerrainFieldNode) -> void:
	var anchor: float = field.elevation_anchor_world_y()
	_draw_footprint(gizmo, field, field.region_shape, field.region_size, field.domain_falloff, anchor)
	var hx := field.region_size.x * 0.5
	var hz := field.region_size.y * 0.5
	if field.region_shape == TerrainTypes.RegionShape.CIRCLE:
		hx = maxf(field.region_size.x, field.region_size.y) * 0.5
		hz = hx
	var handles := PackedVector3Array([
		_place(field, Vector3(hx, 0, 0), anchor),
		_place(field, Vector3(0, 0, hz), anchor),
	])
	var ids := PackedInt32Array([Handle.SIZE_X, Handle.SIZE_Z])
	if field is TerrainHeightmapNode:
		if field.value_mode == 0 and TerrainTypes.has_elevation(field.blend_mode):
			handles.append(_place(field, Vector3.ZERO, anchor + field.elevation_max))
			ids.append(Handle.HEIGHT)
	elif TerrainTypes.has_elevation(field.blend_mode):
		_draw_profile(gizmo, field, anchor)
		handles.append(_place(field, Vector3.ZERO, anchor + field.profile_height))
		ids.append(Handle.HEIGHT)
	var inner := 1.0 - _full_weight_e(field.domain_falloff)
	handles.append(_place(field, Vector3(-hx * inner, 0, 0), anchor))
	ids.append(Handle.FALLOFF)
	_add_handles(gizmo, handles, get_material("handles", gizmo), ids)

func _draw_global(gizmo: EditorNode3DGizmo, field: TerrainFieldNode) -> void:
	if not TerrainTypes.has_elevation(field.blend_mode) or field is TerrainHeightmapNode:
		return
	var anchor: float = field.elevation_anchor_world_y()
	var bottom := _place(field, Vector3.ZERO, anchor)
	var top := _place(field, Vector3.ZERO, anchor + field.profile_height)
	gizmo.add_lines(PackedVector3Array([bottom, top]), get_material("profile", gizmo))
	_add_handles(gizmo, PackedVector3Array([top]), get_material("handles", gizmo),
		PackedInt32Array([Handle.HEIGHT]))

func _draw_corridor(gizmo: EditorNode3DGizmo, field: TerrainFieldNode) -> void:
	var path := field.get_domain_path_node()
	if path == null or path.curve == null or path.curve.point_count < 2:
		return
	var path_xf: Transform3D = path.global_transform if path.is_inside_tree() else path.transform
	var field_inv: Transform3D = field.global_transform.affine_inverse()
	var length := path.curve.get_baked_length()
	if length <= 0.0:
		return
	# Sample the midpoint exactly so both width handles lie on the drawn edges.
	var steps := 2 * clampi(ceili(length / 4.0), 1, 256)
	var hw := field.domain_width * 0.5
	var has_meters: bool = TerrainTypes.has_elevation(field.blend_mode)
	var amplitude := _corridor_amplitude(field)
	var edge_a := PackedVector3Array()
	var edge_b := PackedVector3Array()
	var center := PackedVector3Array()
	for i in steps + 1:
		var along := float(i) / float(steps)
		var mid: Vector3 = path_xf * path.curve.sample_baked(length * along)
		var side := _corridor_side(path, length * along)
		var anchor: float = field.elevation_anchor_world_y(along)
		var pa := mid + side * hw
		var pb := mid - side * hw
		pa.y = anchor + (field.sample_profile(0.0) * amplitude if has_meters else 0.0)
		pb.y = pa.y
		edge_a.append(field_inv * pa)
		edge_b.append(field_inv * pb)
		if has_meters:
			var pc := mid
			pc.y = anchor + field.sample_profile(1.0) * amplitude
			center.append(field_inv * pc)
	var edges := PackedVector3Array()
	for i in steps:
		edges.append_array([edge_a[i], edge_a[i + 1], edge_b[i], edge_b[i + 1]])
	# A laid route the terrain has moved under: the edges say so, the scene dock says why.
	var stale: bool = field.route_stale and field.has_laid_route()
	gizmo.add_lines(edges, get_material("stale" if stale else "domain", gizmo))
	var middle := steps >> 1
	var handles := PackedVector3Array([edge_a[middle], edge_b[middle]])
	var ids := PackedInt32Array([Handle.EDGE_A, Handle.EDGE_B])
	if has_meters:
		var bed := PackedVector3Array()
		for i in steps:
			bed.append_array([center[i], center[i + 1]])
		gizmo.add_lines(bed, get_material("profile", gizmo))
		var mid_world := _corridor_mid_world(field)
		if mid_world != Vector3.INF:
			var anchor: float = field.elevation_anchor_world_y(0.5)
			var handle_world := Vector3(mid_world.x, anchor + amplitude, mid_world.z)
			handles.append(field_inv * handle_world)
			ids.append(Handle.HEIGHT)
		if field.elevation_origin == TerrainTypes.ElevationOrigin.CURVE:
			var stems := PackedVector3Array()
			var offset := _pin_offset(field, path)
			for i in path.curve.point_count:
				var pin := path_xf * path.curve.get_point_position(i) + Vector3.UP * offset
				stems.append(field_inv * (pin - Vector3.UP * PIN_HEIGHT))
				stems.append(field_inv * pin)
				handles.append(field_inv * pin)
				ids.append(Handle.FIRST_GRADE + i)
			gizmo.add_lines(stems, get_material("profile", gizmo))
	# The route points themselves, where the route has them: these slide along the terrain.
	for i in path.curve.point_count:
		handles.append(field_inv * (path_xf * path.curve.get_point_position(i)))
		ids.append(FIRST_POINT + i)
	_add_handles(gizmo, handles, get_material("handles", gizmo), ids)

## The index of the route point a grade pin or a point handle belongs to.
static func _route_index(handle_id: int) -> int:
	return handle_id - (FIRST_POINT if handle_id >= FIRST_POINT else Handle.FIRST_GRADE)

## The evaluator measures distance in world XZ, regardless of tilt, slope or path scale.
static func _corridor_side(path: Path3D, distance: float) -> Vector3:
	var curve := path.curve
	var before := curve.sample_baked(maxf(0.0, distance - 0.05))
	var after := curve.sample_baked(minf(curve.get_baked_length(), distance + 0.05))
	var side := (path.global_basis * (after - before)).cross(Vector3.UP)
	return Vector3.RIGHT if side.is_zero_approx() else side.normalized()

# Subtractive canyons store a positive depth. Their bed and handle must move down together.
static func _corridor_amplitude(field: TerrainFieldNode) -> float:
	return -field.profile_height if field.blend_mode == TerrainTypes.BlendMode.SUBTRACT else field.profile_height

static func _pin_offset(field: TerrainFieldNode, path: Path3D) -> float:
	var start := path.to_global(path.curve.get_point_position(0))
	return field.elevation_anchor_world_y(0.0) - start.y + field.sample_profile(1.0) * _corridor_amplitude(field) + PIN_HEIGHT

## Cross-section of a region field, from [param anchor] (the profile datum) upward.
func _draw_profile(gizmo: EditorNode3DGizmo, field: TerrainFieldNode, anchor: float) -> void:
	var hx := field.region_size.x * 0.5
	if field.region_shape == TerrainTypes.RegionShape.CIRCLE:
		hx = maxf(field.region_size.x, field.region_size.y) * 0.5
	var lines := PackedVector3Array()
	var steps := 32
	var prev := Vector3.ZERO
	for i in steps * 2 + 1:
		var x := -hx + 2.0 * hx * i / (steps * 2)
		var e := 1.0 - absf(x) / hx
		var h := anchor + field.sample_profile(e) * field.profile_height
		var p := _place(field, Vector3(x, 0, 0), h)
		if i > 0:
			lines.append(prev)
			lines.append(p)
		prev = p
	gizmo.add_lines(lines, get_material("profile", gizmo))

# --- Datum / target planes ------------------------------------------------------------------

func _draw_generator(gizmo: EditorNode3DGizmo, gen: TerrainGenerator) -> void:
	var half := Vector2(gen.terrain_size, gen.terrain_size) * 0.5
	var y := gen.base_height
	var ring := _outline(TerrainTypes.RegionShape.RECTANGLE, half, y)
	var diagonals := PackedVector3Array([
		Vector3(-half.x, y, -half.y), Vector3(half.x, y, half.y),
		Vector3(half.x, y, -half.y), Vector3(-half.x, y, half.y),
	])
	var lines := PackedVector3Array()
	lines.append_array(ring)
	lines.append_array(diagonals)
	gizmo.add_lines(lines, get_material("datum", gizmo))
	_add_handles(gizmo, PackedVector3Array([Vector3(-half.x, y, -half.y)]),
		get_material("handles", gizmo), PackedInt32Array([Handle.BASE_HEIGHT]))

func _draw_flatten(gizmo: EditorNode3DGizmo, mod: TerrainFlattenModifier) -> void:
	var target_y: float = mod.resolve_target_world_y()
	_draw_footprint(gizmo, mod, mod.footprint_shape, mod.footprint_size, mod.falloff, target_y)
	var half := mod.footprint_size * 0.5
	if mod.footprint_shape == TerrainTypes.RegionShape.CIRCLE:
		half = Vector2.ONE * maxf(half.x, half.y)
	# Two diagonals across the footprint make the target plane readable from above.
	gizmo.add_lines(PackedVector3Array([
		_place(mod, Vector3(-half.x, 0, -half.y), target_y),
		_place(mod, Vector3(half.x, 0, half.y), target_y),
		_place(mod, Vector3(half.x, 0, -half.y), target_y),
		_place(mod, Vector3(-half.x, 0, half.y), target_y),
	]), get_material("profile", gizmo))
	var handles := PackedVector3Array([
		_place(mod, Vector3(half.x, 0, 0), target_y),
		_place(mod, Vector3(0, 0, half.y), target_y),
	])
	var ids := PackedInt32Array([Handle.SIZE_X, Handle.SIZE_Z])
	handles.append(_place(mod, Vector3.ZERO, target_y))
	ids.append(Handle.HEIGHT)
	_add_handles(gizmo, handles, get_material("handles", gizmo), ids)

func _draw_hole(gizmo: EditorNode3DGizmo, hole: TerrainHoleNode) -> void:
	var h := hole.size * 0.5
	var lines := PackedVector3Array()
	if hole.hole_shape == TerrainHoleNode.HoleShape.BOX:
		for y in [-h.y, h.y]:
			lines.append_array(_outline(2, Vector2(h.x, h.z), y))
		for c in [Vector2(-h.x, -h.z), Vector2(h.x, -h.z), Vector2(h.x, h.z), Vector2(-h.x, h.z)]:
			lines.append_array([Vector3(c.x, -h.y, c.y), Vector3(c.x, h.y, c.y)])
	else:
		var ys := [-h.y, 0.0, h.y] if hole.hole_shape == TerrainHoleNode.HoleShape.CYLINDER else [0.0]
		for y in ys:
			lines.append_array(_outline(1, Vector2(h.x, h.z), y))
	gizmo.add_lines(lines, get_material("hole", gizmo))
	_add_handles(gizmo, PackedVector3Array([Vector3.RIGHT * h.x, Vector3.BACK * h.z, Vector3.UP * h.y]),
		get_material("handles", gizmo), PackedInt32Array([Handle.SIZE_X, Handle.SIZE_Z, Handle.HEIGHT]))

## Only expose an unambiguous owner-relative region. A stack of scatter masks is not
## necessarily a single patch, and generator-relative masks do not move with the node.
static func _area_mask(node: Node3D) -> TerrainMaskRegion:
	var mask: TerrainMaskRegion
	if node is TerrainScatterNode and node.masks.size() == 1:
		mask = node.masks[0] as TerrainMaskRegion
	elif node is TerrainModifier:
		mask = node.mask as TerrainMaskRegion
	return mask if mask != null and mask.relative_to_owner else null

func _draw_mask(gizmo: EditorNode3DGizmo, node: Node3D) -> void:
	var mask := _area_mask(node)
	if mask == null:
		return
	var xf := mask.local_transform()
	var half := mask.size * 0.5
	if mask.shape == TerrainTypes.RegionShape.CIRCLE:
		half = Vector2.ONE * maxf(half.x, half.y)
	gizmo.add_lines(xf * _outline_local(mask.shape, half), get_material("domain", gizmo))
	var handles := PackedVector3Array([xf * (Vector3.RIGHT * half.x), xf * (Vector3.BACK * half.y)])
	var ids := PackedInt32Array([Handle.SIZE_X, Handle.SIZE_Z])
	var prop := _effect_property(node)
	if not prop.is_empty():
		var origin := _effect_origin(node, mask)
		var axis := Vector3.LEFT if node is TerrainSmoothModifier else Vector3.UP
		var point := origin + axis * float(node.get(prop))
		var pin := node.to_local(point)
		gizmo.add_lines(PackedVector3Array([node.to_local(origin), pin]), get_material("profile", gizmo))
		handles.append(pin)
		ids.append(Handle.HEIGHT)
	_add_handles(gizmo, handles, get_material("handles", gizmo), ids)

static func _effect_property(node: Node3D) -> String:
	if node is TerrainSmoothModifier:
		return "radius"
	if node is TerrainTerraceModifier:
		return "step_height"
	if node is TerrainClampModifier and node.use_max:
		return "max_height"
	if node is TerrainRemapModifier:
		return "output_max"
	return ""

static func _effect_origin(node: Node3D, mask: TerrainMaskRegion) -> Vector3:
	var origin := node.to_global(mask.local_transform().origin)
	if node is TerrainClampModifier or node is TerrainRemapModifier:
		var generator := (node as TerrainModifier).get_generator() as Node3D
		origin.y = generator.global_position.y if generator else 0.0
	return origin

# --- Geometry helpers -----------------------------------------------------------------------

## Normalized coordinate where the falloff curve first reaches full weight.
func _full_weight_e(curve: Curve) -> float:
	if curve == null:
		return 0.0
	var lut := CurveLut.bake(curve)
	for i in lut.size():
		if lut[i] >= 0.99:
			return float(i) / float(lut.size() - 1)
	return 1.0

## Footprint ring in node-local XZ, at local y = 0.
func _outline_local(shape: int, half: Vector2, scale: float = 1.0) -> PackedVector3Array:
	var lines := PackedVector3Array()
	var hx := half.x * scale
	var hz := half.y * scale
	if shape == 2:
		var c := [Vector3(-hx, 0, -hz), Vector3(hx, 0, -hz), Vector3(hx, 0, hz), Vector3(-hx, 0, hz)]
		for i in 4:
			lines.append(c[i])
			lines.append(c[(i + 1) % 4])
		return lines
	if shape == 0:
		var r := maxf(hx, hz)
		hx = r
		hz = r
	var steps := 48
	for i in steps:
		var a := TAU * i / steps
		var b := TAU * (i + 1) / steps
		lines.append(Vector3(cos(a) * hx, 0, sin(a) * hz))
		lines.append(Vector3(cos(b) * hx, 0, sin(b) * hz))
	return lines

## Footprint ring at a local Y (holes are true volumes in node space).
func _outline(shape: int, half: Vector2, y: float, scale: float = 1.0) -> PackedVector3Array:
	var ring := _outline_local(shape, half, scale)
	for i in ring.size():
		var p := ring[i]
		p.y = y
		ring[i] = p
	return ring

## Map a node-local XZ point to a world-height plane, back into node-local space. This keeps
## drawn geometry aligned with the evaluator, which treats elevation as a world-Y scalar.
func _place(node: Node3D, local: Vector3, world_y: float) -> Vector3:
	var xf := node.global_transform
	var w: Vector3 = xf * Vector3(local.x, 0.0, local.z)
	return xf.affine_inverse() * Vector3(w.x, world_y, w.z)

func _place_ring(node: Node3D, ring: PackedVector3Array, world_y: float) -> PackedVector3Array:
	var out := PackedVector3Array()
	for p in ring:
		out.append(_place(node, p, world_y))
	return out

func _draw_footprint(gizmo: EditorNode3DGizmo, node: Node3D, shape: int, size: Vector2,
		falloff: Curve, world_y: float) -> void:
	var half := size * 0.5
	gizmo.add_lines(_place_ring(node, _outline_local(shape, half), world_y), get_material("domain", gizmo))
	var inner := 1.0 - _full_weight_e(falloff)
	if inner < 0.999:
		gizmo.add_lines(_place_ring(node, _outline_local(shape, half, inner), world_y),
			get_material("falloff", gizmo))

func _corridor_mid_world(field: TerrainFieldNode) -> Vector3:
	var path := field.get_domain_path_node()
	if path == null or path.curve == null or path.curve.point_count < 2:
		return Vector3.INF
	var xf: Transform3D = path.global_transform if path.is_inside_tree() else path.transform
	return xf * path.curve.sample_baked(path.curve.get_baked_length() * 0.5)

## Closest point to the mouse ray on the vertical world line through [param point].
## Elevation is a world-Y quantity, so height handles drag along world up, not the node axis.
func _vertical_hit(camera: Camera3D, screen_pos: Vector2, point: Vector3) -> Vector3:
	return _axis_hit(camera, screen_pos, point, Vector3.UP)

static func _axis_hit(camera: Camera3D, screen_pos: Vector2, point: Vector3, axis: Vector3) -> Vector3:
	var origin := camera.project_ray_origin(screen_pos)
	var dir := camera.project_ray_normal(screen_pos)
	var w := origin - point
	var b := axis.dot(dir)
	var denom := 1.0 - b * b
	if absf(denom) < 1e-6:
		return Vector3.INF
	var t := (axis.dot(w) - b * dir.dot(w)) / denom
	return point + axis * t

# --- Handles --------------------------------------------------------------------------------

func _get_handle_name(gizmo: EditorNode3DGizmo, handle_id: int, _secondary: bool) -> String:
	if handle_id >= FIRST_POINT:
		return "Route point %d · slides along the terrain" % (handle_id - FIRST_POINT + 1)
	if handle_id >= Handle.FIRST_GRADE:
		return "Route elevation · point %d" % (handle_id - Handle.FIRST_GRADE + 1)
	match handle_id:
		Handle.EDGE_A, Handle.EDGE_B:
			return "Corridor width"
		Handle.SIZE_X:
			return "Width"
		Handle.SIZE_Z:
			return "Depth"
		Handle.HEIGHT:
			var prop := _effect_property(gizmo.get_node_3d())
			return prop.capitalize() if not prop.is_empty() else "Height"
		Handle.FALLOFF:
			return "Falloff"
		Handle.BASE_HEIGHT:
			return "Base Height"
	return ""

func _get_handle_value(gizmo: EditorNode3DGizmo, handle_id: int, _secondary: bool) -> Variant:
	var node := gizmo.get_node_3d()
	if node is TerrainGenerator:
		return node.base_height
	if node is TerrainHoleNode:
		return node.size
	if node is TerrainFlattenModifier:
		if handle_id == Handle.HEIGHT:
			return node.position if node.target_mode == TerrainFlattenModifier.TargetMode.NODE_HEIGHT else node.target_height
		return node.footprint_size
	if node is TerrainModifier or node is TerrainScatterNode:
		if handle_id == Handle.HEIGHT:
			return node.get(_effect_property(node))
		var mask := _area_mask(node)
		return mask.size if mask else null
	var field := node as TerrainFieldNode
	if handle_id >= Handle.FIRST_GRADE:
		return field.get_domain_path_node().curve.get_point_position(_route_index(handle_id))
	match handle_id:
		Handle.EDGE_A, Handle.EDGE_B:
			return field.domain_width
		Handle.HEIGHT:
			return field.elevation_max if field is TerrainHeightmapNode else field.profile_height
		Handle.FALLOFF:
			return field.domain_falloff.duplicate() if field.domain_falloff else null
	return field.region_size

func _set_handle(gizmo: EditorNode3DGizmo, handle_id: int, _secondary: bool,
		camera: Camera3D, screen_pos: Vector2) -> void:
	var node := gizmo.get_node_3d()
	if node is TerrainGenerator:
		if handle_id != Handle.BASE_HEIGHT:
			return
		var point := Vector3(node.global_position.x,
			node.global_position.y + node.base_height, node.global_position.z)
		var hit := _vertical_hit(camera, screen_pos, point)
		if hit == Vector3.INF:
			return
		node.base_height = snappedf(hit.y - node.global_position.y, 0.01)
		return
	if node is TerrainFlattenModifier:
		_set_flatten_handle(node, handle_id, camera, screen_pos)
		return
	if node is TerrainHoleNode or node is TerrainModifier or node is TerrainScatterNode:
		_drag_area(node, handle_id, camera, screen_pos)
		return
	var field := node as TerrainFieldNode
	if handle_id >= Handle.EDGE_A:
		_drag_corridor(field, handle_id, camera, screen_pos)
		return
	if handle_id == Handle.HEIGHT:
		var anchor: float = field.elevation_anchor_world_y(0.5)
		var point := Vector3(field.global_position.x, anchor, field.global_position.z)
		if field.domain_kind == TerrainTypes.DomainKind.CORRIDOR:
			var mid := _corridor_mid_world(field)
			if mid != Vector3.INF:
				point = Vector3(mid.x, anchor, mid.z)
		var hit := _vertical_hit(camera, screen_pos, point)
		if hit == Vector3.INF:
			return
		var value := snappedf(hit.y - anchor, 0.01)
		if field is TerrainHeightmapNode:
			field.elevation_max = value
		elif field.domain_kind == TerrainTypes.DomainKind.CORRIDOR and field.blend_mode == TerrainTypes.BlendMode.SUBTRACT:
			field.profile_height = -value
		else:
			field.profile_height = value
		return
	var plane := Plane(Vector3.UP, Vector3(0.0, field.elevation_anchor_world_y(), 0.0))
	var hit = plane.intersects_ray(camera.project_ray_origin(screen_pos),
		camera.project_ray_normal(screen_pos))
	if hit == null:
		return
	var local: Vector3 = field.global_transform.affine_inverse() * hit
	match handle_id:
		Handle.SIZE_X, Handle.SIZE_Z:
			var size := field.region_size
			if field.region_shape == TerrainTypes.RegionShape.CIRCLE:
				var r := maxf(Vector2(local.x, local.z).length() * 2.0, 0.1)
				size = Vector2(r, r)
			elif handle_id == Handle.SIZE_X:
				size.x = maxf(absf(local.x) * 2.0, 0.1)
			else:
				size.y = maxf(absf(local.z) * 2.0, 0.1)
			field.region_size = size
		Handle.FALLOFF:
			var hx := field.region_size.x * 0.5
			if field.region_shape == TerrainTypes.RegionShape.CIRCLE:
				hx = maxf(field.region_size.x, field.region_size.y) * 0.5
			var band := clampf(1.0 - absf(local.x) / maxf(hx, 0.001), 0.0, 1.0)
			# Rebuild the default-shaped falloff with the dragged band width.
			var c := Curve.new()
			c.add_point(Vector2(0, 0), 0, 0)
			if band > 0.001:
				c.add_point(Vector2(band, 1), 0, 0)
			c.add_point(Vector2(1, 1), 0, 0)
			field.domain_falloff = c

static func _drag_corridor(field: TerrainFieldNode, handle_id: int, camera: Camera3D, screen_pos: Vector2) -> void:
	var path := field.get_domain_path_node()
	if path == null or path.curve == null or path.curve.point_count < 2:
		return
	var curve := path.curve
	if handle_id >= FIRST_POINT:
		RouteTool.drag_point(field, handle_id - FIRST_POINT, camera, screen_pos)
		return
	if handle_id >= Handle.FIRST_GRADE:
		var index := handle_id - Handle.FIRST_GRADE
		if index >= curve.point_count:
			return
		var point := path.to_global(curve.get_point_position(index))
		var hit := _axis_hit(camera, screen_pos, point, Vector3.UP)
		if hit.is_finite():
			point.y = snappedf(hit.y - _pin_offset(field, path), 0.01)
			curve.set_point_position(index, path.to_local(point))
		return
	var distance := curve.get_baked_length() * 0.5
	var mid := path.to_global(curve.sample_baked(distance))
	mid.y = field.elevation_anchor_world_y(0.5)
	if TerrainTypes.has_elevation(field.blend_mode):
		mid.y += field.sample_profile(0.0) * _corridor_amplitude(field)
	var side := _corridor_side(path, distance)
	if handle_id == Handle.EDGE_B:
		side = -side
	var edge := _axis_hit(camera, screen_pos, mid, side)
	if edge.is_finite():
		field.domain_width = snappedf(2.0 * (edge - mid).dot(side), 0.01)

## Measure on the handle's local axis, even for rotated/scaled nodes.
static func _drag_area(node: Node3D, handle_id: int, camera: Camera3D, screen_pos: Vector2) -> void:
	var xf := node.global_transform
	var mask := _area_mask(node)
	if mask and handle_id == Handle.HEIGHT:
		var prop := _effect_property(node)
		if prop.is_empty():
			return
		var origin := _effect_origin(node, mask)
		var effect_axis := Vector3.LEFT if node is TerrainSmoothModifier else Vector3.UP
		var tip := _axis_hit(camera, screen_pos, origin, effect_axis)
		if tip.is_finite():
			node.set(prop, snappedf((tip - origin).dot(effect_axis), 0.01))
		return
	if mask:
		xf = xf * mask.local_transform()
	elif not node is TerrainHoleNode:
		return
	var axis := Vector3.AXIS_X
	if handle_id == Handle.SIZE_Z:
		axis = Vector3.AXIS_Z
	elif handle_id == Handle.HEIGHT:
		axis = Vector3.AXIS_Y
	var direction := xf.basis[axis]
	if direction.is_zero_approx():
		return
	var hit := _axis_hit(camera, screen_pos, xf.origin, direction.normalized())
	if not hit.is_finite():
		return
	var extent := maxf(0.1, snappedf(2.0 * (xf.affine_inverse() * hit)[axis], 0.01))
	if node is TerrainHoleNode:
		var size: Vector3 = node.size
		size[axis] = extent
		node.size = size
	elif mask.shape == TerrainTypes.RegionShape.CIRCLE:
		mask.size = Vector2.ONE * extent
	elif handle_id == Handle.SIZE_X:
		mask.size.x = extent
	else:
		mask.size.y = extent

func _set_flatten_handle(mod: TerrainFlattenModifier, handle_id: int,
		camera: Camera3D, screen_pos: Vector2) -> void:
	if handle_id == Handle.HEIGHT:
		var target_y: float = mod.resolve_target_world_y()
		var point := Vector3(mod.global_position.x, target_y, mod.global_position.z)
		var hit := _vertical_hit(camera, screen_pos, point)
		if hit == Vector3.INF:
			return
		match mod.target_mode:
			TerrainFlattenModifier.TargetMode.NODE_HEIGHT:
				mod.global_position.y = snappedf(hit.y, 0.01)
			TerrainFlattenModifier.TargetMode.ABSOLUTE:
				mod.target_height = snappedf(hit.y, 0.01)
			TerrainFlattenModifier.TargetMode.OWNER_LEVEL:
				mod.target_height = snappedf(mod.target_height + hit.y - target_y, 0.01)
		return
	var plane := Plane(Vector3.UP, Vector3(0.0, mod.resolve_target_world_y(), 0.0))
	var hit = plane.intersects_ray(camera.project_ray_origin(screen_pos),
		camera.project_ray_normal(screen_pos))
	if hit == null:
		return
	var local: Vector3 = mod.global_transform.affine_inverse() * hit
	var size: Vector2 = mod.footprint_size
	if mod.footprint_shape == TerrainTypes.RegionShape.CIRCLE:
		size = Vector2.ONE * maxf(Vector2(local.x, local.z).length() * 2.0, 0.1)
	elif handle_id == Handle.SIZE_X:
		size.x = maxf(absf(local.x) * 2.0, 0.1)
	else:
		size.y = maxf(absf(local.z) * 2.0, 0.1)
	mod.footprint_size = size

func _commit_handle(gizmo: EditorNode3DGizmo, handle_id: int, _secondary: bool,
		restore: Variant, cancel: bool) -> void:
	var node: Object = gizmo.get_node_3d()
	if handle_id >= Handle.FIRST_GRADE:
		var path := (node as TerrainFieldNode).get_domain_path_node()
		var index := _route_index(handle_id)
		if path == null or path.curve == null or index >= path.curve.point_count:
			return
		var curve := path.curve
		if cancel:
			curve.set_point_position(index, restore)
		elif undo_redo != null:
			var action := "Terrainy: move route point" if handle_id >= FIRST_POINT else "Terrainy: change route grade"
			undo_redo.create_action(action, UndoRedo.MERGE_DISABLE, node)
			undo_redo.add_do_method(curve, "set_point_position", index, curve.get_point_position(index))
			undo_redo.add_undo_method(curve, "set_point_position", index, restore)
			undo_redo.commit_action(false)
		return
	var context := gizmo.get_node_3d()
	var prop := "region_size"
	if handle_id == Handle.EDGE_A or handle_id == Handle.EDGE_B:
		prop = "domain_width"
	elif node is TerrainGenerator:
		prop = "base_height"
	elif node is TerrainHoleNode:
		prop = "size"
	elif node is TerrainFlattenModifier:
		prop = "footprint_size"
		if handle_id == Handle.HEIGHT:
			prop = "position" if node.target_mode == TerrainFlattenModifier.TargetMode.NODE_HEIGHT else "target_height"
	elif node is TerrainModifier or node is TerrainScatterNode:
		if handle_id == Handle.HEIGHT:
			prop = _effect_property(context)
		else:
			node = _area_mask(context)
			if node == null:
				return
			prop = "size"
	elif handle_id == Handle.HEIGHT:
		prop = "elevation_max" if node is TerrainHeightmapNode else "profile_height"
	elif handle_id == Handle.FALLOFF:
		prop = "domain_falloff"
	if cancel:
		node.set(prop, restore)
		return
	if undo_redo == null:
		return
	undo_redo.create_action("terrainy: edit %s" % prop, UndoRedo.MERGE_DISABLE, context)
	undo_redo.add_do_property(node, prop, node.get(prop))
	undo_redo.add_undo_property(node, prop, restore)
	undo_redo.commit_action(false)
