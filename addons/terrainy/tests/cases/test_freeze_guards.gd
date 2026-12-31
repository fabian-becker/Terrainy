extends "res://addons/terrainy/tests/framework/test_case.gd"

## Regression guards for the freeze chain found in the 2026-10 audit:
##
##  - a LOD switch re-meshes the render geometry, so it must NOT re-upload the physics heightmap or
##    re-bake a voxel tile (both are built from the full-resolution map);
##  - navigation bakes are capped and a cancelled batch releases the chunks it claimed;
##  - teardown abandons the compose task instead of blocking the main thread for the rest of it.

const ChunkApplier = preload("res://addons/terrainy/gen/build/chunk_applier.gd")

func _camera_at(position: Vector3) -> Camera3D:
	tree.root.size = Vector2i(1280, 720)
	var camera := Camera3D.new()
	camera.fov = 70.0
	spawn(camera)
	camera.global_position = position
	camera.look_at(Vector3.ZERO)
	camera.current = true
	return camera

## The measured waste: 667-751 LOD switches in a 20 s orbit, each re-uploading collision and
## re-baking navigation for a chunk whose heights had not moved.
func test_lod_switch_does_not_touch_collision_or_navigation() -> void:
	var gen := make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])
		g.lod_cooldown_ms = 0
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.use_multithreading = false)
	build(gen, [make_field(10.0, Vector2(128, 128))])
	gen.bake_navigation(true)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var collision_before: int = chunk.collision_revision
	t.check_eq(chunk.nav_source_valid, true, "the baked chunk remembers what its navmesh was built from")
	# Far away in +Z: the chunk has to coarsen, i.e. it is re-meshed.
	var center: Vector2 = chunk.world_bounds.get_center()
	_camera_at(Vector3(center.x, 300.0, center.y + 600.0))
	applier_of(gen).update_lod()
	t.check(chunk.lod_level > 0, "the chunk coarsened for the re-mesh (level %d)" % chunk.lod_level)
	t.check_eq(chunk.collision_revision, collision_before, "collision was not rebuilt for a LOD switch")
	t.check_eq(chunk.nav_dirty, false, "navigation was not marked dirty for a LOD switch")
	t.check_eq(chunk.nav_source_valid, true, "the nav source is still valid")

## 1024 bakes in one frame is what starved the renderer; the cap must hold and must re-arm itself.
func test_navigation_bakes_are_capped() -> void:
	# One region per chunk, so there are more bakes to queue than the cap allows.
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1))
	var chunks = gen.get_chunk_manager().chunks
	for chunk in chunks.values():
		chunk.nav_dirty = true
		chunk.nav_baking = false
	applier_of(gen).bake_navigation_step(false)
	t.check(chunks.size() > ChunkApplier.MAX_NAV_IN_FLIGHT,
		"the fixture has more chunks than the cap (%d)" % chunks.size())
	t.check(applier_of(gen).nav_in_flight <= ChunkApplier.MAX_NAV_IN_FLIGHT,
		"bakes capped at %d (started %d)" % [ChunkApplier.MAX_NAV_IN_FLIGHT, applier_of(gen).nav_in_flight])
	t.check(applier_of(gen).nav_due_msec > 0, "the truncated queue re-arms itself")
	applier_of(gen).cancel_all_work()

## Cancelling used to leave every claimed chunk with `nav_baking = true` forever, and
## `nav_in_flight` above zero, so navigation silently stopped for the rest of the session.
func test_cancelled_navigation_releases_its_chunks() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0))
	var chunks = gen.get_chunk_manager().chunks
	for chunk in chunks.values():
		chunk.nav_baking = true
		chunk.nav_dirty = false
	applier_of(gen).nav_in_flight = 4
	applier_of(gen).cancel_navigation_work()
	t.check_eq(applier_of(gen).nav_in_flight, 0, "in-flight count reset")
	t.check_eq(gen.is_baking_navigation(), true,
		"a re-bake of the released chunks is armed again (nav_due_msec)")
	t.check_eq(applier_of(gen).nav_due_msec > 0, true, "the debounce is armed")
	var still_claimed := 0
	for chunk in chunks.values():
		if chunk.nav_baking:
			still_claimed += 1
	t.check_eq(still_claimed, 0, "no chunk is left claimed by an abandoned bake")
	var dirty := 0
	for chunk in chunks.values():
		if chunk.nav_dirty:
			dirty += 1
	t.check_eq(dirty, chunks.size(), "every released chunk is dirty again so it can be re-baked")

## Reloading a scene with a compose in flight used to block the main thread for the rest of it.
func test_teardown_abandons_the_compose_task_without_waiting() -> void:
	var gen := make_generator(256, 256.0)
	spawn(gen)
	rebuild_of(gen).request(true)
	step(gen)
	t.check(rebuild_of(gen).task_id >= 0, "the compose task is running")
	var running_id: int = rebuild_of(gen).task_id
	var t0 := Time.get_ticks_usec()
	rebuild_of(gen).abandon_task()
	var elapsed_ms := float(Time.get_ticks_usec() - t0) / 1000.0
	t.check(elapsed_ms < 20.0, "abandoning returns immediately (%.2f ms)" % elapsed_ms)
	t.check_eq(rebuild_of(gen).task_id, -1, "the task is forgotten")
	t.check_eq(rebuild_of(gen).is_rebuilding(), false, "the generator no longer reports a rebuild")
	# Let the abandoned task finish so the test teardown does not race it (the engine cannot cancel).
	WorkerThreadPool.wait_for_task_completion(running_id)
