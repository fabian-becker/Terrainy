@tool
extends EditorNode3DGizmoPlugin

## Shows how far a selected area, path or terrain reaches, lying on the ground, with handles for its
## shape and for the height of the first effect that has one. What a click would select gets an
## outline only, and an area nobody points at a small icon.

const AREA_ICON = preload("res://addons/terrainy_live/icons/area.svg")
const OUTLINE_POINTS := 96
const BORDER_POINTS := 256
## Size of an area's icon as a share of its distance to the camera, from the middle to an edge.
const ICON := 0.03
## The softness handle stops this far from the middle, where the node's own gizmo is.
const INNERMOST := 0.1

enum { SIZE_X, SIZE_X_BACK, SIZE_Z, SIZE_Z_BACK, WIDTH, SOFTNESS, HEIGHT, OFFSET }
const NAMES := {SIZE_X: "Size X", SIZE_X_BACK: "Size X", SIZE_Z: "Size Z", SIZE_Z_BACK: "Size Z",
	WIDTH: "Width", SOFTNESS: "Softness", HEIGHT: "Height", OFFSET: "Level offset"}

var undo: EditorUndoRedoManager
## The area or path a click would select, or null. Not typed: it may have been deleted since.
var hovered = null:
	set(value):
		if is_same(value, hovered):
			return
		var before = hovered
		hovered = value
		for node in [before, value]:
			if is_instance_valid(node):
				node.update_gizmos()
## Global positions of the handles on screen: node id -> {handle: position}.
var _handles := {}
## The drag in progress: [node id, handle], where the handle was, and for one that goes up and down
## the height at which its value is 0.
var _dragged := []
var _grab := Vector3.ZERO
var _zero := 0.0

func _init() -> void:
	create_material("reach", Color(0.55, 0.95, 0.6), false, true)
	create_material("full", Color(0.55, 0.95, 0.6, 0.35), false, true)
	_create_bright("hover", Color(1.0, 0.65, 0.0))
	_create_bright("other", Color(1.0, 0.25, 0.15))
	create_icon_material("area", AREA_ICON, true)
	create_handle_material("handles")

## For lines at nodes that are not selected: with create_material() Godot fades those to a third.
func _create_bright(title: String, color: Color) -> void:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	material.no_depth_test = true
	material.disable_fog = true
	material.render_priority = Material.RENDER_PRIORITY_MAX
	material.albedo_color = color
	add_material(title, material)

func _get_gizmo_name() -> String:
	return "Terrain areas and paths"

func _has_gizmo(node: Node3D) -> bool:
	return node is TerrainArea or node is TerrainPath or node is Terrain

## The areas, paths and terrains [param nodes] are about: themselves, or where an effect acts.
static func places_of(nodes: Array) -> Array:
	var out := []
	for node in nodes:
		var place: Node = node.get_parent() if node is TerrainEffect else node
		if (place is TerrainArea or place is TerrainPath or place is Terrain) and not out.has(place):
			out.append(place)
	return out

func _redraw(gizmo: EditorNode3DGizmo) -> void:
	gizmo.clear()
	var node := gizmo.get_node_3d()
	_handles.erase(node.get_instance_id())
	var terrain: Terrain = node if node is Terrain else TerrainEffect.Link.terrain_of(node)
	if terrain == null or not node.is_inside_tree():
		return
	var selected := places_of(EditorInterface.get_selection().get_selected_nodes())
	if selected.has(node):
		if node is TerrainArea:
			_draw_area(gizmo, node, terrain)
		elif node is TerrainPath:
			_draw_path(gizmo, node, terrain)
		else:
			_draw_terrain(gizmo, node)
		return
	if node is TerrainArea:
		gizmo.add_unscaled_billboard(get_material("area", gizmo), ICON)
	if node == hovered:
		gizmo.add_lines(_outline(node, terrain, 1.0), get_material("hover", gizmo))
	elif node is Terrain and selected.any(func(other: Node) -> bool: return other is Terrain):
		# The neighbours of the selected terrain, to see where they meet or overlap.
		gizmo.add_lines(_outline(node, terrain, 1.0), get_material("other", gizmo))

