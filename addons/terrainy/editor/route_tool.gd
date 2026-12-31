@tool
extends RefCounted

## Editing a corridor's route from the field itself, on the terrain. With a Road, a River or any
## other corridor field selected:
## [br]- each route point has a handle that slides along the terrain (the gizmo plugin draws it and
## calls [method drag_point]);
## [br]- Ctrl+click on the route adds a point there, Ctrl+Shift+click on a point removes it.
##
## And for a route that is laid on the terrain (a road, a river), once the terrain has moved under
## it ([method TerrainFieldNode.update_route_stale] marks it):
## [br]- "Drape Route on Terrain" ([method drape]) lays every point on the ground as it is now;
## [br]- "Keep Route as Laid" ([method keep]) accepts the route where it is.
##
## "The terrain" is always the terrain BELOW the field
## ([method TerrainGenerator.get_heights_below]): the composed terrain holds the road itself, so a
## point laid on that would follow the road's own cut.
##
## Godot's Path3D editor is left alone: select the Route child and it works as ever. No key is
## taken, so Del stays the editor's. Every edit is one undo step.

const INK := Color(1.0, 0.83, 0.28)
const WARN := Color(1.0, 0.5, 0.25)
const OUTLINE := Color(0.06, 0.08, 0.12, 0.9)
## How close to a route point, and to the route between two points, a click has to be (px).
const POINT_PIXELS := 12.0
const SEGMENT_PIXELS := 10.0
## Rounds of [method ground_hit]. Each one costs a height query; two or three settle a slope.
const GROUND_STEPS := 4
## The name of the drape action, in the scene dock's context menu and in the Inspector.
const DRAPE := "Drape Route on Terrain"
const DRAPE_TOOLTIP := "Lay every point of the route on the terrain below this node. The points keep their place, only their height changes: a grade you set by hand is given up for the ground's. Use it when the ground under the route has moved."
const KEEP := "Keep Route as Laid"

## The editor's undo manager. It is not typed: the tests hand in a stand-in.
var undo_redo = null

# --- The route: pure functions --------------------------------------------------------------------

## The corridor field behind [param node] whose route can be edited here, or null.
static func route_of(node: Node) -> TerrainFieldNode:
	var field := node as TerrainFieldNode
	if field == null or field.domain_kind != TerrainTypes.DomainKind.CORRIDOR or curve_of(field) == null:
		return null
	return field

## True for a node whose route is laid on the terrain and can be laid on it again: a corridor that
## takes its height from its route (a road, a river).
static func can_drape(node: Node) -> bool:
	var field := route_of(node)
	return field != null and field.has_laid_route()

## The curve of [param field]'s route, or null.
static func curve_of(field: TerrainFieldNode) -> Curve3D:
	var path := field.get_domain_path_node()
	return path.curve if path != null else null

## From the route's own space to the world.
static func route_xform(field: TerrainFieldNode) -> Transform3D:
	var path := field.get_domain_path_node()
	return path.global_transform if path.is_inside_tree() else field.world_transform() * path.transform

## The terrain below [param field] at the XZ of [param world], or the height of [param world]
## itself while the generator has no ground to report.
static func ground_below(field: TerrainFieldNode, world: Vector3) -> float:
	var generator := field.get_generator() as TerrainGenerator
	if generator == null or not generator.knows_ground_below():
		return world.y
	return generator.get_height_below(field, world)

## Where the pointer ray meets the terrain below [param field]. The terrain is not marched along
## the ray (a height below a node is a small compose, not a lookup): the ray is cut with the
## horizontal plane at [param level], the ground is read there, and the plane is moved to it, a
## few times over. The result always lies on the ground at its own XZ. Non-finite when the ray
## misses the plane or lands farther out than the terrain is wide.
static func ground_hit(field: TerrainFieldNode, camera: Camera3D, screen: Vector2, level: float) -> Vector3:
	var origin := camera.project_ray_origin(screen)
	var direction := camera.project_ray_normal(screen)
	var hit := Vector3.INF
	for _i in GROUND_STEPS:
		var on_plane = Plane(Vector3.UP, level).intersects_ray(origin, direction)
		if on_plane == null:
			break
		hit = on_plane
		var ground := ground_below(field, hit)
		hit.y = ground
		if absf(ground - level) < 0.01:
			break
		level = ground
	var generator := field.get_generator() as TerrainGenerator
	if hit.is_finite() and generator != null \
			and hit.distance_to(generator.global_position) > generator.terrain_size * 1.5:
		return Vector3.INF
	return hit

