@tool
extends RefCounted

## One gesture of a draw tool. It keeps a real node in the terrain while you draw, so what you see
## is what you get, and hands that node over at the end. Knows nothing about the editor or undo.
##
## A tool is a recipe, not a kind of node: each makes an area or a path with ordinary effects in it.

const Placement = preload("res://addons/terrainy_live/editor/placement.gd")
const Heights = preload("res://addons/terrainy_live/core/heights.gd")

enum Kind { HILL, MOUNTAIN, PAD, ROAD, RIVER, RIDGE }
## From the middle outward, from corner to corner, or click by click.
enum Gesture { CIRCLE, BOX, ROUTE }

## The one table of tools, in menu order. Shift + the key starts one. Rise is metres up per metre of
## radius or width; below zero it digs.
const TOOLS := {
	Kind.HILL: {"name": "Hill", "key": KEY_1, "gesture": Gesture.CIRCLE, "rise": 0.4},
	Kind.MOUNTAIN: {"name": "Mountain", "key": KEY_2, "gesture": Gesture.CIRCLE, "rise": 0.8},
	Kind.PAD: {"name": "Pad", "key": KEY_3, "gesture": Gesture.BOX},
	Kind.ROAD: {"name": "Road", "key": KEY_4, "gesture": Gesture.ROUTE, "width": 8.0},
	Kind.RIVER: {"name": "River", "key": KEY_5, "gesture": Gesture.ROUTE, "width": 12.0, "rise": -0.2},
	Kind.RIDGE: {"name": "Ridge", "key": KEY_6, "gesture": Gesture.ROUTE, "width": 60.0, "rise": 0.4},
}
const MIN_RADIUS := 1.0
## Of a pad. Less leaves steep banks when it lies on a slope.
const PAD_SOFTNESS := 0.35
const MIN_RISE := 0.04
const MAX_RISE := 4.0

var kind := Kind.HILL
var gesture := Gesture.CIRCLE
var terrain: Terrain
## Global points: the middle of a hill, a corner of a pad, or the route so far.
var points := PackedVector3Array()
var cursor := Vector3.INF
var rise := 0.0
var width := 0.0
## Metres a pad lies above the ground in its middle.
var lift := 0.0
## The live node. A child of the terrain without an owner, so it is not saved.
var node: Node3D
var _seed := 0
## The ground before the gesture. A ridge that grows under the mouse must not move the mouse's aim.
var _before: Heights

func _init(p_kind: Kind, p_terrain: Terrain) -> void:
	kind = p_kind
	terrain = p_terrain
	gesture = TOOLS[kind]["gesture"]
	rise = TOOLS[kind].get("rise", 0.0)
	width = TOOLS[kind].get("width", 0.0)

func title() -> String:
	return "Hollow" if kind == Kind.HILL and rise < 0.0 else TOOLS[kind]["name"]

func is_route() -> bool:
	return gesture == Gesture.ROUTE

## Two lines: what there is, and what to do.
func hint() -> String:
	var size := "%.1f m %s" % [absf(height()), "deep" if rise < 0.0 else "high"]
	match gesture:
		Gesture.CIRCLE:
			if points.is_empty():
				return "%s\nDrag from the middle outward.  Esc leaves the tool" % title()
			return "%s: %.0f m across, %s\nShift + wheel: height%s" % [title(), radius() * 2.0, size, ", below zero it digs" if kind == Kind.HILL else ""]
		Gesture.BOX:
			if points.is_empty():
				return "%s\nDrag from corner to corner.  Esc leaves the tool" % title()
			var flat := box().size * (1.0 - PAD_SOFTNESS)
			var at := "level with the ground in its middle" if is_zero_approx(lift) \
				else "%.2f m %s the ground in its middle" % [absf(lift), "above" if lift > 0.0 else "below"]
			return "%s: %.0f × %.0f m (%.0f × %.0f m flat), %s\nShift + wheel: higher or lower" % [title(), box().size.x, box().size.y, flat.x, flat.y, at]
	var text := "%s: %.1f m wide" % [title(), width]
	var wheel := "Shift + wheel: width"
	if kind != Kind.ROAD:
		text += ", " + size
		wheel += ", with Ctrl: %s" % ("depth" if rise < 0.0 else "height")
	return "%s\n%s.  %s" % [text, wheel, "Click along the route.  Esc leaves the tool" if points.is_empty() else "Double-click or Enter finishes, Backspace takes a point back"]

## Where the mouse points: on the ground, or level with the terrain beside it.
func aim(camera: Camera3D, at: Vector2) -> void:
	var from := camera.project_ray_origin(at)
	var direction := camera.project_ray_normal(at)
	if not is_route() and not points.is_empty():
		# The shape changes under the mouse, so measure on the level it was started on.
		cursor = _on_level(from, direction, points[0].y)
		return
	if points.is_empty() or _before == null:
		cursor = terrain.raycast(from, direction)
	else:
		var inv := terrain.global_transform.affine_inverse()
		var hit := _before.raycast(inv * from, inv.basis * direction)
		cursor = terrain.to_global(hit) if hit.is_finite() else hit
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
		_before = terrain.ground()
	elif points[-1].distance_to(cursor) < 0.5:
		return
	points.append(cursor)

