extends "res://addons/terrainy_live/tests/case.gd"

## The terrain as a whole: surfaces, collision, picking, saving.

func test_surfaces_cover_by_slope_height_and_order() -> void:
	var g := terrain()
	var a := area(g, Vector3.ZERO, Vector2(100, 100), 0.0, TerrainArea.Shape.ELLIPSE)
	effect(a, TerrainRaise, {"height": 60.0, "form": TerrainRaise.Form.CONE})
	var grass := TerrainMaterial.new()
	var rock := TerrainMaterial.new()
	var snow := TerrainMaterial.new()
	effect(g, TerrainSurface, {"material": grass})
	effect(g, TerrainSurface, {"material": rock, "slope_from": 35.0})
	effect(g, TerrainSurface, {"material": snow, "height_from": 40.0, "height_blend": 1.0})
	await settle(g)
	var maps := g._gpu.read_maps()
	var splat: Image = maps["splats"][0]
	var at := func(x: int, z: int) -> Color: return splat.get_pixel(x + 64, z + 64)
	t.near("grass on the plain", at.call(-60, -60).r, 1.0)
	t.near("rock on the slope", at.call(40, 0).g, 1.0)
	t.near("no grass under the rock", at.call(40, 0).r, 0.0)
	t.near("snow on top", at.call(8, 0).b, 1.0)
	t.near("no rock under the snow", at.call(8, 0).g, 0.0)

func test_materials_are_shared() -> void:
	var g := terrain()
	var one := TerrainMaterial.new()
	for i in 20:
		effect(area(g, Vector3(i, 0, 0), Vector2(10, 10)), TerrainSurface, {"material": one})
	await settle(g)
	t.check("20 surfaces, one slot", g._stack.materials.size() == 1, g._stack.materials.size())

func test_a_warning_when_the_cells_get_larger_than_asked_for() -> void:
	for row: Array in [[4096.0, 1.0, false], [8192.0, 2.0, false], [300.0, 0.7, false], [4096.0, 0.1, true], [8192.0, 1.0, true], [4097.0, 1.0, true]]:
		var g := terrain(row[0], row[1])
		var warned := Array(g._get_configuration_warnings()).any(func(w): return w.contains("Cell Size"))
		t.check("%s m with cells of %s m" % [row[0], row[1]], warned == row[2], g._get_configuration_warnings())
		g.free()

func test_forty_materials() -> void:
	var g := terrain()
	effect(g, TerrainSurface, {"material": TerrainMaterial.new()})
	await settle(g)
	t.check("few materials, little memory", g._stack.splat_layers() == 2)
	# A field of squares, each with a material of its own.
	var squares := []
	for i in 39:
		var where := Vector3(i % 8 * 14 - 49, 0, i / 8 * 14 - 49)
		squares.append(area(g, where, Vector2(10, 10)))
		effect(squares[i], TerrainSurface, {"material": TerrainMaterial.new()})
	await settle(g)
	t.check("the storage grows", g._stack.materials.size() == 40 and g._stack.splat_layers() == 10, g._stack.splat_layers())
	var splats: Array = g._gpu.read_maps()["splats"]
	t.check("so do the maps", splats.size() == 10, splats.size())
	var weights := func(at: Vector3) -> Array:
		var out := []
		for image: Image in splats:
			var c := image.get_pixel(int(at.x) + 64, int(at.z) + 64)
			out.append_array([c.r, c.g, c.b, c.a])
		return out
	var wrong := 0
	for i in 39:
		var found: Array = weights.call(squares[i].position)
		for slot in found.size():
			if absf(found[slot] - (1.0 if slot == i + 1 else 0.0)) > 0.01:
				wrong += 1
	t.check("each square has its own material and nothing else", wrong == 0, wrong)
	t.near("between them lies the first one", weights.call(Vector3(-42, 0, -42))[0], 1.0)
	for square in squares.slice(2):
		square.free()
	await settle(g)
	splats = g._gpu.read_maps()["splats"]
	t.check("and it shrinks again", splats.size() == 2 and g._stack.materials.size() == 3, splats.size())
	t.near("with the right material", weights.call(squares[1].position)[2], 1.0)