## Slide route point [param index] of [param field] to where the pointer meets the terrain below
## the field. Not an undo step by itself: the gizmo commits the whole drag as one.
static func drag_point(field: TerrainFieldNode, index: int, camera: Camera3D, screen: Vector2) -> void:
	var curve := curve_of(field)
	if curve == null or index < 0 or index >= curve.point_count:
		return
	var xform := route_xform(field)
	var hit := ground_hit(field, camera, screen, (xform * curve.get_point_position(index)).y)
	if hit.is_finite():
		curve.set_point_position(index, xform.affine_inverse() * hit)

## The route point of [param field] under the pointer, or -1.
static func point_at(field: TerrainFieldNode, camera: Camera3D, screen: Vector2, reach: float = POINT_PIXELS) -> int:
	var found := -1
	var points := field.route_points()
	for i in points.size():
		if camera.is_position_behind(points[i]):
			continue
		var distance := camera.unproject_position(points[i]).distance_to(screen)
		if distance <= reach:
			reach = distance
			found = i
	return found

## Where a click at [param screen] would add a point to the route of [param field]:
## `{"index": the index the new point gets, "position": the place on the route, in world space}`.
## Empty when the pointer is not on the route.
static func segment_at(field: TerrainFieldNode, camera: Camera3D, screen: Vector2, reach: float = SEGMENT_PIXELS) -> Dictionary:
	var curve := curve_of(field)
	if curve == null or curve.point_count < 2:
		return {}
	var xform := route_xform(field)
	var baked := curve.get_baked_points()
	var nearest := Vector3.INF
	for i in baked.size() - 1:
		var a := xform * baked[i]
		var b := xform * baked[i + 1]
		if camera.is_position_behind(a) or camera.is_position_behind(b):
			continue
		var from := camera.unproject_position(a)
		var to := camera.unproject_position(b)
		var along := to - from
		var share := clampf((screen - from).dot(along) / maxf(along.length_squared(), 0.0001), 0.0, 1.0)
		var distance := screen.distance_to(from + along * share)
		if distance <= reach:
			reach = distance
			nearest = baked[i].lerp(baked[i + 1], share)
	if not nearest.is_finite():
		return {}
	# The new point goes between the two control points it lies between along the curve.
	var offset := curve.get_closest_offset(nearest)
	var index := 1
	while index < curve.point_count - 1 and curve.get_closest_offset(curve.get_point_position(index)) < offset:
		index += 1
	return {"index": index, "position": xform * nearest}

# --- Edits: one undo step each --------------------------------------------------------------------

## Lay every point of [param field]'s route on the terrain below the field: the XZ stays, the
## height becomes the ground's, and that ground is from now on the one the route was laid on. One
## undo step. False when there was nothing to do, or no ground to read (see
## [method TerrainGenerator.knows_ground_below]).
static func drape(history, field: TerrainFieldNode) -> bool:
	if field == null or history == null:
		return false
	var curve := curve_of(field)
	var generator := field.get_generator() as TerrainGenerator
	if curve == null or generator == null:
		return false
	if not generator.knows_ground_below():
		push_warning("[terrainy] Cannot drape '%s' now: the terrain is not built, or one node is isolated in the preview." % field.name)
		return false
	var to_route := route_xform(field).affine_inverse()
	var ground := field.route_points_on_ground()
	var moves := []
	for i in ground.size():
		var laid := to_route * ground[i]
		if not laid.is_equal_approx(curve.get_point_position(i)):
			moves.append([i, laid, curve.get_point_position(i)])
	if moves.is_empty() and not field.route_stale:
		return false
	history.create_action("Terrainy: drape %s" % field.name, UndoRedo.MERGE_DISABLE, field)
	for move in moves:
		history.add_do_method(curve, "set_point_position", move[0], move[1])
		history.add_undo_method(curve, "set_point_position", move[0], move[2])
	history.add_do_property(field, "route_ground", field.route_ground_now())
	_mark(history, field)
	history.commit_action()
	return true

## Accept the route of [param field] where it is: the ground under it as it is now becomes the
## ground it was laid on, which clears the stale marker and moves nothing. One undo step. False
## when the route is not stale, or there is no ground to read.
static func keep(history, field: TerrainFieldNode) -> bool:
	if field == null or history == null or not field.route_stale:
		return false
	var ground := field.route_ground_now()
	if ground.is_empty():
		return false
	history.create_action("Terrainy: keep %s as laid" % field.name, UndoRedo.MERGE_DISABLE, field)
	history.add_do_property(field, "route_ground", ground)
	_mark(history, field)
	history.commit_action()
	return true

