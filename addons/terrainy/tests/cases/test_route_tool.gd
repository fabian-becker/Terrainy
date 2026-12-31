extends "res://addons/terrainy/tests/framework/test_case.gd"

## Routes on the terrain: the height below a node (the stack cut in front of it), Drape, the
## stale-route marker and point editing from the field (drag along the terrain, add, remove).

const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")
const RouteTool = preload("res://addons/terrainy/editor/route_tool.gd")
const Gizmos = preload("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
const BelowSampler = preload("res://addons/terrainy/gen/eval/below_sampler.gd")

## Stands in for the editor's undo manager (see test_editor_tools.gd): the calls recorded into a
## plain UndoRedo.
class History:
	var undo := UndoRedo.new()

	func create_action(action: String, merge: UndoRedo.MergeMode = UndoRedo.MERGE_DISABLE, _context: Object = null) -> void:
		undo.create_action(action, merge)

	func add_do_method(object: Object, method: StringName, ...args: Array) -> void:
		undo.add_do_method(Callable(object, method).bindv(args))

	func add_undo_method(object: Object, method: StringName, ...args: Array) -> void:
		undo.add_undo_method(Callable(object, method).bindv(args))

	func add_do_property(object: Object, property: StringName, value: Variant) -> void:
		undo.add_do_property(object, property, value)

	func add_undo_property(object: Object, property: StringName, value: Variant) -> void:
		undo.add_undo_property(object, property, value)

	func commit_action(execute: bool = true) -> void:
		undo.commit_action(execute)

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			undo.free()

## A route tool with a selection of its own: headless there is no editor selection.
class Route extends RouteTool:
	var selected: Array[Node] = []

	func _selected_nodes() -> Array[Node]:
		return selected

## A drawn road through the world-space [param points], not yet in the tree.
func _road(gen: TerrainGenerator, points: Array, kind: String = "Road") -> TerrainFieldNode:
	var draft := DrawTool.new(kind)
	for point in points:
		draft.add_point(point)
	return draft.make_node(gen) as TerrainFieldNode

func _hill(height: float, size: float, pos: Vector3, hill_name: String) -> TerrainFieldNode:
	var hill := make_field(height, Vector2(size, size), pos)
	hill.name = hill_name
	return hill

## The route points of [param road] in world space.
func _points(road: TerrainFieldNode) -> PackedVector3Array:
	return road.route_points()

## A camera looking at [param target] from [param from]. The headless viewport is 64 px across,
## so a test that tells two places apart on screen has to look from close by.
func _camera(gen: TerrainGenerator, from: Vector3 = Vector3(6, 40, 30), target: Vector3 = Vector3.ZERO) -> Camera3D:
	var cam := Camera3D.new()
	gen.add_child(cam)
	cam.global_position = from
	cam.look_at(target)
	return cam

func _ctrl_click(at: Vector2, shift: bool = false) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = MOUSE_BUTTON_LEFT
	e.pressed = true
	e.position = at
	e.ctrl_pressed = true
	e.shift_pressed = shift
	return e

func _has_warning(node: Node, fragment: String) -> bool:
	for warning in node._get_configuration_warnings():
		if fragment in warning:
			return true
	return false

## The composed heights at [param points] with [param off] switched off: the reference a height
## below a node is checked against. The nodes are switched back on, the terrain rebuilt.
func _without(gen: TerrainGenerator, off: Array, points: PackedVector3Array) -> PackedFloat32Array:
	for node in off:
		node.enabled = false
	gen.rebuild_now()
	var out := PackedFloat32Array()
	for point in points:
		out.append(gen.get_height_at(point))
	for node in off:
		node.enabled = true
	gen.rebuild_now()
	return out

func _check_same(got: PackedFloat32Array, want: PackedFloat32Array, what: String) -> void:
	t.check_eq(got.size(), want.size(), what + ": one height per point")
	for i in mini(got.size(), want.size()):
		t.check_almost_eq(got[i], want[i], "%s, point %d" % [what, i], 0.001)

# --- (a) The height below a node ------------------------------------------------------------------

func test_height_below_leaves_out_the_node_and_everything_above_it() -> void:
	var gen := make_generator()
	gen.position = Vector3(4, 3, -2)
	gen.base_height = 1.0
	# A plain folder is transparent, a Smooth reads its neighbours, a Global-space clamp runs last.
	var folder := Node3D.new()
	folder.name = "Landforms"
	var hill := _hill(10.0, 40.0, Vector3.ZERO, "Hill")
	folder.add_child(hill)
	var smooth := TerrainSmoothModifier.new()
	smooth.name = "Smooth"
	smooth.radius = 3.0
	build(gen, [folder, smooth])
	var road := _road(gen, [Vector3(-16, 6, -2), Vector3(24, 6, -2)])
	var group := TerrainFieldGroup.new()
	group.name = "Mounds"
	var mound := _hill(6.0, 24.0, Vector3(6, 0, 4), "Mound")
	group.add_child(mound)
	var cap := TerrainClampModifier.new()
	cap.name = "Cap"
	cap.space = TerrainTypes.Space.GLOBAL
	cap.use_min = false
	cap.max_height = 9.0
	build(gen, [road, group, cap])
	var points := PackedVector3Array([Vector3(4.3, 0, -2.2), Vector3(10.7, 50, 1.4),
		Vector3(-9.1, 0, -6.6), Vector3(20, 0, -2), Vector3(11.5, 0, 5.25)])
	var composed := PackedFloat32Array()
	for point in points:
		composed.append(gen.get_height_at(point))
	var rebuild := gen.get_rebuild_id()
	var below_hill := gen.get_heights_below(hill, points)
	var below_road := gen.get_heights_below(road, points)
	var below_group := gen.get_heights_below(group, points)
	var below_cap := gen.get_heights_below(cap, points)
	t.check_eq(gen.get_rebuild_id(), rebuild, "asking rebuilds nothing")
	t.check(not gen.is_rebuilding(), "and requests no rebuild")
	t.check(absf(composed[0] - below_road[0]) > 1.0, "on the road the composed terrain is the road, the ground below is the hill")
	t.check_almost_eq(gen.get_height_below(road, points[0]), below_road[0], "one point is the first of several", 0.00001)
	for h in below_hill:
		t.check_almost_eq(h, 4.0, "below the first node there is only the base: generator y + base height", 0.00001)
	_check_same(gen.get_heights_below(road.get_domain_path_node(), points), below_road, "the Route child reads the ground below its road")
	_check_same(gen.get_heights_below(mound, points), below_group, "a node in a group reads the ground below the group")
	_check_same(gen.get_heights_below(folder, points), below_hill, "a plain folder is cut in front of as it stands")
	# The references: the same terrain with the node and everything above it switched off.
	_check_same(below_road, _without(gen, [road, group, cap], points), "below the road: hill and smooth, no road, no mounds, no cap")
	_check_same(below_group, _without(gen, [group, cap], points), "below the group: the road is part of the ground")
	_check_same(below_cap, _without(gen, [cap], points), "below a Global-space node: the whole tree")
	t.check(absf(below_cap[4] - composed[4]) > 0.5, "which the cap then cuts")
	# The generator's own height range limits the ground as it limits the terrain.
	gen.max_height = 6.0
	gen.rebuild_now()
	var limited := gen.get_heights_below(road, points)
	t.check_almost_eq(limited[0], 3.0 + 6.0, "the ground is clamped to the generator's range", 0.00001)
	gen.max_height = 1000.0
	gen.rebuild_now()
	# What cannot be cut.
	var outside := Vector3(500, 0, 0)
	t.check_almost_eq(gen.get_height_below(road, outside), 4.0, "outside the terrain: generator y + base height", 0.00001)
	var stranger := Node3D.new()
	spawn(stranger)
	t.check_almost_eq(gen.get_height_below(stranger, points[0]), gen.get_height_at(points[0]),
		"a node of another tree has nothing to leave out", 0.00001)
	t.check(gen.knows_ground_below(), "there is ground to report")
	gen.preview_isolate_node = hill
	t.check(not gen.knows_ground_below(), "but not while one node is isolated")
	gen.preview_isolate_node = null

func test_height_below_composes_a_few_samples_and_not_the_grid() -> void:
	var gen := make_generator(128, 128.0)
	var hill := _hill(12.0, 60.0, Vector3.ZERO, "Hill")
	build(gen, [hill])
	var road := _road(gen, [Vector3(-30, 4, 0), Vector3(30, 4, 0)])
	build(gen, [road])
	var plan = gen.get_plan()
	var lower = BelowSampler.lower_plan(plan, {hill.get_instance_id(): true}, false)
	t.check_eq(lower.root.children.size(), 1, "the lower plan keeps the hill")
	t.check_eq(lower.root.children[0].node_id, hill.get_instance_id(), "and only the hill")
	t.check_eq(BelowSampler.lower_plan(plan, {}, false).root.children.size(), 0, "nothing below the first node")
	var cache: Dictionary = gen.get_eval_cache()
	var size := cache.size()
	var points := PackedVector2Array([Vector2(0.5, 0.5), Vector2(0.75, 0.5), Vector2(20, -3), Vector2(900, 900)])
	var heights := BelowSampler.sample(lower, cache, gen.get_grid(), points, 0.0)
	t.check_eq(cache.size(), size, "the generator's evaluation cache is only read")
	t.check_almost_eq(heights[0], gen.get_height_below(road, Vector3(0.5, 0, 0.5)), "the sampler is what the generator asks", 0.00001)
	t.check(heights[0] > 11.0, "the top of the hill, not the road across it")
	t.check_almost_eq(heights[3], 0.0, "a point outside the grid reads its edge", 0.00001)
	# Cheap enough to run for every route after every rebuild: far below one compose of the grid.
	var many := PackedVector3Array()
	for i in 24:
		many.append(Vector3(-28.0 + i * 2.4, 0, sin(i) * 3.0))
	var start := Time.get_ticks_usec()
	gen.get_heights_below(road, many)
	var elapsed_ms := (Time.get_ticks_usec() - start) / 1000.0
	t.check(elapsed_ms < 250.0, "24 points take %.1f ms" % elapsed_ms)

# --- (b) Drape ------------------------------------------------------------------------------------

func test_drape_lays_the_route_on_the_ground_below_it_as_one_undo_step() -> void:
	var gen := make_generator()
	gen.position = Vector3(0, 2, 0)
	var hill := _hill(10.0, 40.0, Vector3.ZERO, "Hill")
	build(gen, [hill])
	# A road straight through the hill, well below its top: a cutting.
	var road := _road(gen, [Vector3(-24, 2, 0), Vector3(0, 4, 1), Vector3(24, 2, 0)])
	build(gen, [road])
	var history := History.new()
	var before := _points(road)
	var ground := gen.get_heights_below(road, before)
	t.check(ground[1] > 10.0, "the ground below the middle point is the hill (%.2f), not the cutting" % ground[1])
	t.check_almost_eq(gen.get_height_at(before[1]), 4.0, "which the composed terrain shows", 0.05)
	t.check(RouteTool.can_drape(road), "a road can be draped")
	t.check(RouteTool.drape(history, road), "drape")
	t.check_eq(history.undo.get_history_count(), 1, "one undo step")
	t.check_eq(history.undo.get_current_action_name(), "Terrainy: drape Road", "named after the node")
	var after := _points(road)
	for i in after.size():
		t.check_almost_eq(after[i].x, before[i].x, "point %d keeps its X" % i, 0.0001)
		t.check_almost_eq(after[i].z, before[i].z, "point %d keeps its Z" % i, 0.0001)
		t.check_almost_eq(after[i].y, ground[i], "point %d lies on the ground below the road" % i, 0.0001)
	gen.rebuild_now()
	t.check_almost_eq(gen.get_height_at(after[1]), ground[1], "the road now runs over the hill", 0.3)
	_check_same(gen.get_heights_below(road, after), ground, "and the ground below it has not moved with it")
	t.check(not RouteTool.drape(history, road), "a draped route has nothing left to drape")
	t.check_eq(history.undo.get_history_count(), 1, "and adds no undo step")
	history.undo.undo()
	t.check_eq(_points(road), before, "undo puts every point back")
	history.undo.redo()
	t.check_eq(_points(road), after, "redo drapes again")
	# What is not draped.
	t.check(not RouteTool.can_drape(hill), "a hill has no route")
	var canyon := _road(gen, [Vector3(-10, 3, 12), Vector3(10, 3, 12)], "Canyon")
	build(gen, [canyon])
	t.check(RouteTool.route_of(canyon) != null and not RouteTool.can_drape(canyon), "a canyon cuts from its node's level: its route is not laid")
	gen.preview_isolate_node = road
	gen.rebuild_now()
	history.undo.undo()
	t.check(not RouteTool.drape(history, road), "no drape while a node is isolated: the committed terrain is that node alone")
	t.check_eq(_points(road), before, "and the route is left as it is")
	gen.preview_isolate_node = null

# --- (c) Stale marker -----------------------------------------------------------------------------

func test_a_route_goes_stale_when_the_ground_moves_and_drape_clears_it() -> void:
	var gen := make_generator()
	var hill := _hill(10.0, 30.0, Vector3(0, 0, 20), "Hill")
	build(gen, [hill])
	# Drawn on the ground as it is: flat here, the hill is off to the side.
	var road := _road(gen, [Vector3(-20, 0, -8), Vector3(0, 0, -8), Vector3(20, 0, -8)])
	build(gen, [road])
	t.check_eq(road.route_ground.size(), 0, "a fresh road has not been checked yet")
	t.check_eq(gen.refresh_route_markers(), 0, "a road just drawn follows the ground")
	t.check_eq(road.route_ground.size(), 3, "the first check notes the ground the route was laid on, per point")
	t.check(not road.route_stale and not _has_warning(road, "no longer follows"), "no marker, no warning")
	# The hill moves under the road. Nothing touches the road.
	var laid := _points(road)
	hill.position = Vector3(0, 0, -8)
	gen.rebuild_now()
	t.check_eq(_points(road), laid, "the route keeps the heights it was drawn with")
	t.check_almost_eq(gen.get_height_at(laid[1]), 0.0, "so it now cuts through the hill", 0.05)
	t.check_eq(gen.refresh_route_markers(), 1, "and is found stale after the rebuild")
	t.check(road.route_stale, "the road is marked")
	t.check_almost_eq(road.route_drift, 10.0, "by how far the ground moved under its worst point", 0.2)
	t.check(_has_warning(road, "no longer follows it"), "the scene dock says so")
	t.check(_has_warning(road, RouteTool.DRAPE) and _has_warning(road, RouteTool.KEEP), "and names both ways out")
	t.check("The terrain moved" in RouteTool.hint_of(road), "so does the hint line")
	t.check(not hill.route_stale and not _has_warning(hill, "no longer follows"), "a hill has no route to go stale")
	t.check_eq(gen.refresh_route_markers(), 1, "it stays marked: checking again changes nothing")
	# Drape lays the route on the new ground and clears the marker.
	var history := History.new()
	t.check(RouteTool.drape(history, road), "drape")
	t.check(not road.route_stale, "the marker clears with the drape, before any rebuild")
	t.check(not _has_warning(road, "no longer follows"), "and so does the warning")
	t.check(not ("The terrain moved" in RouteTool.hint_of(road)), "and the hint")
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "and it stays clear after the rebuild")
	t.check_almost_eq(gen.get_height_at(laid[1]), 10.0, "the road runs over the hill", 0.4)
	history.undo.undo()
	t.check(road.route_stale, "undoing the drape brings the marker back")
	t.check_eq(_points(road), laid, "with the route")
	history.undo.redo()
	t.check(not road.route_stale, "redo clears it again")
	# A small step stays inside the tolerance.
	hill.profile_height = 10.0 + TerrainFieldNode.ROUTE_TOLERANCE * 0.5
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "ground that moves less than the tolerance leaves the route alone")
	hill.profile_height = 10.0 + TerrainFieldNode.ROUTE_TOLERANCE * 3.0
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 1, "more than that marks it")
	# The other way out: keep the route where it is.
	var kept := _points(road)
	t.check(RouteTool.keep(history, road), "keep")
	t.check(not road.route_stale, "the marker clears")
	t.check_eq(_points(road), kept, "and nothing moved")
	t.check_eq(history.undo.get_current_action_name(), "Terrainy: keep Road as laid", "one undo step of its own")
	t.check(not RouteTool.keep(history, road), "a route that is not stale has nothing to keep")
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "it stays clear")
	history.undo.undo()
	t.check(road.route_stale, "undo brings the marker back")
	history.undo.redo()
	# Nothing is checked, and nothing forgotten, while one node is shown alone.
	var ground := road.route_ground
	gen.preview_isolate_node = hill
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "no check while a node is isolated")
	t.check(not road.update_route_stale(), "the road keeps its state")
	t.check_eq(road.route_ground, ground, "and the ground it was laid on")
	gen.preview_isolate_node = null