func test_more_materials_than_there_is_room_for() -> void:
	var g := terrain()
	for i in 258:
		effect(g, TerrainSurface, {"material": TerrainMaterial.new()})
	t.root.add_child(g)
	t.check("256, and a warning for the rest", preload("res://addons/terrainy_live/core/stack_encoder.gd").encode(g).materials.size() == 256)
	await settle(g)

func test_collision_is_the_ground() -> void:
	for cell: float in [1.0, 0.37, 2.5]:
		var g := terrain(128 * cell, cell)
		g.position = Vector3(3, 4, 5)
		g.rotation.y = 0.4
		effect(g, TerrainRoughen, {"amount": 9.0 * cell, "feature_size": 30.0 * cell})
		await settle(g)
		await t.physics_frame
		await t.physics_frame
		var space := g.get_world_3d().direct_space_state
		var worst := 0.0
		var missed := 0
		for i in 300:
			# Off the grid on purpose: Godot Physics lets a ray pass that goes exactly through a sample
			# of any height map shape. Jolt does not.
			var p := Vector3(-60.0 + (i * 37) % 120 + 0.31, 0, -60.0 + (i * 53) % 120 + 0.17) * cell
			var top := g.to_global(p + Vector3.UP * 100 * cell)
			var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(top, g.to_global(p + Vector3.DOWN * 100 * cell)))
			if hit.is_empty():
				missed += 1
			else:
				worst = maxf(worst, absf(hit["position"].y - g.height_at(top)))
		t.check("every ray hits, cell %.2f" % cell, missed == 0, missed)
		t.check("at the right height, cell %.2f" % cell, worst < 0.005 * cell, worst)
		g.free()

func test_a_ball_lands_and_rests_on_the_ground() -> void:
	var g := terrain(160, 2.5)
	var a := area(g, Vector3.ZERO, Vector2(100, 100))
	flat(a, 12.0)
	await settle(g)
	var ball := RigidBody3D.new()
	var shape := CollisionShape3D.new()
	shape.shape = SphereShape3D.new()
	ball.add_child(shape)
	ball.position = Vector3(4.3, 14, 3.1)
	t.root.add_child(ball)
	for i in 100:
		await t.physics_frame
	t.near("half its size above the ground", ball.position.y, 12.5, 0.06)

func test_only_changed_chunks_get_new_collision() -> void:
	var g := terrain(256)
	var a := area(g, Vector3(-100, 0, -100), Vector2(20, 20))
	var up := flat(a, 5.0)
	await settle(g)
	var made := []
	for i in 16:
		made.append(g._body.shape_owner_get_shape(g._body._owners[i], 0).map_data.duplicate())
	g._body._queue.clear()
	up.height = 9.0
	await t.process_frame
	while g._settled_run != g._run:
		await t.process_frame
	t.check("queue holds the one chunk that changed", g._body._queue.size() <= 1, g._body._queue.keys())
	await settle(g)
	t.check("the changed chunk is new", g._body.shape_owner_get_shape(g._body._owners[0], 0).map_data != made[0])

