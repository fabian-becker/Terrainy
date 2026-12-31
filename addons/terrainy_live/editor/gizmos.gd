@tool
extends EditorNode3DGizmoPlugin

## Shows how far a selected area or path reaches, lying on the ground, with handles for size and
## height. Areas that are not selected show a small icon to click on.

const AREA_ICON = preload("res://addons/terrainy_live/icons/area.svg")
const OUTLINE_POINTS := 96

enum { SIZE_X, SIZE_X_BACK, SIZE_Z, SIZE_Z_BACK, HEIGHT, WIDTH }

var undo: EditorUndoRedoManager

func _init() -> void:
	create_material("reach", Color(0.55, 0.95, 0.6), false, true)
	create_material("full", Color(0.55, 0.95, 0.6, 0.35), false, true)
	create_icon_material("area", AREA_ICON, true)
	create_handle_material("handles")

func _get_gizmo_name() -> String:
	return "Terrain areas and paths"

func _has_gizmo(node: Node3D) -> bool:
	return node is TerrainArea or node is TerrainPath

## The areas and paths [param nodes] are about: themselves, or the one an effect belongs to.
static func places_of(nodes: Array) -> Array:
	var out := []
	for node in nodes:
		var place: Node = node.get_parent() if node is TerrainEffect else node
		if (place is TerrainArea or place is TerrainPath) and not out.has(place):
			out.append(place)
	return out

func _redraw(gizmo: EditorNode3DGizmo) -> void:
	gizmo.clear()
	var node := gizmo.get_node_3d()
	var terrain := TerrainEffect.Link.terrain_of(node)
	if terrain == null or not node.is_inside_tree():
		return
	var selected := places_of(EditorInterface.get_selection().get_selected_nodes()).has(node)
	if node is TerrainArea:
		if selected:
			_draw_area(gizmo, node, terrain)
		else:
			gizmo.add_unscaled_billboard(get_material("area", gizmo), 0.03)
	elif selected:
		_draw_path(gizmo, node, terrain)

func _draw_area(gizmo: EditorNode3DGizmo, area: TerrainArea, terrain: Terrain) -> void:
	gizmo.add_lines(_outline(area, terrain, 1.0), get_material("reach", gizmo))
	if area.softness > 0.0 and area.softness < 1.0:
		gizmo.add_lines(_outline(area, terrain, 1.0 - area.softness), get_material("full", gizmo))
	var half := area.size * 0.5
	var handles := PackedVector3Array()
	var ids := PackedInt32Array([SIZE_X, SIZE_X_BACK, SIZE_Z, SIZE_Z_BACK])
	for p: Vector3 in [Vector3(half.x, 0, 0), Vector3(-half.x, 0, 0), Vector3(0, 0, half.y), Vector3(0, 0, -half.y)]:
		handles.append(_on_ground(area, terrain, p))
	var raise := _raise_of(area)
	if raise != null:
		var top := area.to_local(area.global_position + Vector3.UP * raise.height)
		gizmo.add_lines([Vector3.ZERO, top], get_material("reach", gizmo))
		handles.append(top)
		ids.append(HEIGHT)
	gizmo.add_handles(handles, get_material("handles", gizmo), ids)

func _outline(area: TerrainArea, terrain: Terrain, share: float) -> PackedVector3Array:
	var ring := PackedVector3Array()
	for i in OUTLINE_POINTS:
		var p := Vector2.from_angle(TAU * i / OUTLINE_POINTS)
		if area.shape == TerrainArea.Shape.RECTANGLE:
			p /= maxf(absf(p.x), absf(p.y))
		p *= area.size * 0.5 * share
		ring.append(_on_ground(area, terrain, Vector3(p.x, 0, p.y)))
	var lines := PackedVector3Array()
	for i in ring.size():
		lines.append_array([ring[i], ring[(i + 1) % ring.size()]])
	return lines

func _draw_path(gizmo: EditorNode3DGizmo, path: TerrainPath, terrain: Terrain) -> void:
	var length := path.curve.get_baked_length() if path.curve != null else 0.0
	if length <= 0.0:
		return
	var count := clampi(int(length / 2.0), 8, 400)
	var lines := PackedVector3Array()
	var last := []
	for i in count + 1:
		var now := []
		for side in [-1.0, 1.0]:
			now.append(_on_ground(path, terrain, _beside(path, length * i / count, side)))
		if i > 0:
			lines.append_array([last[0], now[0], last[1], now[1]])
		last = now
	gizmo.add_lines(lines, get_material("reach", gizmo))
	gizmo.add_handles([_on_ground(path, terrain, _beside(path, length * 0.5, 1.0))], get_material("handles", gizmo), [WIDTH])