func _draw_area(gizmo: EditorNode3DGizmo, area: TerrainArea, terrain: Terrain) -> void:
	_draw_reach(gizmo, area, terrain)
	var half := area.size * 0.5
	var at := {}
	for id: int in [SIZE_X, SIZE_X_BACK, SIZE_Z, SIZE_Z_BACK]:
		at[id] = _on_ground(terrain, area.to_global(_side(id, half)))
	# Between two size handles, so that they stay apart at any softness.
	var corner := half if area.shape == TerrainArea.Shape.RECTANGLE else half * sqrt(0.5)
	corner *= maxf(1.0 - area.softness, INNERMOST)
	at[SOFTNESS] = _on_ground(terrain, area.to_global(Vector3(corner.x, 0, corner.y)))
	var flat := -half * 0.5 * maxf(1.0 - area.softness, INNERMOST)
	_add_handles(gizmo, area, at, terrain, area.global_position, area.to_global(Vector3(flat.x, 0, flat.y)), minf(half.x, half.y))

func _draw_path(gizmo: EditorNode3DGizmo, path: TerrainPath, terrain: Terrain) -> void:
	var length := path.curve.get_baked_length() if path.curve != null else 0.0
	if length <= 0.0:
		return
	_draw_reach(gizmo, path, terrain)
	_add_handles(gizmo, path, {
		WIDTH: _on_ground(terrain, path.to_global(_beside(path, length * 0.5, 1.0))),
		SOFTNESS: _on_ground(terrain, path.to_global(_beside(path, length * 0.5, -maxf(1.0 - path.softness, INNERMOST)))),
	}, terrain, path.to_global(_beside(path, length * 0.5, 0.0)), path.to_global(_beside(path, length * 0.4, 0.0)), path.width * 0.5)

func _draw_terrain(gizmo: EditorNode3DGizmo, terrain: Terrain) -> void:
	gizmo.add_lines(_outline(terrain, terrain, 1.0), get_material("reach", gizmo))
	var at := {}
	for id: int in [SIZE_X, SIZE_X_BACK, SIZE_Z, SIZE_Z_BACK]:
		at[id] = _on_ground(terrain, terrain.to_global(_side(id, Vector2.ONE * terrain.size * 0.5)))
	_add_handles(gizmo, terrain, at, terrain, Vector3.ZERO, Vector3.ZERO, 0.0)

## The outline, and the line where the full effect begins.
func _draw_reach(gizmo: EditorNode3DGizmo, place: Node3D, terrain: Terrain) -> void:
	gizmo.add_lines(_outline(place, terrain, 1.0), get_material("reach", gizmo))
	if place.softness > 0.0 and place.softness < 1.0:
		gizmo.add_lines(_outline(place, terrain, 1.0 - place.softness), get_material("full", gizmo))

## Adds the handles [param at] and those for the height of the first Raise and the first Level.
## [param top] and [param flat] are where those two stand, [param half] is how far the place reaches.
func _add_handles(gizmo: EditorNode3DGizmo, node: Node3D, at: Dictionary, terrain: Terrain, top: Vector3, flat: Vector3, half: float) -> void:
	var stems := PackedVector3Array()
	var raise := _effect_of(node, TerrainRaise)
	if raise != null:
		at[HEIGHT] = _lifted(node, HEIGHT, _on_ground(terrain, top), raise.height)
		stems.append_array([at[HEIGHT] - Vector3.UP * raise.height, at[HEIGHT]])
	var level := _effect_of(node, TerrainLevel)
	if level != null:
		# On a stem: on the ground it would hide among the points of a route.
		var stem := Vector3.UP * clampf(half * 0.3, 1.0, 12.0)
		at[OFFSET] = _lifted(node, OFFSET, _on_ground(terrain, flat) + stem, level.offset)
		stems.append_array([at[OFFSET] - stem, at[OFFSET]])
	if not stems.is_empty():
		gizmo.add_lines(node.global_transform.affine_inverse() * stems, get_material("reach", gizmo))
	_handles[node.get_instance_id()] = at
	gizmo.add_handles(node.global_transform.affine_inverse() * PackedVector3Array(at.values()), get_material("handles", gizmo), PackedInt32Array(at.keys()))

## The handle of a height stands on the finished ground. During a drag the ground is still on its way,
## so the handle goes by the value instead.
func _lifted(node: Node3D, id: int, at: Vector3, value: float) -> Vector3:
	return Vector3(at.x, _zero + value, at.z) if _dragged == [node.get_instance_id(), id] else at

