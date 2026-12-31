@tool
extends RefCounted

## One gesture of a draw tool. It keeps a real node in the terrain while you draw, so what you see
## is what you get, and hands that node over at the end. Knows nothing about the editor or undo.

const Placement = preload("res://addons/terrainy_live/editor/placement.gd")

enum Kind { HILL, ROAD }

## Shift + number.
const HOTKEYS := {KEY_1: Kind.HILL, KEY_4: Kind.ROAD}
const MIN_RADIUS := 1.0

var kind := Kind.HILL
var terrain: Terrain
## Global points: the middle of a hill, or the route so far.
var points := PackedVector3Array()
var cursor := Vector3.INF
## Height of a hill per metre of its radius.
var steepness := 0.4
var width := 8.0
## The live node. A child of the terrain without an owner, so it is not saved.
var node: Node3D
var _seed := 0

func _init(p_kind: Kind, p_terrain: Terrain) -> void:
	kind = p_kind
	terrain = p_terrain

func title() -> String:
	return ["Hill", "Road"][kind]

func is_route() -> bool:
	return kind == Kind.ROAD

func hint() -> String:
	if kind == Kind.HILL:
		if points.is_empty():
			return "Hill: drag from the middle outward.  Esc leaves the tool"
		return "Hill: %.0f m across, %.1f m high.  Shift + wheel changes the height" % [radius() * 2.0, height()]
	if points.is_empty():
		return "Road: click along the route.  Shift + wheel changes the width (%.1f m).  Esc leaves the tool" % width
	return "Road: %.1f m wide.  Double-click, right-click or Enter finishes, Backspace takes a point back" % width

## Where the mouse points: on the ground, or level with the terrain beside it.
func aim(camera: Camera3D, at: Vector2) -> void:
	var from := camera.project_ray_origin(at)
	var direction := camera.project_ray_normal(at)
	if kind == Kind.HILL and not points.is_empty():
		# The hill grows under the mouse, so measure on the level of its middle.
		cursor = _on_level(from, direction, points[0].y)
		return
	cursor = terrain.raycast(from, direction)
	if not cursor.is_finite():
		cursor = _on_level(from, direction, terrain.global_position.y)

static func _on_level(from: Vector3, direction: Vector3, y: float) -> Vector3:
	var hit = Plane(Vector3.UP, y).intersects_ray(from, direction)
	return hit if hit != null else Vector3.INF

func add_point() -> void:
	if not cursor.is_finite():
		return
	if points.is_empty():
		_seed = randi() % 10000
	elif points[-1].distance_to(cursor) < 0.5:
		return
	points.append(cursor)

func drop_point() -> void:
	if not points.is_empty():
		points.remove_at(points.size() - 1)

func adjust(steps: int) -> void:
	if kind == Kind.HILL:
		steepness = clampf(steepness * pow(1.12, steps), 0.02, 4.0)
	else:
		width = clampf(width * pow(1.12, steps), 1.0, 200.0)

func radius() -> float:
	return 0.0 if points.is_empty() or not cursor.is_finite() else Vector2(cursor.x - points[0].x, cursor.z - points[0].z).length()

func height() -> float:
	return radius() * steepness

func can_finish() -> bool:
	return points.size() == 1 and radius() >= MIN_RADIUS if kind == Kind.HILL else points.size() >= 2

## Bring the live node in line with the gesture. [param with_cursor] lets a route run on to the mouse.
func refresh(with_cursor := true) -> void:
	var route := points.duplicate()
	if is_route() and with_cursor and cursor.is_finite() and not route.is_empty() and route[-1].distance_to(cursor) > 0.5:
		route.append(cursor)
	if not (route.size() >= 2 if is_route() else can_finish()):
		cancel_node()
		return
	if node == null:
		node = _make()
		terrain.add_child(node)
	terrain.move_child(node, Placement.index_for(node, terrain))
	if kind == Kind.HILL:
		_shape_hill()
	else:
		_shape_road(route)

## End the gesture and hand over its node, out of the tree. The tool is ready for the next one.
func take() -> Node3D:
	if not can_finish():
		return null
	refresh(false)
	var out := node
	node = null
	terrain.remove_child(out)
	# While it was a guest beside another "Hill" it went by a made-up name.
	out.name = title()
	points.clear()
	return out

## Drop the gesture.
func cancel() -> void:
	points.clear()
	cancel_node()

func cancel_node() -> void:
	if is_instance_valid(node):
		if node.get_parent() != null:
			node.get_parent().remove_child(node)
		node.free()
	node = null

func _make() -> Node3D:
	if kind == Kind.HILL:
		var area := TerrainArea.new()
		area.name = "Hill"
		_child(area, TerrainRaise.new(), "Raise")
		var rough := TerrainRoughen.new()
		rough.noise_seed = _seed
		rough.toward_middle = 0.5
		_child(area, rough, "Roughen")
		return area
	var path := TerrainPath.new()
	path.name = "Road"
	path.curve = Curve3D.new()
	_child(path, TerrainLevel.new(), "Level")
	var surface := TerrainSurface.new()
	surface.material = Placement.road_material(terrain)
	_child(path, surface, "Surface")
	return path

static func _child(parent: Node, child: Node, name: String) -> void:
	child.name = name
	parent.add_child(child)

func _shape_hill() -> void:
	var area: TerrainArea = node
	area.global_position = points[0]
	area.size = Vector2.ONE * snappedf(radius() * 2.0, 0.1)
	var raise: TerrainRaise = area.get_node("Raise")
	raise.height = snappedf(height(), 0.1)
	var rough: TerrainRoughen = area.get_node("Roughen")
	rough.amount = snappedf(height() * 0.12, 0.1)
	rough.feature_size = maxf(snappedf(radius() * 0.5, 0.5), 2.0)

func _shape_road(route: PackedVector3Array) -> void:
	var path: TerrainPath = node
	path.global_position = route[0]
	path.width = snappedf(width, 0.1)
	var curve := Curve3D.new()
	for i in route.size():
		var before := path.to_local(route[maxi(i - 1, 0)])
		var after := path.to_local(route[mini(i + 1, route.size() - 1)])
		var along := (after - before) / 6.0
		if i == 0 or i == route.size() - 1:
			along = Vector3.ZERO
		curve.add_point(path.to_local(route[i]), -along, along)
	path.curve = curve