func test_a_grade_or_a_place_the_author_sets_is_not_a_finding() -> void:
	var gen := make_generator()
	var hill := _hill(10.0, 30.0, Vector3.ZERO, "Hill")
	build(gen, [hill])
	# A river graded straight through the hill: 10 m below the ground in the middle, on purpose.
	var river := _road(gen, [Vector3(-24, 0, 0), Vector3(0, 0, 0), Vector3(24, 0, 0)], "River")
	var canyon := _road(gen, [Vector3(-24, 0, 12), Vector3(24, 0, 12)], "Canyon")
	build(gen, [river, canyon])
	t.check(river.has_laid_route() and not canyon.has_laid_route(), "a river is laid on the terrain, a canyon is not")
	t.check_eq(gen.refresh_route_markers(), 0, "a route far below the ground is not stale: the ground has not moved")
	var curve := river.get_domain_path_node().curve
	# The grade pin: up and down in place.
	curve.set_point_position(1, curve.get_point_position(1) + Vector3.UP * 4.0)
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "a point lifted by hand is the author's grade")
	# The Path3D editor: a point moved sideways, off the hill.
	curve.set_point_position(1, curve.get_point_position(1) + Vector3(0, 0, 22))
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "a point moved to another place is laid anew there")
	# The whole river slid across the terrain.
	river.position += Vector3(3, 0, 5)
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "and so is a route that was moved as a whole")
	# The generator moved: the ground goes with it.
	gen.position += Vector3(7, 2, -3)
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 0, "a terrain that moves takes its routes along")
	# A scene from before the check: nothing is known about the ground it was laid on.
	river.route_ground = PackedVector3Array()
	t.check_eq(gen.refresh_route_markers(), 0, "a route without a record starts one")
	t.check_eq(river.route_ground.size(), 3, "from the ground as it is")
	t.check_eq(canyon.route_ground.size(), 0, "a canyon keeps none")
	# But the ground itself: that is a finding, here under the two ends the hill does not reach.
	gen.base_height = 2.0
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 1, "the base rises under the river")
	t.check(river.route_stale and not canyon.route_stale, "the river is marked, the canyon beside it is not")
	t.check_almost_eq(river.route_drift, 2.0, "by the rise", 0.01)
	river.elevation_origin = TerrainTypes.ElevationOrigin.LOCAL
	t.check(not river.update_route_stale(), "a route that no longer gives the height is no longer checked")
	t.check(not _has_warning(river, "no longer follows"), "and does not warn")

