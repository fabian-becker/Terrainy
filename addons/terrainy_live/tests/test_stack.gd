extends "res://addons/terrainy_live/tests/case.gd"

## The one rule: a node acts only inside its parent, top to bottom.

func test_an_effect_stays_inside_its_area() -> void:
	var g := terrain()
	flat(area(g, Vector3(20, 0, -10), Vector2(30, 20)), 10.0)
	await settle(g)
	t.near("middle", h(g, 20, -10), 10.0)
	t.near("inside the edge", h(g, 34, -10), 10.0)
	t.near("outside", h(g, 36, -10), 0.0)
	t.near("outside in z", h(g, 20, 2), 0.0)

func test_an_effect_under_the_terrain_is_everywhere() -> void:
	var g := terrain()
	flat(g, 3.0)
	await settle(g)
	t.near("corner", h(g, -64, -64), 3.0)
	t.near("other corner", h(g, 64, 64), 3.0)

func test_nested_areas_are_clipped() -> void:
	var g := terrain()
	var outer := area(g, Vector3.ZERO, Vector2(40, 40))
	flat(area(outer, Vector3(20, 0, 0), Vector2(40, 20)), 5.0)
	await settle(g)
	t.near("in both", h(g, 10, 0), 5.0)
	t.near("only in the inner one", h(g, 30, 0), 0.0)
	t.near("only in the outer one", h(g, -10, 0), 0.0)

func test_order_decides() -> void:
	var g := terrain()
	var pad := area(g, Vector3(0, 7, 0), Vector2(40, 40))
	effect(pad, TerrainLevel, {"follow_ground": false})
	var hill := area(g, Vector3.ZERO, Vector2(40, 40))
	flat(hill, 10.0)
	await settle(g)
	t.near("hill on the pad", h(g, 0, 0), 17.0)
	g.move_child(hill, 0)
	await settle(g)
	t.near("pad in the hill", h(g, 0, 0), 7.0)

func test_order_inside_a_folder_decides() -> void:
	var g := terrain()
	var folder := Node3D.new()
	g.add_child(folder)
	var pad := area(folder, Vector3(0, 7, 0), Vector2(40, 40))
	effect(pad, TerrainLevel, {"follow_ground": false})
	var hill := area(folder, Vector3.ZERO, Vector2(40, 40))
	flat(hill, 10.0)
	await settle(g)
	t.near("hill on the pad", h(g, 0, 0), 17.0)
	folder.move_child(hill, 0)
	await settle(g)
	t.near("pad in the hill", h(g, 0, 0), 7.0)

func test_hidden_disabled_and_removed_do_nothing() -> void:
	var g := terrain()
	var hill := area(g, Vector3.ZERO, Vector2(40, 40))
	var up := flat(hill, 10.0)
	await settle(g)
	t.near("on", h(g, 0, 0), 10.0)
	hill.visible = false
	await settle(g)
	t.near("hidden", h(g, 0, 0), 0.0)
	hill.visible = true
	up.enabled = false
	await settle(g)
	t.near("disabled", h(g, 0, 0), 0.0)
	up.enabled = true
	await settle(g)
	t.near("back on", h(g, 0, 0), 10.0)
	hill.queue_free()
	await settle(g)
	t.near("deleted", h(g, 0, 0), 0.0)

func test_an_area_turns_grows_and_sits_on_a_moved_terrain() -> void:
	var g := terrain()
	g.position = Vector3(100, 50, -30)
	g.rotation.y = 0.7
	var a := area(g, Vector3(10, 0, 5), Vector2(40, 4))
	a.rotation.y = PI / 2
	a.scale = Vector3(0.5, 1, 2)
	flat(a, 6.0)
	await settle(g)
	t.near("along the turned area", h(g, 10, 14), 56.0, 0.02)
	t.near("beyond its end", h(g, 10, 17), 50.0, 0.02)
	t.near("across it", h(g, 13, 5), 56.0, 0.02)
	t.near("beyond its side", h(g, 16, 5), 50.0, 0.02)

func test_forms() -> void:
	var g := terrain()
	var a := area(g, Vector3.ZERO, Vector2(80, 80), 0.0, TerrainArea.Shape.ELLIPSE)
	var up: TerrainRaise = effect(a, TerrainRaise, {"height": 20.0, "form": TerrainRaise.Form.CONE})
	await settle(g)
	t.near("cone top", h(g, 0, 0), 20.0)
	t.near("cone half way", h(g, 20, 0), 10.0, 0.05)
	up.form = TerrainRaise.Form.DOME
	await settle(g)
	t.near("dome half way", h(g, 20, 0), 10.0, 0.05)
	t.near("dome near the edge", h(g, 36, 0), 20.0 * smoothstep(0.0, 1.0, 0.1), 0.05)
	up.custom_form = Curve.new()
	up.custom_form.add_point(Vector2(0, 0.5))
	up.custom_form.add_point(Vector2(1, 0.5))
	up.form = TerrainRaise.Form.CUSTOM
	await settle(g)
	t.near("custom", h(g, 20, 0), 10.0, 0.05)
	up.custom_form.set_point_value(0, 1.0)
	up.custom_form.set_point_value(1, 1.0)
	await settle(g)
	t.near("custom, curve edited", h(g, 20, 0), 20.0, 0.05)