## Add a point to the route of [param field] at [param index], on the terrain below the field at
## the XZ of [param world]. One undo step.
static func insert_point(history, field: TerrainFieldNode, index: int, world: Vector3) -> bool:
	var curve := curve_of(field)
	if curve == null or history == null or index < 0 or index > curve.point_count:
		return false
	world.y = ground_below(field, world)
	var local := route_xform(field).affine_inverse() * world
	history.create_action("Terrainy: add a point to %s" % field.name, UndoRedo.MERGE_DISABLE, field)
	history.add_do_method(curve, "add_point", local, Vector3.ZERO, Vector3.ZERO, index)
	history.add_undo_method(curve, "remove_point", index)
	_mark(history, field)
	history.commit_action()
	return true

## Remove point [param index] from the route of [param field]. One undo step, which puts the
## point back with its handles and tilt. False for a route of two points: it needs both.
static func remove_point(history, field: TerrainFieldNode, index: int) -> bool:
	var curve := curve_of(field)
	if curve == null or history == null or curve.point_count <= 2 or index < 0 or index >= curve.point_count:
		return false
	history.create_action("Terrainy: remove a point of %s" % field.name, UndoRedo.MERGE_DISABLE, field)
	history.add_do_method(curve, "remove_point", index)
	history.add_undo_method(curve, "add_point", curve.get_point_position(index),
		curve.get_point_in(index), curve.get_point_out(index), index)
	history.add_undo_method(curve, "set_point_tilt", index, curve.get_point_tilt(index))
	_mark(history, field)
	history.commit_action()
	return true

## The stale marker follows the edit at once, both ways: the ground below the field does not
## depend on the route, so there is no rebuild to wait for. Undo also puts back the ground the
## route was laid on, or a point that comes back would count as new.
static func _mark(history, field: TerrainFieldNode) -> void:
	history.add_do_method(field, "update_route_stale")
	history.add_undo_property(field, "route_ground", field.route_ground)
	history.add_undo_method(field, "update_route_stale")

# --- Viewport -------------------------------------------------------------------------------------

## The one selected node, if it is a corridor field with a route. Outside the editor (the headless
## tests) there is no selection.
func selected_route() -> TerrainFieldNode:
	var nodes := _selected_nodes()
	return route_of(nodes[0]) if nodes.size() == 1 else null

func _selected_nodes() -> Array[Node]:
	if not Engine.is_editor_hint():
		return []
	return EditorInterface.get_selection().get_selected_nodes()

## Ctrl+click on the selected route adds a point, Ctrl+Shift+click on one of its points removes
## it. Returns true when the event was used and must not reach the editor. A press on a point
## without Shift is left alone: it is the handle's, and the handle drags.
func handle_input(camera: Camera3D, event: InputEvent) -> bool:
	var click := event as InputEventMouseButton
	if click == null or click.button_index != MOUSE_BUTTON_LEFT or not click.pressed \
			or not click.is_command_or_control_pressed() or click.alt_pressed:
		return false
	var field := selected_route()
	if field == null:
		return false
	var point := point_at(field, camera, click.position)
	if click.shift_pressed:
		if point < 0:
			return false
		remove_point(undo_redo, field, point)
		return true
	if point >= 0:
		return false
	var place := segment_at(field, camera, click.position)
	if place.is_empty():
		return false
	return insert_point(undo_redo, field, place["index"], place["position"])

## What the hint line says while [param field] is selected.
static func hint_of(field: TerrainFieldNode) -> String:
	var hint := "%s route · Drag a point along the terrain · Ctrl+click the route: add a point · Ctrl+Shift+click a point: remove it" % field.name
	if field.route_stale and field.has_laid_route():
		hint += " · The terrain moved %.1f m under it: Drape Route" % field.route_drift
	return hint

## The hint line of the selected route, on the row below the grab tool's.
func draw_overlay(overlay: Control, _camera: Camera3D) -> void:
	var field := selected_route()
	if field == null:
		return
	var font := ThemeDB.fallback_font
	var font_size := ThemeDB.fallback_font_size
	var at := Vector2(16, 48 + 2 * font_size + 8)
	var hint := hint_of(field)
	overlay.draw_string_outline(font, at, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, 4, OUTLINE)
	overlay.draw_string(font, at, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size,
		WARN if field.route_stale and field.has_laid_route() else INK)