## Where the label of [param terrain] goes: above the nearest of its sides in the picture, or INF.
func label_place(terrain: Terrain, camera: Camera3D) -> Vector2:
	var seen: Array = _handles.get(terrain.get_instance_id(), {}).values().filter(func(p: Vector3) -> bool:
		return not camera.is_position_behind(p) and camera.get_viewport().get_visible_rect().grow(-20.0).has_point(camera.unproject_position(p)))
	seen.sort_custom(func(a: Vector3, b: Vector3) -> bool: return a.distance_to(camera.global_position) < b.distance_to(camera.global_position))
	return camera.unproject_position(seen[0]) if not seen.is_empty() else Vector2.INF

static func _side(id: int, half: Vector2) -> Vector3:
	match id:
		SIZE_X:
			return Vector3(half.x, 0, 0)
		SIZE_X_BACK:
			return Vector3(-half.x, 0, 0)
		SIZE_Z:
			return Vector3(0, 0, half.y)
	return Vector3(0, 0, -half.y)

## Lines round [param place] on the ground, in its own space; with less than 1 as [param share] that
## much of the way out from its middle.
func _outline(place: Node3D, terrain: Terrain, share: float) -> PackedVector3Array:
	var strips := [PackedVector3Array()]
	if place is TerrainPath:
		strips.append(PackedVector3Array())
		var length: float = place.curve.get_baked_length() if place.curve != null else 0.0
		var count := clampi(int(length / 2.0), 8, 400)
		for i in count + 1 if length > 0.0 else 0:
			for side in 2:
				strips[side].append(_beside(place, length * i / count, share * (side * 2 - 1)))
	else:
		var half: Vector2 = place.size * 0.5 if place is TerrainArea else Vector2.ONE * place.size * 0.5
		var count := OUTLINE_POINTS if place is TerrainArea else BORDER_POINTS
		for i in count + 1:
			var p := Vector2.from_angle(TAU * i / count)
			if place is Terrain or place.shape == TerrainArea.Shape.RECTANGLE:
				p /= maxf(absf(p.x), absf(p.y))
			p *= half * share
			strips[0].append(Vector3(p.x, 0, p.y))
	var lines := PackedVector3Array()
	for strip: PackedVector3Array in strips:
		for i in strip.size():
			strip[i] = place.to_local(_on_ground(terrain, place.to_global(strip[i])))
		for i in strip.size() - 1:
			lines.append_array([strip[i], strip[i + 1]])
	return lines

## A point beside the route of [param path], in its own space: 1 as [param side] is its right edge, -1
## the left one, 0 the route.
func _beside(path: TerrainPath, offset: float, side: float) -> Vector3:
	return path.curve.sample_baked(offset, true) + _across(path, offset) * path.width * 0.5 * side

func _across(path: TerrainPath, offset: float) -> Vector3:
	var length := path.curve.get_baked_length()
	var a := path.curve.sample_baked(clampf(offset - 0.5, 0.0, length), true)
	var b := path.curve.sample_baked(clampf(offset + 0.5, 0.0, length), true)
	return (b - a).cross(Vector3.UP).normalized()

func _on_ground(terrain: Terrain, at: Vector3) -> Vector3:
	return Vector3(at.x, terrain.height_at(at) + 0.15, at.z)

## The effect of a type a handle is about: the selected one, or else the first.
func _effect_of(place: Node, type: GDScript) -> TerrainEffect:
	if place is Terrain:
		return null
	var all := place.get_children().filter(func(child: Node) -> bool: return is_instance_of(child, type) and child.enabled)
	var selected := EditorInterface.get_selection().get_selected_nodes()
	for effect: TerrainEffect in all:
		if selected.has(effect):
			return effect
	return all[0] if not all.is_empty() else null

# --- Handles --------------------------------------------------------------------------------

## Godot takes a press within 8 pixels of a handle. A little more, so that a near miss does not move
## the whole place.
const REACH := 11.0

## True when a press at [param at] belongs to one of the handles on screen.
func handle_near(camera: Camera3D, at: Vector2) -> bool:
	for id: int in _handles:
		var node := instance_from_id(id) as Node3D
		if node != null and node.is_inside_tree() and _handles[id].values().any(func(p: Vector3) -> bool:
				return not camera.is_position_behind(p) and camera.unproject_position(p).distance_to(at) < REACH):
			return true
	return false