func test_relief_moves_with_its_area() -> void:
	var g := terrain()
	var a := area(g, Vector3(-20, 0, 0), Vector2(40, 40))
	effect(a, TerrainRoughen, {"amount": 5.0, "feature_size": 12.0})
	await settle(g)
	var before := PackedFloat32Array()
	for i in 9:
		before.append(h(g, -36 + i * 4, 3))
	var spread := Array(before).max() - Array(before).min() as float
	t.check("there is relief", spread > 1.0, spread)
	a.position.x = 16.0
	await settle(g)
	for i in 9:
		t.near("same relief %d" % i, h(g, i * 4, 3), before[i])

func test_every_style_gives_relief_and_keeps_the_height() -> void:
	var g := terrain(1024, 2.0)
	flat(g, 30.0)
	var r: TerrainRoughen = effect(g, TerrainRoughen, {"amount": 5.0})
	for style: String in TerrainRoughen.Style:
		r.style = TerrainRoughen.Style[style]
		for values in [[20.0, 4, 1], [30.0, 1, 77]]:
			r.feature_size = values[0]
			r.detail = values[1]
			r.noise_seed = values[2]
			await settle(g)
			var low := INF
			var high := -INF
			var sum := 0.0
			for v in g._heights.values:
				low = minf(low, v)
				high = maxf(high, v)
				sum += v
			t.check("%s: relief" % style, high - low > 2.0 and high < 37.0 and low > 23.0, [low, high])
			t.near("%s: no higher and no lower as a whole" % style, sum / g._heights.values.size(), 30.0, 0.15)

func test_relief_can_grow_toward_the_middle() -> void:
	var g := terrain()
	var a := area(g, Vector3.ZERO, Vector2(120, 120), 0.0, TerrainArea.Shape.ELLIPSE)
	effect(a, TerrainRoughen, {"amount": 5.0, "feature_size": 8.0, "toward_middle": 1.0})
	await settle(g)
	var edge := 0.0
	for i in 60:
		var at := Vector2.from_angle(i * TAU / 60) * 58
		edge = maxf(edge, absf(h(g, at.x, at.y)))
	t.check("calm at the edge", edge < 0.25, edge)

func test_smooth_softens_only_inside() -> void:
	var g := terrain()
	flat(area(g, Vector3(0, 0, 0), Vector2(20, 100)), 10.0)
	effect(area(g, Vector3(0, 0, 30), Vector2(80, 40)), TerrainSmooth, {"radius": 6.0})
	await settle(g)
	t.check("a slope where it is smoothed", h(g, 11, 30) > 2.0 and h(g, 11, 30) < 5.0, h(g, 11, 30))
	t.near("still a step elsewhere", h(g, 11, -30), 0.0)
	t.near("still a step elsewhere, top", h(g, 9, -30), 10.0)

func test_level_cut_and_fill() -> void:
	var g := terrain()
	flat(area(g, Vector3(-20, 0, 0), Vector2(40, 60)), 10.0)
	var pad := area(g, Vector3(0, 5, 0), Vector2(60, 20))
	var level: TerrainLevel = effect(pad, TerrainLevel, {"follow_ground": false})
	await settle(g)
	t.near("cut", h(g, -10, 0), 5.0)
	t.near("filled", h(g, 10, 0), 5.0)
	level.only = TerrainLevel.Only.CUT
	await settle(g)
	t.near("cut only: cut", h(g, -10, 0), 5.0)
	t.near("cut only: not filled", h(g, 10, 0), 0.0)
	level.only = TerrainLevel.Only.FILL
	await settle(g)
	t.near("fill only: not cut", h(g, -10, 0), 10.0)
	t.near("fill only: filled", h(g, 10, 0), 5.0)

func test_an_area_can_level_to_the_ground_in_its_middle() -> void:
	var g := terrain()
	var hill := area(g, Vector3.ZERO, Vector2(100, 100), 0.0, TerrainArea.Shape.ELLIPSE)
	var up: TerrainRaise = effect(hill, TerrainRaise, {"height": 20.0, "form": TerrainRaise.Form.CONE})
	effect(area(g, Vector3(20, 0, 0), Vector2(16, 16)), TerrainLevel, {"offset": 1.0})
	await settle(g)
	t.near("one height, one side", h(g, 14, 0), 13.0, 0.05)
	t.near("one height, other side", h(g, 27, 0), 13.0, 0.05)
	up.height = 40.0
	await settle(g)
	t.near("follows the hill", h(g, 27, 0), 25.0, 0.05)