func test_picking_agrees_with_the_ground() -> void:
	var g := terrain(256)
	effect(g, TerrainRoughen, {"amount": 20.0, "feature_size": 60.0})
	g.position.y = 5.0
	await settle(g)
	await t.physics_frame
	await t.physics_frame
	var space := g.get_world_3d().direct_space_state
	var missed := 0
	var worst := 0.0
	var start := Time.get_ticks_usec()
	var spent := 0
	for i in 200:
		var from := Vector3(-180, 90, -150 + i)
		var to := Vector3(-100 + (i * 37) % 200, 0, -100 + (i * 53) % 200)
		var dir := (to - from).normalized()
		start = Time.get_ticks_usec()
		var hit := g.raycast(from, dir)
		spent += Time.get_ticks_usec() - start
		var truth := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + dir * 600))
		if truth.is_empty() != (not hit.is_finite()):
			missed += 1
		elif hit.is_finite():
			worst = maxf(worst, hit.distance_to(truth["position"]))
	t.check("hits and misses agree", missed == 0, missed)
	t.check("same place", worst < 0.6, worst)
	print("     one pick: %.2f ms" % (spent / 200000.0))

func test_picking_on_flat_ground() -> void:
	var g := terrain()
	flat(g, 3.0)
	await settle(g)
	t.check("from above", g.raycast(Vector3(5, 40, 7), Vector3.DOWN).distance_to(Vector3(5, 3, 7)) < 0.01)
	t.check("at a low angle", g.raycast(Vector3(-60, 13, 0), Vector3(1, -0.1, 0)).distance_to(Vector3(40, 3, 0)) < 0.05)
	t.check("beside it", not g.raycast(Vector3(90, 40, 0), Vector3.DOWN).is_finite())
	t.check("away from it", not g.raycast(Vector3(5, 40, 7), Vector3.UP).is_finite())
	t.check("from below", not g.raycast(Vector3(5, -40, 7), Vector3.UP).is_finite())

func test_the_size_can_change() -> void:
	var g := terrain(128)
	flat(g, 4.0)
	await settle(g)
	g.size = 320
	await settle(g)
	t.check("cells", g.cells() == 320 and g._stack.cells == 320)
	t.near("new corner", h(g, 159, 159), 4.0)
	g.cell_size = 0.5
	await settle(g)
	t.check("finer", g._stack.cells == 640)
	t.near("still there", h(g, -159, 159), 4.0)

func test_saving_and_starting_from_the_file() -> void:
	var g := terrain()
	effect(g, TerrainRoughen, {"amount": 9.0})
	effect(g, TerrainSurface, {"material": TerrainMaterial.new()})
	g.scene_file_path = "user://saved.tscn"
	await settle(g)
	var want := h(g, 11, 7)
	t.check("saved", g.save_data() == OK)
	t.check("next to the scene", g.data.resource_path == "user://saved.ground.res", g.data.resource_path)
	var packed := PackedScene.new()
	for child in g.get_children():
		child.owner = g
	packed.pack(g)
	ResourceSaver.save(packed, "user://saved.tscn")
	g.free()
	var loaded: Terrain = ResourceLoader.load("user://saved.tscn", "", ResourceLoader.CACHE_MODE_IGNORE_DEEP).instantiate()
	t.root.add_child(loaded)
	t.near("there at once", h(loaded, 11, 7), want, 0.0001)
	t.check("without computing", loaded._gpu == null)
	t.check("not busy", not loaded.is_busy())
	loaded.get_child(0).amount = 0.0
	await settle(loaded)
	t.near("and it still reacts", h(loaded, 11, 7), 0.0)
	loaded.free()
	DirAccess.remove_absolute("user://saved.tscn")
	DirAccess.remove_absolute("user://saved.ground.res")

func test_leaving_and_entering_the_tree() -> void:
	var g := terrain()
	var up := flat(g, 4.0)
	await settle(g)
	t.root.remove_child(g)
	await t.process_frame
	up.height = 6.0
	t.root.add_child(g)
	await settle(g)
	t.near("edited while out of the tree", h(g, 0, 0), 6.0)

func test_nothing_runs_while_nothing_changes() -> void:
	var g := terrain()
	flat(g, 4.0)
	await settle(g)
	await t.process_frame
	var run := g._run
	t.check("asleep", not g.is_processing())
	g.request_update()
	await settle(g)
	t.check("the same recipe is not computed twice", g._run == run)