func _get_handle_name(_gizmo: EditorNode3DGizmo, id: int, _secondary: bool) -> String:
	return NAMES[id]

func _get_handle_value(gizmo: EditorNode3DGizmo, id: int, _secondary: bool) -> Variant:
	var target := _target(gizmo, id)
	return target[0].get(target[1])

## The object and property a handle changes.
func _target(gizmo: EditorNode3DGizmo, id: int) -> Array:
	var node := gizmo.get_node_3d()
	match id:
		WIDTH:
			return [node, &"width"]
		SOFTNESS:
			return [node, &"softness"]
		HEIGHT:
			return [_effect_of(node, TerrainRaise), &"height"]
		OFFSET:
			return [_effect_of(node, TerrainLevel), &"offset"]
	return [node, &"size"]

func _begin_handle_action(gizmo: EditorNode3DGizmo, id: int, secondary: bool) -> void:
	var node := gizmo.get_node_3d()
	_grab = _handles[node.get_instance_id()][id]
	if id == HEIGHT or id == OFFSET:
		_zero = _grab.y - _get_handle_value(gizmo, id, secondary)
	_dragged = [node.get_instance_id(), id]

func _set_handle(gizmo: EditorNode3DGizmo, id: int, _secondary: bool, camera: Camera3D, at: Vector2) -> void:
	var node := gizmo.get_node_3d()
	var target := _target(gizmo, id)
	var from := camera.project_ray_origin(at)
	var direction := camera.project_ray_normal(at)
	if id == HEIGHT or id == OFFSET:
		var up := Geometry3D.get_closest_points_between_segments(_grab - Vector3.UP * 5000, _grab + Vector3.UP * 5000, from, from + direction * 20000)
		target[0].set(target[1], snappedf(up[0].y - _zero, 0.1 if id == HEIGHT else 0.05))
		return
	# On the level of the handle, or it would jump away from under the mouse.
	var hit = Plane(Vector3.UP, _grab.y).intersects_ray(from, direction)
	if hit == null:
		return
	var local := node.to_local(hit)
	if node is TerrainPath:
		var middle: float = node.curve.get_baked_length() * 0.5
		var away := absf((local - node.curve.sample_baked(middle, true)).dot(_across(node, middle)))
		if id == WIDTH:
			node.width = snappedf(maxf(away * 2.0, 0.5), 0.1)
		else:
			node.softness = _softness(away / (node.width * 0.5))
	elif node is Terrain:
		# The slider's ends, and never so large that the cells grow. Typing in more still works.
		var most := maxf(Terrain.MAX_CELLS * node.cell_size, node.size)
		node.size = clampf(snappedf(absf(local.x if id == SIZE_X or id == SIZE_X_BACK else local.z) * 2.0, 1.0), 16.0, most)
	elif id == SOFTNESS:
		var q: Vector2 = Vector2(local.x, local.z).abs() / (node.size * 0.5)
		node.softness = _softness(maxf(q.x, q.y) if node.shape == TerrainArea.Shape.RECTANGLE else q.length())
	else:
		node.size = _resized(node.size, id, local)

## The softness that puts the inner line [param share] of the way from the middle to the edge.
static func _softness(share: float) -> float:
	return 1.0 if share <= INNERMOST else snappedf(clampf(1.0 - share, 0.0, 1.0), 0.01)

static func _resized(before: Vector2, id: int, local: Vector3) -> Vector2:
	var size := before
	if id == SIZE_X or id == SIZE_X_BACK:
		size.x = snappedf(maxf(absf(local.x) * 2.0, 1.0), 0.1)
	else:
		size.y = snappedf(maxf(absf(local.z) * 2.0, 1.0), 0.1)
	# Shift keeps the proportions.
	if Input.is_key_pressed(KEY_SHIFT):
		size = before * (size.x / before.x if size.x != before.x else size.y / before.y)
	return size

func _commit_handle(gizmo: EditorNode3DGizmo, id: int, _secondary: bool, restore: Variant, cancel: bool) -> void:
	_dragged = []
	var target := _target(gizmo, id)
	if cancel:
		target[0].set(target[1], restore)
		return
	undo.create_action("Terrain: %s" % NAMES[id].to_lower(), UndoRedo.MERGE_DISABLE, target[0])
	undo.add_do_property(target[0], target[1], target[0].get(target[1]))
	undo.add_undo_property(target[0], target[1], restore)
	undo.commit_action()