# --- (d) Editing the route from the field ---------------------------------------------------------

func test_a_route_point_slides_along_the_ground_below_the_road() -> void:
	var gen := make_generator()
	var hill := _hill(10.0, 40.0, Vector3.ZERO, "Hill")
	build(gen, [hill])
	var road := _road(gen, [Vector3(-24, 0, 0), Vector3(0, 0, 0), Vector3(24, 0, 0)])
	build(gen, [road])
	var cam := _camera(gen)
	var curve := road.get_domain_path_node().curve
	var others := [curve.get_point_position(0), curve.get_point_position(2)]
	var revision := road.revision
	# Onto the flank of the hill. The pointer aims at the ground there, wherever the road cuts now.
	var aim := Vector3(6, 0, 8)
	aim.y = gen.get_height_below(road, aim)
	Gizmos._drag_corridor(road, Gizmos.FIRST_POINT + 1, cam, cam.unproject_position(aim))
	var moved := _points(road)[1]
	t.check(road.revision > revision, "the drag changes the route")
	t.check_almost_eq(moved.x, aim.x, "the point goes where the pointer meets the ground (X)", 0.15)
	t.check_almost_eq(moved.z, aim.z, "(Z)", 0.15)
	t.check_almost_eq(moved.y, gen.get_height_below(road, moved), "and lies on the ground below the road", 0.0001)
	t.check(moved.y > 3.0, "the hill, not the road's own cut: %.2f" % moved.y)
	t.check_eq([curve.get_point_position(0), curve.get_point_position(2)], others, "the other points stay")
	# The road rebuilds under the point; the ground below it does not, so the next drag event agrees.
	gen.rebuild_now()
	Gizmos._drag_corridor(road, Gizmos.FIRST_POINT + 1, cam, cam.unproject_position(aim))
	t.check_almost_eq(_points(road)[1].distance_to(moved), 0.0, "a second event at the same place leaves the point there", 0.15)
	# A pointer that misses the ground (the sky) leaves the point alone.
	var kept := curve.get_point_position(1)
	Gizmos._drag_corridor(road, Gizmos.FIRST_POINT + 1, cam, Vector2(cam.get_viewport().get_visible_rect().size.x * 0.5, -4000.0))
	t.check_eq(curve.get_point_position(1), kept, "no ground under the pointer, no move")
	Gizmos._drag_corridor(road, Gizmos.FIRST_POINT + 9, cam, cam.unproject_position(aim))
	t.check_eq(curve.point_count, 3, "a handle of a point that is gone does nothing")
	# The two handles of a point: its grade pin moves it up and down, as before.
	t.check_eq(Gizmos._route_index(Gizmos.FIRST_POINT + 2), 2, "a point handle names its point")
	t.check_eq(Gizmos._route_index(Gizmos.Handle.FIRST_GRADE + 2), 2, "and so does its grade pin")
	var flat := _points(road)[2]
	Gizmos._drag_corridor(road, Gizmos.Handle.FIRST_GRADE + 2, cam, cam.unproject_position(flat + Vector3.UP * (3.0 + Gizmos.PIN_HEIGHT)))
	t.check_almost_eq(_points(road)[2].y, flat.y + 3.0, "the grade pin still lifts the point", 0.05)
	t.check_almost_eq(_points(road)[2].x, flat.x, "straight up", 0.0001)