func test_a_road_follows_the_ground() -> void:
	var g := terrain()
	var hill := area(g, Vector3.ZERO, Vector2(80, 80), 0.0, TerrainArea.Shape.ELLIPSE)
	var up: TerrainRaise = effect(hill, TerrainRaise, {"height": 16.0})
	var road := path(g, [Vector3(-60, 0, 0), Vector3(60, 0, 0)], 8.0, 0.5)
	var level: TerrainLevel = effect(road, TerrainLevel, {"even_out": 0.0})
	await settle(g)
	t.near("on top of the hill", h(g, 0, 0), 16.0, 0.05)
	t.near("flat across", h(g, 20, 0.9), h(g, 20, 0), 0.02)
	t.near("on the plain", h(g, -58, 0), 0.0, 0.05)
	up.height = 30.0
	await settle(g)
	t.near("still on top after the hill grew", h(g, 0, 0), 30.0, 0.05)
	level.even_out = 60.0
	await settle(g)
	t.check("evened out: a cut through the top", h(g, 0, 0) < 27.0 and h(g, 0, 0) > 10.0, h(g, 0, 0))
	t.near("the ends stay on the ground", h(g, -60, 0), 0.0, 0.05)
	t.near("beside the road nothing changed", h(g, 0, 6), 30.0 * smoothstep(0.0, 1.0, 1.0 - 6.0 / 40.0), 0.01)

func test_water_only_runs_down() -> void:
	var g := terrain(256)
	var slope := area(g, Vector3(-128, 0, 0), Vector2(512, 2000), 0.0)
	effect(slope, TerrainRaise, {"height": 40.0, "form": TerrainRaise.Form.CONE})
	var hump := area(g, Vector3(20, 0, 0), Vector2(60, 60), 0.0, TerrainArea.Shape.ELLIPSE)
	effect(hump, TerrainRaise, {"height": 25.0})
	var dip := area(g, Vector3(-60, 0, 0), Vector2(30, 30), 0.0, TerrainArea.Shape.ELLIPSE)
	effect(dip, TerrainRaise, {"height": -6.0})
	var river := path(g, [Vector3(-110, 0, 0), Vector3(110, 0, 0)], 10.0, 0.5)
	var level: TerrainLevel = effect(river, TerrainLevel, {"even_out": 10.0, "offset": -2.0})
	var climbs := func() -> float:
		var most := 0.0
		for x in range(-109, 109):
			most = maxf(most, h(g, x + 1, 0) - h(g, x, 0))
		return most
	await settle(g)
	t.check("a road goes over the hump", climbs.call() > 0.3, climbs.call())
	level.downhill = true
	await settle(g)
	t.check("water never climbs", climbs.call() < 0.001, climbs.call())
	t.check("it cuts through the hump", h(g, 20, 0) < h(g, 20, 12) - 10.0, [h(g, 20, 0), h(g, 20, 12)])
	var bed := h(g, 20, 0)
	river.curve.clear_points()
	river.curve.add_point(Vector3(110, 0, 0))
	river.curve.add_point(Vector3(-110, 0, 0))
	await settle(g)
	t.near("drawn from the other end it is the same river", h(g, 20, 0), bed, 0.01)

func test_a_path_can_use_its_own_heights() -> void:
	var g := terrain()
	flat(g, 10.0)
	var river := path(g, [Vector3(-60, 8, 0), Vector3(60, 2, 0)], 12.0, 0.5)
	effect(river, TerrainLevel, {"follow_ground": false, "only": TerrainLevel.Only.CUT, "offset": -1.0})
	await settle(g)
	t.near("half way down", h(g, 0, 0), 4.0, 0.05)
	t.near("a quarter down", h(g, -30, 0), 5.5, 0.05)
	t.near("the bank", h(g, 0, 8), 10.0)
	river.curve.set_point_position(1, Vector3(60, 6, 0))
	await settle(g)
	t.near("point moved", h(g, 0, 0), 6.0, 0.05)

func test_a_long_winding_path_is_exact() -> void:
	var g := terrain(256)
	var points := PackedVector3Array()
	for i in 60:
		points.append(Vector3(-118 + i * 4, 0, sin(i * 0.9) * 40))
	var p := path(g, points, 6.0)
	flat(p, 2.0)
	await settle(g)
	var wrong := 0
	for i in 2000:
		var at := Vector2(-120 + (i * 37) % 240, -60 + (i * 53) % 120)
		var best := INF
		for k in points.size() - 1:
			var on := Geometry2D.get_closest_point_to_segment(at, Vector2(points[k].x, points[k].z), Vector2(points[k + 1].x, points[k + 1].z))
			best = minf(best, on.distance_to(at))
		if absf(best - 3.0) > 0.35 and (h(g, at.x, at.y) > 1.0) != (best < 3.0):
			wrong += 1
	t.check("inside and outside agree with the exact distance", wrong == 0, wrong)