func drop_point() -> void:
	if not points.is_empty():
		points.remove_at(points.size() - 1)

## Shift + wheel. [param second]: with Ctrl as well, for the height of a route.
func adjust(steps: int, second := false) -> void:
	if gesture == Gesture.BOX:
		lift = clampf(lift + 0.25 * steps, -100.0, 100.0)
	elif is_route() and not second:
		width = clampf(width * pow(1.12, steps), 1.0, 400.0)
	elif kind == Kind.HILL:
		rise = clampf(rise + maxf(absf(rise) * 0.12, MIN_RISE) * steps, -MAX_RISE, MAX_RISE)
		if absf(rise) < MIN_RISE * 0.5:
			rise = MIN_RISE * signi(steps)
	elif rise != 0.0:
		rise = signf(rise) * clampf(absf(rise) * pow(1.12, steps), MIN_RISE, MAX_RISE)

func radius() -> float:
	return 0.0 if points.is_empty() or not cursor.is_finite() else Vector2(cursor.x - points[0].x, cursor.z - points[0].z).length()

func height() -> float:
	return (width if is_route() else radius()) * rise

## The rectangle of a pad, in the terrain's own space.
func box() -> Rect2:
	if points.is_empty() or not cursor.is_finite():
		return Rect2()
	var a := terrain.to_local(points[0])
	var b := terrain.to_local(cursor)
	return Rect2(a.x, a.z, b.x - a.x, b.z - a.z).abs()

## The corners of a pad. On flat ground there is nothing else to see of it.
func outline() -> PackedVector3Array:
	var out := PackedVector3Array()
	if gesture == Gesture.BOX and can_finish():
		var r := box()
		var y := terrain.to_local(points[0]).y
		for corner: Vector2 in [r.position, Vector2(r.end.x, r.position.y), r.end, Vector2(r.position.x, r.end.y), r.position]:
			out.append(terrain.to_global(Vector3(corner.x, y, corner.y)))
	return out

func can_finish() -> bool:
	match gesture:
		Gesture.CIRCLE:
			return points.size() == 1 and radius() >= MIN_RADIUS
		Gesture.BOX:
			return points.size() == 1 and minf(box().size.x, box().size.y) >= MIN_RADIUS * 2.0
	return points.size() >= 2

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
	_shape(route)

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

# --- The recipes ----------------------------------------------------------------------------

func _make() -> Node3D:
	var out: Node3D = TerrainPath.new() if is_route() else TerrainArea.new()
	out.name = title()
	match kind:
		Kind.HILL, Kind.MOUNTAIN, Kind.RIDGE:
			var raise := TerrainRaise.new()
			raise.form = TerrainRaise.Form.DOME if kind == Kind.HILL else TerrainRaise.Form.PEAK
			_child(out, raise, "Raise")
			var rough := TerrainRoughen.new()
			rough.noise_seed = _seed
			rough.toward_middle = 0.5
			if kind != Kind.HILL:
				rough.style = TerrainRoughen.Style.RIDGED
				rough.detail = 5
			_child(out, rough, "Roughen")
		Kind.PAD:
			out.shape = TerrainArea.Shape.RECTANGLE
			out.softness = PAD_SOFTNESS
			_child(out, TerrainLevel.new(), "Level")
		Kind.ROAD, Kind.RIVER:
			var level := TerrainLevel.new()
			level.downhill = kind == Kind.RIVER
			_child(out, level, "Level")
			var surface := TerrainSurface.new()
			surface.material = Placement.path_material(terrain, kind == Kind.RIVER)
			_child(out, surface, "Surface")
	if kind == Kind.RIVER:
		out.softness = 0.8
	return out

static func _child(parent: Node, child: Node, name: String) -> void:
	child.name = name
	parent.add_child(child)

func _shape(route: PackedVector3Array) -> void:
	var across := width * 0.5
	match gesture:
		Gesture.CIRCLE:
			across = radius()
			node.global_position = points[0]
			node.size = Vector2.ONE * snappedf(across * 2.0, 0.1)
		Gesture.BOX:
			var middle := box().get_center()
			node.position = Vector3(middle.x, terrain.to_local(points[0]).y, middle.y)
			node.size = box().size.snappedf(0.1)
		Gesture.ROUTE:
			_shape_route(route)
	var up := snappedf(height(), 0.1)
	for effect in node.get_children():
		if effect is TerrainRaise:
			effect.height = up
		elif effect is TerrainRoughen:
			effect.amount = snappedf(absf(up) * (0.12 if kind == Kind.HILL else 0.3), 0.1)
			effect.feature_size = maxf(snappedf(across * (0.5 if kind == Kind.HILL else 0.7), 0.5), 2.0)
		elif effect is TerrainLevel:
			effect.offset = lift if kind == Kind.PAD else up

func _shape_route(route: PackedVector3Array) -> void:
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