func test_ctrl_click_adds_a_route_point_and_ctrl_shift_click_removes_one() -> void:
	var gen := make_generator()
	var hill := _hill(8.0, 20.0, Vector3(12, 0, 0), "Hill")
	build(gen, [hill])
	var road := _road(gen, [Vector3(-24, 0, 0), Vector3(0, 0, 0), Vector3(24, 0, 0)])
	build(gen, [road])
	var cam := _camera(gen, Vector3(10, 14, 6), Vector3(10, 0, 0))
	var curve := road.get_domain_path_node().curve
	var tool := Route.new()
	var history := History.new()
	tool.undo_redo = history
	var on_route := cam.unproject_position(Vector3(10, 0, 0))
	var on_point := cam.unproject_position(Vector3(0, 0, 0))
	# Nothing selected, or something else: the click is the editor's.
	t.check(not tool.handle_input(cam, _ctrl_click(on_route)), "no route selected, nothing taken")
	tool.selected = [hill]
	t.check(not tool.handle_input(cam, _ctrl_click(on_route)), "a hill has no route")
	tool.selected = [road.get_domain_path_node()]
	t.check(not tool.handle_input(cam, _ctrl_click(on_route)), "the Route child is Godot's Path3D editor's")
	tool.selected = [road]
	t.check_eq(tool.selected_route(), road, "the selected road")
	var plain := _ctrl_click(on_route)
	plain.ctrl_pressed = false
	t.check(not tool.handle_input(cam, plain), "a click without Ctrl is not taken")
	var release := _ctrl_click(on_route)
	release.pressed = false
	t.check(not tool.handle_input(cam, release), "nor a release")
	t.check(not tool.handle_input(cam, _ctrl_click(cam.unproject_position(Vector3(10, 0, 14)))), "nor a Ctrl+click beside the route")
	t.check(not tool.handle_input(cam, _ctrl_click(on_point)), "Ctrl+click on a point is its handle's")
	t.check_eq(curve.point_count, 3, "nothing changed so far")
	# Add: between the two points the click lies between, on the ground below the road.
	t.check_eq(RouteTool.segment_at(road, cam, on_route).get("index", -1), 2, "the click is between points 2 and 3")
	t.check_eq(RouteTool.segment_at(road, cam, cam.unproject_position(Vector3(-12, 0, 0))).get("index", -1), 1, "and one further left between 1 and 2")
	t.check(tool.handle_input(cam, _ctrl_click(on_route)), "Ctrl+click on the route is taken")
	t.check_eq(curve.point_count, 4, "a point was added")
	var added := _points(road)[2]
	t.check_almost_eq(added.x, 10.0, "where the click met the route", 0.3)
	t.check_almost_eq(added.z, 0.0, "on its line", 0.05)
	t.check_almost_eq(added.y, gen.get_height_below(road, added), "on the ground below the road", 0.0001)
	t.check(added.y > 5.0, "which is the hill there: %.2f" % added.y)
	t.check_eq(history.undo.get_history_count(), 1, "one undo step")
	t.check(not road.route_stale, "a point added on the ground leaves the route on it")
	t.check_eq(road.route_ground.size(), 4, "and is noted with the ground it was laid on")
	history.undo.undo()
	t.check_eq(curve.point_count, 3, "undo removes the point")
	history.undo.redo()
	t.check_eq(_points(road)[2], added, "redo adds it again, in the same place")
	# Remove: Ctrl+Shift+click on a point. Here the one the hill has since grown under.
	hill.profile_height = 14.0
	gen.rebuild_now()
	t.check_eq(gen.refresh_route_markers(), 1, "the hill grew under the new point")
	var on_added := cam.unproject_position(added)
	t.check_eq(RouteTool.point_at(road, cam, on_added), 2, "the point under the pointer")
	t.check_eq(RouteTool.point_at(road, cam, on_added + Vector2(0, 24)), -1, "none beside it")
	t.check(not tool.handle_input(cam, _ctrl_click(on_added + Vector2(0, 24), true)), "Ctrl+Shift+click beside a point is not taken")
	curve.set_point_tilt(2, 0.25)
	curve.set_point_out(2, Vector3(1, 0, 0))
	t.check(tool.handle_input(cam, _ctrl_click(on_added, true)), "Ctrl+Shift+click on a point is taken")
	t.check_eq(curve.point_count, 3, "the point is gone")
	t.check(not road.route_stale, "and with it the marker, at once")
	t.check_eq(history.undo.get_history_count(), 2, "one more undo step")
	history.undo.undo()
	t.check_eq(curve.point_count, 4, "undo puts it back")
	t.check(road.route_stale, "marker and all")
	t.check_eq(_points(road)[2], added, "in its place")
	t.check_almost_eq(curve.get_point_tilt(2), 0.25, "with its tilt", 0.0001)
	t.check_eq(curve.get_point_out(2), Vector3(1, 0, 0), "and its handles")
	history.undo.redo()
	# A route needs two points.
	t.check(tool.handle_input(cam, _ctrl_click(on_point, true)), "remove the middle point")
	t.check_eq(curve.point_count, 2, "two are left")
	var steps := history.undo.get_history_count()
	t.check(tool.handle_input(cam, _ctrl_click(cam.unproject_position(_points(road)[0]), true)), "the click on an end is still taken")
	t.check_eq(curve.point_count, 2, "but a route keeps its last two points")
	t.check_eq(history.undo.get_history_count(), steps, "and no undo step is made")
	t.check(not RouteTool.remove_point(history, road, 0), "remove_point says so")