## The point on the edge of [param path], in its own space.
func _beside(path: TerrainPath, offset: float, side: float) -> Vector3:
	var length := path.curve.get_baked_length()
	var a := path.curve.sample_baked(clampf(offset - 0.5, 0.0, length), true)
	var b := path.curve.sample_baked(clampf(offset + 0.5, 0.0, length), true)
	var across := (b - a).cross(Vector3.UP).normalized()
	return path.curve.sample_baked(offset, true) + across * path.width * 0.5 * side

func _on_ground(node: Node3D, terrain: Terrain, local: Vector3) -> Vector3:
	var p := node.to_global(local)
	p.y = terrain.height_at(p) + 0.15
	return node.to_local(p)

func _raise_of(area: Node) -> TerrainRaise:
	for child in area.get_children():
		if child is TerrainRaise and child.enabled:
			return child
	return null

# --- Handles --------------------------------------------------------------------------------

func _get_handle_name(_gizmo: EditorNode3DGizmo, id: int, _secondary: bool) -> String:
	return {SIZE_X: "Size X", SIZE_X_BACK: "Size X", SIZE_Z: "Size Z", SIZE_Z_BACK: "Size Z", HEIGHT: "Height", WIDTH: "Width"}[id]

func _get_handle_value(gizmo: EditorNode3DGizmo, id: int, _secondary: bool) -> Variant:
	var target := _target(gizmo, id)
	return target[0].get(target[1])

## The object and property a handle changes.
func _target(gizmo: EditorNode3DGizmo, id: int) -> Array:
	var node := gizmo.get_node_3d()
	match id:
		HEIGHT:
			return [_raise_of(node), &"height"]
		WIDTH:
			return [node, &"width"]
	return [node, &"size"]

func _set_handle(gizmo: EditorNode3DGizmo, id: int, _secondary: bool, camera: Camera3D, at: Vector2) -> void:
	var node := gizmo.get_node_3d()
	var from := camera.project_ray_origin(at)
	var direction := camera.project_ray_normal(at)
	if id == HEIGHT:
		var up := Geometry3D.get_closest_points_between_segments(node.global_position - Vector3.UP * 5000, node.global_position + Vector3.UP * 5000,
			from, from + direction * 20000)
		_raise_of(node).height = snappedf(up[0].y - node.global_position.y, 0.1)
		return
	var anchor := node.global_position
	if node is TerrainPath:
		var length: float = node.curve.get_baked_length()
		anchor = node.to_global(node.curve.sample_baked(length * 0.5, true))
	var terrain := TerrainEffect.Link.terrain_of(node)
	var hit = Plane(Vector3.UP, terrain.height_at(anchor)).intersects_ray(from, direction)
	if hit == null:
		return
	if id == WIDTH:
		node.width = snappedf(maxf(Vector2(hit.x - anchor.x, hit.z - anchor.z).length() * 2.0, 0.5), 0.1)
		return
	var local := node.to_local(hit)
	var size: Vector2 = node.size
	if id == SIZE_X or id == SIZE_X_BACK:
		size.x = snappedf(maxf(absf(local.x) * 2.0, 1.0), 0.1)
	else:
		size.y = snappedf(maxf(absf(local.z) * 2.0, 1.0), 0.1)
	# Shift keeps the proportions.
	if Input.is_key_pressed(KEY_SHIFT):
		var before: Vector2 = node.size
		size = before * (size.x / before.x if size.x != before.x else size.y / before.y)
	node.size = size

func _commit_handle(gizmo: EditorNode3DGizmo, id: int, _secondary: bool, restore: Variant, cancel: bool) -> void:
	var target := _target(gizmo, id)
	if cancel:
		target[0].set(target[1], restore)
		return
	undo.create_action("Terrain: %s" % _get_handle_name(gizmo, id, false).to_lower(), UndoRedo.MERGE_DISABLE, target[0])
	undo.add_do_property(target[0], target[1], target[0].get(target[1]))
	undo.add_undo_property(target[0], target[1], restore)
	undo.commit_action()
