extends "res://addons/terrainy/tests/framework/test_case.gd"

## Build-pipeline regression sweep (area R10, `gen/build/*`).
##
## One case per *contract* of a stage - budget accounting, chunk hashing, LOD churn, streaming,
## seams, collision decimation, navigation tiles, the rebuild controller's teardown rules, the
## fail-closed compose paths and the diagnostics counters. Everything here is a white-box stage
## test: builders and controllers are instantiated directly, and a generator is only built when an
## end-to-end path (hash -> dirty -> dispatch -> commit) is the thing under test.
##
## What is deliberately NOT duplicated here (it already exists and is referenced in the report):
##   - `test_lod_streaming`   : hysteresis bands, travel widening, cooldown, move floor, priority
##                              order, the budget stopping a drain, view_distance release/re-entry.
##   - `test_freeze_guards`   : LOD switches not touching collision/nav (canaries), the nav cap,
##                              abandoned compose task.
##   - `test_navigation`      : one bake per tile, tile extents, hole punches the navmesh.
##   - `test_chunks_collision`: collision_range eager/lazy, predicted rects, per-chunk LOD mesh.
##   - `test_band_parallelism`: band split determinism, stitch_complete, inverted-mask bounds.
## The point of this file is the coverage those cases do *not* have: observable counters per
## stage, the fail-closed refusals, and the teardown/cancel rules that used to stick.

const ChunkApplier = preload("res://addons/terrainy/gen/build/chunk_applier.gd")
const ChunkJobs = preload("res://addons/terrainy/gen/build/chunk_jobs.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")
const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")
const Diagnostics = preload("res://addons/terrainy/gen/build/diagnostics.gd")
const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")
const SeamBuilder = preload("res://addons/terrainy/gen/build/seam_builder.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")
const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")

var _cameras: Array[Camera3D] = []
var _root_size_before: Vector2i = Vector2i.ZERO

func after_all() -> void:
	_free_cameras()
	if _root_size_before != Vector2i.ZERO:
		tree.root.size = _root_size_before
		_root_size_before = Vector2i.ZERO
	super.after_all()

## Free the previous camera before making a new one: the viewport keeps its `current` camera, so a
## leftover one from an earlier `test_*` would silently answer `find_camera()` for every later case.
func _free_cameras() -> void:
	for camera in _cameras:
		if is_instance_valid(camera):
			if camera.get_parent() != null:
				camera.get_parent().remove_child(camera)
			camera.free()
	_cameras.clear()

func _camera(position: Vector3, look_at_point: Vector3 = Vector3.ZERO) -> Camera3D:
	_free_cameras()
	if _root_size_before == Vector2i.ZERO:
		_root_size_before = tree.root.size
	tree.root.size = Vector2i(1280, 720)
	var camera := Camera3D.new()
	camera.fov = 70.0
	# Enter the tree first: `current = true` only reaches the viewport (which is what `find_camera()`
	# reads) once the camera is in the tree, so setting it before `add_child()` is silently lost.
	spawn(camera)
	_cameras.append(camera)
	camera.global_position = position
	if not position.is_equal_approx(look_at_point):
		camera.look_at(look_at_point)
	camera.current = true
	return camera

## Diagnostics of the generator's own instance: `record()`/`count()` are not exposed on the node.
func _diag(gen: TerrainGenerator):
	return diagnostics_of(gen)

# =============================================================================================
# 1. Scheduler / applier budgets
# =============================================================================================

## The queue is the thing a budgeted frame drains: it may only ever shrink while nothing new is
## queued, and it has to reach 0. A queue that grows instead of draining is the measured LOD-churn
## symptom (0 -> 185 with `rebuild_id` frozen at 1).
func test_the_chunk_queue_drains_monotonically_to_zero() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_apply_budget_ms = 0.05))
	var chunks = gen.get_chunk_manager()
	var scheduler = applier_of(gen).scheduler
	var applier = applier_of(gen)
	scheduler.clear()
	chunks.mark_all_dirty()
	applier.dispatch(chunks.chunks.values(), gen.get_rebuild_id())
	var start: int = scheduler.queued()
	t.check_eq(start, chunks.chunks.size(), "every chunk was queued (%d)" % start)
	var samples: Array[int] = []
	var frames := 0
	var deadline := Time.get_ticks_msec() + 30000
	while gen.is_rebuilding() and Time.get_ticks_msec() < deadline:
		step(gen)
		frames += 1
		samples.append(scheduler.queued())
		OS.delay_usec(200)
	t.check(not gen.is_rebuilding(), "the work finished inside the deadline")
	t.check(frames > 2, "a 0.05 ms budget spread it over several frames (%d)" % frames)
	var grew := 0
	var previous := start
	for queued in samples:
		if queued > previous:
			grew += 1
		previous = queued
	t.check_eq(grew, 0, "the queue never grew while nothing new was queued")
	t.check_eq(int(gen.get_diagnostics()["scheduler"]["queued"]), 0, "scheduler.stats()[\"queued\"] is back to 0")
	t.check_eq(chunks.dirty_chunks().size(), 0, "every chunk was applied")

## The accountant itself: `budget_ms <= 0` is the documented unbudgeted escape hatch, the spend is
## cumulative inside a frame and reset by `begin_frame`, and the health counters are cumulative
## across frames (a per-frame reset would hide a slow-unit regression).
func test_the_budget_accountant_bounds_and_counts_units() -> void:
	var s = ChunkScheduler.new()
	t.check_almost_eq(s.budget_ms, 8.0, "the default budget is 8 ms", 0.001)
	s.budget_ms = 8.0
	s.begin_frame(0)
	t.check(s.can_spend(), "a fresh frame may spend")
	s.spend(3.0)
	t.check_almost_eq(s.remaining_ms(), 5.0, "remaining is budget minus spend", 0.001)
	s.spend(100.0)
	t.check(not s.can_spend(), "an overspending unit closes the window")
	t.check_eq(s.spent_ms(), 103.0, "spend accumulates inside the frame")
	t.check_eq(int(s.stats()["slow_units"]), 1, "one unit over 2 x budget is counted as slow")
	s.note_overrun(true)
	s.note_overrun(false)
	t.check_eq(int(s.stats()["overruns"]), 1, "only the frame that overran is counted")
	s.begin_frame(1)
	t.check_eq(s.spent_ms(), 0.0, "a new frame resets the spend")
	t.check_eq(int(s.stats()["slow_units"]), 1, "slow units survive the frame boundary")
	s.budget_ms = 0.0
	t.check_eq(s.remaining_ms(), INF, "budget 0 means unbudgeted")
	t.check(s.can_spend(), "an unbudgeted frame always may spend")
	s.spend(5000.0)
	t.check(s.can_spend(), "even after a huge unit")
	t.check_eq(int(s.stats()["slow_units"]), 1, "an unbudgeted frame counts no slow unit")

# =============================================================================================
# 2. Chunk hashing
# =============================================================================================

## The claim: an unchanged rebuild composes nothing, dispatches 0 mesh jobs and 0 nav jobs, and
## leaves every chunk's mesh object alone. The counters are per rebuild (`begin_rebuild` clears
## them), so "0" here means "in this rebuild", not "since the scene loaded".
func test_an_unchanged_rebuild_produces_no_chunk_work() -> void:
	var f := make_field(8.0, Vector2(60, 60))
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0), [f])
	gen.bake_navigation(true)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var mesh_before: ArrayMesh = chunk.mesh_instance.mesh
	var hash_before: int = chunk.image_hash
	var revision_before: int = chunk.edit_revision
	var nav_meshes_before: int = gen.get_navigation_meshes().size()
	var rebuild_before: int = gen.get_rebuild_id()
	gen.rebuild_now()
	var counters: Dictionary = gen.get_diagnostics()["counters"]
	t.check_eq(gen.get_rebuild_id(), rebuild_before + 1, "the rebuild really ran (new id)")
	t.check_eq(int(counters.get("chunks_generated", 0)), 0, "0 mesh results built")
	t.check_eq(int(counters.get("chunks_applied", 0)), 0, "0 chunks committed")
	t.check_eq(int(counters.get("nav_jobs", 0)), 0, "0 navigation geometry jobs")
	t.check_eq(chunk.mesh_instance.mesh, mesh_before, "the mesh object was not replaced")
	t.check_eq(chunk.image_hash, hash_before, "the stored image hash did not move")
	t.check_eq(chunk.edit_revision, revision_before, "no revision bump, so no in-flight work was invalidated")
	t.check_eq(gen.get_navigation_meshes().size(), nav_meshes_before, "no region was re-baked")
	t.check_eq(int(gen.get_diagnostics()["scheduler"]["queued"]), 0, "nothing left queued")

## The other half: an edit re-meshes exactly the chunks whose composed region changed. The hash is
## taken over the chunk's sample rect, so a corner edit must not touch the far chunks.
func test_a_local_edit_re_meshes_only_the_chunks_whose_hash_moved() -> void:
	var big := make_field(4.0, Vector2(128, 128))
	big.domain_falloff = null
	var small := make_field(1.0, Vector2(8, 8), Vector3(-56, 0, -56))
	small.domain_falloff = null
	var gen := build(make_generator(128, 128.0), [big, small])
	var chunks = gen.get_chunk_manager().chunks
	var near = chunks[Vector2i(0, 0)]
	var far = chunks[Vector2i(3, 3)]
	var far_hash: int = far.image_hash
	var far_mesh: ArrayMesh = far.mesh_instance.mesh
	var near_hash: int = near.image_hash
	small.profile_height = 9.0
	gen.rebuild_now()
	var generated := int(gen.get_diagnostics()["counters"].get("chunks_generated", 0))
	t.check(generated >= 1, "the edited corner was re-meshed (%d of %d)" % [generated, chunks.size()])
	t.check(generated < chunks.size(), "the whole terrain was not re-meshed (%d of %d)" % [generated, chunks.size()])
	t.check_not_eq(near.image_hash, near_hash, "the edited chunk's hash moved")
	t.check_eq(far.image_hash, far_hash, "an untouched chunk kept its image hash")
	t.check_eq(far.mesh_instance.mesh, far_mesh, "and kept its mesh object")
	t.check_almost_eq(h_at(gen, -56, -56), 9.0, "the edit really reached the composed heights", 0.01)

# =============================================================================================
# 3. LOD churn
# =============================================================================================

## `mesh_results_dropped` / `mesh_results_streamed_out` are the churn-waste measure: the two ways a
## finished build result is thrown away at commit. Nothing asserted them before.
func test_discarded_build_results_are_counted() -> void:
	var gen := build(make_generator(128, 128.0), [make_field(10.0, Vector2(120, 120))])
	var applier = applier_of(gen)
	var chunks = gen.get_chunk_manager()
	var chunk = chunks.chunks[Vector2i(0, 0)]
	var diag = _diag(gen)
	var dropped_before: int = diag.counter("mesh_results_dropped")
	applier.apply_chunk_result({
		"key": chunk.key, "revision": chunk.edit_revision - 1, "arrays": [], "heightmap": null,
	})
	t.check_eq(diag.counter("mesh_results_dropped"), dropped_before + 1,
		"a result whose revision was superseded counts as dropped")
	t.check(diag.counter("mesh_results_streamed_out") == 0, "and not as streamed out")
	chunks.stream_out(chunk)
	var out_before: int = diag.counter("mesh_results_streamed_out")
	applier.apply_chunk_result({
		"key": chunk.key, "revision": chunk.edit_revision, "arrays": [], "heightmap": null,
	})
	t.check_eq(diag.counter("mesh_results_streamed_out"), out_before + 1,
		"a result for a chunk that streamed out meanwhile counts as streamed out")
	t.check_eq(diag.counter("mesh_results_dropped"), dropped_before + 1, "and not as dropped")
	t.check(chunk.mesh_instance.mesh == null, "the discarded result was not attached")
	chunks.stream_in(chunk)

## Extends the `test_freeze_guards` canary: there the level change happens but the re-mesh never
## runs, so "collision was not rebuilt" could also mean "nothing happened". Here the coarser mesh is
## asserted to exist, i.e. the switch really did rebuild the render geometry.
func test_a_lod_switch_re_meshes_but_leaves_collision_and_nav_alone() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])
		g.lod_cooldown_ms = 0
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0), [make_field(10.0, Vector2(128, 128))])
	gen.bake_navigation(true)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var fine_verts: int = (chunk.mesh_instance.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var collision_before: int = chunk.collision_revision
	var nav_hash_before: int = chunk.nav_source_hash
	t.check_eq(chunk.nav_source_valid, true, "the chunk already records its nav source")
	_camera(Vector3(0.0, 120.0, 600.0), Vector3.ZERO)
	applier_of(gen).update_lod(1000)
	t.check(chunk.lod_level > 0, "the far camera coarsened the chunk (level %d)" % chunk.lod_level)
	var coarse_verts: int = (chunk.mesh_instance.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	t.check(coarse_verts < fine_verts, "the render mesh really was rebuilt coarser (%d < %d)" % [coarse_verts, fine_verts])
	t.check_eq(chunk.collision_revision, collision_before, "collision was not re-uploaded for a LOD switch")
	t.check_eq(chunk.nav_source_hash, nav_hash_before, "the nav source hash did not move")
	t.check_eq(chunk.nav_dirty, false, "and navigation was not marked dirty")
	t.check_eq(_diag(gen).counter("mesh_results_dropped"), 0, "no build result was wasted on the switch")

# =============================================================================================
# 4. Streaming
# =============================================================================================

## A chunk that comes back from `view_distance` streaming has no shape and no mesh. The commit must
## notice that (`collider_source_valid` + a missing shape) and rebuild the collider even when the
## composed content is bit-identical - otherwise a re-entered chunk stays without physics forever.
func test_a_released_shape_forces_a_collision_rebuild_not_a_stale_no_op() -> void:
	var gen := build(make_generator(64, 64.0), [make_field(8.0, Vector2(60, 60))])
	var chunks = gen.get_chunk_manager()
	var chunk = chunks.chunks[Vector2i(0, 0)]
	var result := _chunk_result(gen, chunk)
	t.check_eq(int(result.get("revision", -1)), chunk.edit_revision, "the result matches the chunk's revision")
	t.check_eq(chunk.collider_source_valid, true, "the built chunk records what its collider was made from")
	var collision_before: int = chunk.collision_revision
	# Release it the way the view distance does, then bring it back: stream_in() restores residency
	# only, so the shape and the mesh are still gone.
	chunks.stream_out(chunk)
	chunks.stream_in(chunk)
	t.check(chunk.collision_shape.shape == null, "the shape is still released after re-entry")
	t.check(chunk.mesh_instance.mesh == null, "and so is the mesh")
	applier_of(gen).apply_chunk_result(result)
	t.check(chunk.collision_shape.shape != null, "the missing shape forced a collider rebuild")
	t.check_eq(chunk.collision_revision, collision_before + 1, "and bumped the collision revision")
	t.check(chunk.mesh_instance.mesh != null, "the mesh came back too")
	# The counterpart, so the assertion above is not "a commit always rebuilds collision": a
	# resident chunk with an unchanged region does not re-upload its collider.
	var resident = chunks.chunks[Vector2i(1, 1)]
	var resident_collision: int = resident.collision_revision
	applier_of(gen).apply_chunk_result(_chunk_result(gen, resident))
	t.check_eq(resident.collision_revision, resident_collision, "same content, resident chunk: no collision upload")

## One worker round trip for one chunk, exactly as the applier's dispatch would build it.
func _chunk_result(gen: TerrainGenerator, chunk) -> Dictionary:
	var grid = gen.get_grid()
	var snapshot := ChunkJobs.make_snapshot(gen.get_final_image(), gen.get_hole_map(),
		grid.full_rect(), gen.get_rebuild_id(), 0)
	return ChunkJobs.run(ChunkJobs.build(snapshot, chunk, 1, {}))

# =============================================================================================
# 5. Seams
# =============================================================================================

## The skirt wall hangs exactly `seam_skirt_depth` below the border samples it copies, and only on
## the edge whose neighbour samples at a different step. Asserted on vertex positions, not pixels.
func test_the_skirt_hangs_the_configured_depth_below_the_edge() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.seam_skirt_depth = 2.5), [make_field(10.0, Vector2(64, 64))])
	var chunks = gen.get_chunk_manager().chunks
	# One coarse chunk in the -Z corner: its +Z neighbour (0, 1) then has exactly ONE differing edge
	# (NORTH), so the wall it emits is a single ring and every vertex has to lie on that edge.
	var coarse = chunks[Vector2i(0, 0)]
	var fine = chunks[Vector2i(0, 1)]
	coarse.lod_level = 2
	gen.get_chunk_manager().mark_dirty(coarse)
	gen.get_chunk_manager().mark_dirty(fine)
	gen.rebuild_now()
	t.check_eq(applier_of(gen).lod.edges_for(fine.key, chunks), LodController.Edge.NORTH,
		"the fine chunk needs exactly one skirt, on its north edge")
	var mesh: ArrayMesh = fine.mesh_instance.mesh
	t.check_eq(mesh.get_surface_count(), 2, "surface 0 is the terrain, surface 1 the skirt")
	var base: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var skirt: PackedVector3Array = mesh.surface_get_arrays(1)[Mesh.ARRAY_VERTEX]
	var base_min_z := 1e20
	for v in base:
		base_min_z = minf(base_min_z, v.z)
	var edge_min_y := 1e20
	var edge_max_y := -1e20
	for v in base:
		if absf(v.z - base_min_z) < 0.0001:
			edge_min_y = minf(edge_min_y, v.y)
			edge_max_y = maxf(edge_max_y, v.y)
	var skirt_min_y := 1e20
	var skirt_max_y := -1e20
	var off_edge := 0
	for v in skirt:
		skirt_min_y = minf(skirt_min_y, v.y)
		skirt_max_y = maxf(skirt_max_y, v.y)
		if absf(v.z - base_min_z) > 0.0001:
			off_edge += 1
	t.check_eq(off_edge, 0, "every skirt vertex sits on the shared north edge")
	t.check_almost_eq(skirt_max_y, edge_max_y, "the wall starts at the surface", 0.0001)
	t.check_almost_eq(edge_min_y - skirt_min_y, 2.5,
		"and its bottom is exactly seam_skirt_depth (%.3f m) below the lowest border sample" % (edge_min_y - skirt_min_y), 0.0001)

## `seam_skirts = false` must emit no skirt at all - even where the mask says an edge needs one.
func test_seam_skirts_off_leaves_no_skirt_surface() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.seam_skirts = false), [make_field(10.0, Vector2(64, 64))])
	var chunks = gen.get_chunk_manager()
	var coarse = chunks.chunks[Vector2i(1, 0)]
	coarse.lod_level = 2
	chunks.mark_dirty(coarse)
	gen.rebuild_now()
	t.check(chunks.chunks[Vector2i(0, 0)].lod_level == 0, "the neighbour stays fine")
	t.check_not_eq(applier_of(gen).lod.edges_for(coarse.key, chunks.chunks), 0, "the shared edge does want a skirt")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 1, "seam_skirts = false emits none")
	t.check_eq(SeamBuilder.has_skirt(coarse.mesh_instance.mesh), false, "has_skirt() agrees")

## A crack belongs to the *edge*: when a neighbour drops a level, the finer chunk's skirt mask moves
## even though its own level did not, so it has to be re-meshed as well (LodController pass 2).
## The level change here comes from the distance policy itself - a hand-set `lod_level` would be
## normalised straight back by pass 1, which is exactly what the controller is supposed to do.
func test_a_neighbour_level_change_re_meshes_the_finer_chunk() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([10.0, 20.0, 30.0])
		g.lod_hysteresis = 0.1
		g.lod_cooldown_ms = 0), [make_field(10.0, Vector2(64, 64))])
	var chunks = gen.get_chunk_manager().chunks
	var fine = chunks[Vector2i(0, 0)]
	var neighbour = chunks[Vector2i(1, 0)]
	t.check_eq(fine.skirt_edges, 0, "uniform terrain: no edge needs a skirt yet")
	# Just west of the x = 0 boundary: (0, 0) stays at level 0, (1, 0) is 31 m away and coarsens.
	_camera(Vector3(-31.0, 60.0, -16.0), Vector3(-31.0, 0.0, -16.0))
	var revision_before: int = fine.edit_revision
	applier_of(gen).lod_step(1000)
	t.check_eq(fine.lod_level, 0, "the fine chunk kept its own level")
	t.check(neighbour.lod_level > 0, "the neighbour coarsened (level %d)" % neighbour.lod_level)
	t.check_eq(fine.skirt_edges, applier_of(gen).lod.edges_for(fine.key, chunks),
		"the fine chunk's mask was refreshed")
	t.check_not_eq(fine.skirt_edges & LodController.Edge.EAST, 0, "its east edge - the shared one - now needs a skirt")
	t.check(fine.edit_revision > revision_before, "its revision moved, so a build for the old mask is dropped")
	t.check(applier_of(gen).scheduler.queued() > 0, "and it was queued for a re-mesh")
	applier_of(gen).drain()
	t.check_eq(fine.mesh_instance.mesh.get_surface_count(), 2, "the fine chunk now carries the skirt")

# =============================================================================================
# 6. Collision
# =============================================================================================

## The collision/nav source is sampled at the collision cell size, not at the terrain cell size: a
## budget turns into a stride, `downsample_exact` takes every stride-th sample (never an average,
## never a nearest-neighbour guess), and the face soup stays inside the budget.
func test_collision_decimation_samples_at_the_collision_cell_size() -> void:
	# 32 x 32 cells = 2048 triangles exactly.
	t.check_eq(CollisionBuilder.stride_for_budget(33, 33, 0), 1, "budget 0 keeps every triangle")
	t.check_eq(CollisionBuilder.stride_for_budget(33, 33, 4096), 1, "a budget above the exact count keeps step 1")
	t.check_eq(CollisionBuilder.stride_for_budget(33, 33, 1000), 2, "2048 triangles over a 1000 budget needs step 2")
	t.check_eq(CollisionBuilder.stride_for_budget(33, 33, 10), CollisionBuilder.MAX_STRIDE, "an impossible budget clamps at MAX_STRIDE")
	var src := make_ramp_image(Vector2i(33, 33), 64.0)
	var small := CollisionBuilder.downsample_exact(src, 2)
	t.check_eq(small.get_size(), Vector2i(17, 17), "33 samples at step 2 give 17")
	var source_data := src.get_data().to_float32_array()
	var small_data := small.get_data().to_float32_array()
	var off_grid := 0
	for y in 17:
		for x in 17:
			if not is_equal_approx(small_data[y * 17 + x], source_data[(y * 2) * 33 + x * 2]):
				off_grid += 1
	t.check_eq(off_grid, 0, "every output sample is the source sample at (x * stride, y * stride)")
	t.check_eq(CollisionBuilder.downsample_exact(src, 3).get_size(), Vector2i(33, 33),
		"a stride that does not divide the resolution is refused (source returned unchanged)")
	var faces := CollisionBuilder.build_faces(src, Vector2(32, 32), null, 1000, 0)
	t.check(faces.size() > 0, "the decimated soup is not empty")
	t.check(faces.size() / 3 <= 1000, "the triangle budget is respected (%d triangles)" % (faces.size() / 3))
	t.check_eq(faces.size() / 3, 512, "17 x 17 samples give 2 x 16 x 16 triangles")

## A holed chunk needs a trimesh (a HeightMapShape3D cannot express a hole), and that trimesh must
## not pave over the hole - otherwise the visual hole is walkable/standable.
func test_the_trimesh_collider_follows_a_hole() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(10, 50, 10)
	hole.position = Vector3(-16, 0, -16)
	var f := make_field(8.0, Vector2(60, 60))
	var gen := build(make_generator(64, 64.0), [f, hole])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check_eq(chunk.has_holes, true, "the chunk knows it is holed")
	t.check(chunk.collision_shape.shape is ConcavePolygonShape3D, "a holed chunk uses a trimesh")
	if not (chunk.collision_shape.shape is ConcavePolygonShape3D):
		return
	var faces: PackedVector3Array = (chunk.collision_shape.shape as ConcavePolygonShape3D).get_faces()
	t.check(faces.size() > 0, "the rest of the chunk is still collidable")
	var paved := 0
	for i in range(0, faces.size(), 3):
		var centroid: Vector3 = (faces[i] + faces[i + 1] + faces[i + 2]) / 3.0
		# Chunk-local: the chunk root is centred on the chunk, and the 10 x 10 m hole sits on the
		# chunk centre, so its inner 4 x 4 m (a full cell inside the marching-squares boundary) is
		# local (-2, -2)..(2, 2).
		if absf(centroid.x) < 2.0 and absf(centroid.z) < 2.0:
			paved += 1
	t.check_eq(paved, 0, "no collision triangle lies inside the hole")

# =============================================================================================
# 7. Navigation
# =============================================================================================

## `navigation_range` gates the bake queue exactly like `collision_range` gates collision data. The
## chunks keep their dirty flag, so widening the range (or walking into it) bakes them later.
func test_navigation_range_gates_the_bake_queue() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.navigation_range = 0.001
		g.position = Vector3(10000.0, 0.0, 10000.0)))
	var chunks = gen.get_chunk_manager().chunks
	for chunk in chunks.values():
		chunk.nav_dirty = true
	applier_of(gen).bake_navigation_step(false)
	t.check_eq(applier_of(gen).nav_in_flight, 0, "nothing is dispatched outside the range")
	t.check_eq(gen.get_navigation_meshes().size(), 0, "no region was baked")
	var still_dirty := 0
	for chunk in chunks.values():
		if chunk.nav_dirty:
			still_dirty += 1
	t.check_eq(still_dirty, chunks.size(), "the out-of-range chunks keep their dirty flag")
	gen.navigation_range = 1.0e6
	applier_of(gen).bake_navigation_step(true)
	t.check(gen.get_navigation_meshes().size() > 0,
		"inside the range the same queue bakes (%d regions)" % gen.get_navigation_meshes().size())

## Cancelling a *really dispatched* navigation group must release the tiles and chunks it claimed.
## `nav_baking`/`nav_in_flight` used to stick, which silently disabled navigation for the session.
func test_cancelling_a_dispatched_nav_group_releases_its_claims() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 2), [make_field(8.0, Vector2(120, 120))])
	var chunks = gen.get_chunk_manager()
	for chunk in chunks.chunks.values():
		chunk.nav_dirty = true
		var _unused = chunk
	applier_of(gen).bake_navigation_step(false)
	var claimed: int = applier_of(gen).nav_in_flight
	t.check(claimed > 0, "the bake claimed tiles (%d in flight)" % claimed)
	t.check(claimed <= ChunkApplier.MAX_NAV_IN_FLIGHT, "and stayed inside MAX_NAV_IN_FLIGHT")
	t.check(applier_of(gen).pipeline.live_group_ids()["nav"] >= 0, "the geometry group was dispatched to the pool")
	applier_of(gen).cancel_navigation_work()
	t.check_eq(applier_of(gen).nav_in_flight, 0, "in-flight count released")
	var baking := 0
	for chunk in chunks.chunks.values():
		if chunk.nav_baking:
			baking += 1
	t.check_eq(baking, 0, "no chunk is left claimed by the cancelled batch")
	var tiles_baking := 0
	for tile in chunks.nav_tiles.values():
		if tile.baking:
			tiles_baking += 1
	t.check_eq(tiles_baking, 0, "no tile is left baking")
	t.check_eq(applier_of(gen).is_baking_navigation(), true, "a re-bake of the released chunks is armed")
	# Idempotence: the teardown path cancels twice (cancel_all_work, then shutdown).
	applier_of(gen).cancel_navigation_work()
	applier_of(gen).cancel_all_work()
	t.check_eq(applier_of(gen).nav_in_flight, 0, "a second cancel changes nothing")
	t.check_eq(applier_of(gen).pipeline.wait_for_pending(2000), true, "no worker group outlives the cancel")

# =============================================================================================
# 8. Rebuild controller
# =============================================================================================

## `abandon_task()` drops the id and the job without touching the host: the abandoned compose can
## never be published, so the previous composition, its cache and its meshes stay exactly as they
## were. That is what makes the teardown wait short (no 11-12 s compose to sit through).
func test_an_abandoned_compose_never_reaches_the_host() -> void:
	var gen := make_generator(256, 256.0)
	spawn(gen)
	rebuild_of(gen).request(true)
	step(gen)
	t.check(rebuild_of(gen).task_id >= 0, "the compose task is running")
	var running: int = rebuild_of(gen).task_id
	var final_before = gen.get_final_map()
	var rebuild_before: int = gen.get_rebuild_id()
	rebuild_of(gen).abandon_task()
	t.check_eq(rebuild_of(gen).job.is_empty(), true, "the job is dropped")
	t.check_eq(rebuild_of(gen).requested, false, "the queued request is cleared")
	t.check_eq(rebuild_of(gen).is_rebuilding(), false, "the controller reports no rebuild")
	for i in 4:
		step(gen)
	t.check(gen.get_final_map() == final_before, "the host composition was never replaced")
	t.check_eq(gen.get_rebuild_id(), rebuild_before, "and the rebuild id did not move")
	# The pool cannot cancel a task; let it finish so the next case does not race it.
	WorkerThreadPool.wait_for_task_completion(running)

## Teardown contract: cancel **before** waiting, keep the wait short, and make both entry points
## idempotent (the teardown path calls `cancel_all_work()` and then `shutdown()`, which cancels
## again). The failure this pins is the "reload the editor and it freezes" report.
func test_teardown_cancels_before_waiting_and_cancels_idempotently() -> void:
	t.check_eq(TerrainGenerator.TEARDOWN_WAIT_MS, 1500, "the teardown wait budget is 1500 ms")
	var controller = RebuildController.new(null)
	controller.task_id = 424242
	controller.job = {"rebuild_id": 1}
	controller.requested = true
	controller.abandon_task()
	t.check_eq(controller.task_id, -1, "the abandoned id is forgotten")
	controller.abandon_task()
	t.check_eq(controller.task_id, -1, "abandon_task is idempotent")
	# A job that carries no result must publish nothing and report the failure instead of
	# committing a half-composed map (the `Composer.failed` fail-closed path ends here).
	var failed: Array = []
	controller.build_failed.connect(func(message: String) -> void: failed.append(message))
	controller.job = {"rebuild_id": 7}
	controller.poll_task()
	t.check_eq(failed.size(), 1, "a result-less job reports terrain_build_failed")
	t.check(failed[0].contains("#7"), "the message names the rebuild (%s)" % failed[0])
	t.check_eq(controller.job.is_empty(), true, "and the job is consumed, so it cannot be published later")
	# The real teardown: removing the node runs `_exit_tree`, which cancels first and then waits.
	var gen := make_generator(256, 256.0)
	spawn(gen)
	rebuild_of(gen).request(true)
	step(gen)
	var running: int = rebuild_of(gen).task_id
	t.check(running >= 0, "a compose is in flight when the node is removed")
	var started := Time.get_ticks_usec()
	tree.root.remove_child(gen)
	var teardown_ms := float(Time.get_ticks_usec() - started) / 1000.0
	t.check(teardown_ms < float(TerrainGenerator.TEARDOWN_WAIT_MS),
		"_exit_tree returned inside the wait budget (%.1f ms)" % teardown_ms)
	t.check_eq(applier_of(gen).is_detached(), true, "the applier is detached, so no callback touches the host")
	t.check_eq(applier_of(gen).pipeline.has_worker_work(), false, "no worker group outlives the node")
	t.check_eq(rebuild_of(gen).task_id, -1, "the compose task was abandoned, not awaited")
	gen.free()
	WorkerThreadPool.wait_for_task_completion(running)

# =============================================================================================
# 9. Fail-closed paths
# =============================================================================================

## A band whose body was abandoned leaves its completion slot unset; `BandTask.run` reports that as
## false and no caller may publish the buffer. The predicate is what `run()` returns, so it is
## pinned directly - injecting a real script error would make the harness count it as a failure.
func test_band_completion_is_reported_per_element() -> void:
	var complete: Array = [true, true, true]
	t.check(BandTask._all_done(complete), "every slot set reports success")
	t.check(not BandTask._all_done([true, null, true]), "one abandoned element reports failure")
	t.check(not BandTask._all_done([true, false, true]), "an element that did not run reports failure")
	t.check(BandTask._all_done([]), "an empty pass is trivially complete")
	var seen: Array = []
	var mutex := Mutex.new()
	var ok: bool = BandTask.run_rows(4, 64, 0, func(y0: int, y1: int) -> void:
		mutex.lock()
		seen.append(Vector2i(y0, y1))
		mutex.unlock(), 8)
	t.check(ok, "run_rows reports success for a complete pass")
	t.check_eq(seen.size(), 4, "and really ran every band")

## A mask pass that does not deliver one weight per sample must not be applied: the modifier refuses
## it and the destination map stays exactly as it was (a half-applied modifier is worse than none).
func test_modifier_refuses_a_mask_pass_that_is_short() -> void:
	var grid := TerrainGrid.new(16, 16.0)
	var dest := HMap.new(grid.full_rect(), 5.0)
	var snap := ModifierSnapshot.new()
	snap.op = ModifierSnapshot.Op.CLAMP
	snap.use_min = false
	snap.use_max = true
	snap.clamp_max = 1.0
	snap.has_bounds = false
	snap.mask = ShortMask.new()
	var before := dest.data.duplicate()
	var ok: bool = snap.apply(dest, grid, 0.0, 1.0, 4)
	t.check_eq(ok, false, "apply refuses a short mask pass")
	t.check(dest.data == before, "and leaves the map untouched")
	# The same modifier with a mask that does deliver applies, so the refusal above is the mask's.
	snap.mask = FullMask.new()
	t.check(snap.apply(dest, grid, 0.0, 1.0, 4), "a complete mask pass applies")
	t.check_almost_eq(dest.get_at(0, 0), 1.0, "and clamped the sample", 0.001)

## A mask/blur pass that could not be finished returns EMPTY, not a zero-filled buffer: zeros are a
## legal mask value (and an inverted mask turns them into full strength).
func test_a_pass_that_cannot_run_returns_empty_not_zero_filled() -> void:
	var grid := TerrainGrid.new(16, 16.0)
	var dest := HMap.new(grid.full_rect(), 5.0)
	var mask := MaskSnapshot.new()
	mask.kind = MaskSnapshot.Kind.REGION
	mask.half = Vector2(4, 4)
	t.check_eq(mask.weights(grid, Rect2i(0, 0, 4, 4), dest, 4).size(), 16, "a covered rect gives one weight per sample")
	t.check_eq(mask.weights(grid, Rect2i(0, 0, 4, 0), dest, 4).size(), 0, "a rect with no rows gives empty")
	var map := HMap.new(grid.full_rect(), 2.0)
	t.check_eq(map.blurred(Rect2i(100, 100, 4, 4), 1.0, 1.0, 1, 4).size(), 0,
		"a region the map does not cover gives empty, not a buffer of zeros")
	t.check_eq(map.blurred(Rect2i(2, 2, 4, 4), 1.0, 1.0, 1, 4).size(), 16,
		"a covered region gives exactly its samples")

## A mask pass that delivers every sample, for contrast with `ShortMask`.
class FullMask:
	extends RefCounted
	var invert: bool = false
	var bounds: Rect2 = Rect2()

	func weights(_grid, rect: Rect2i, _dest, _threads: int = 1) -> PackedFloat32Array:
		var out := PackedFloat32Array()
		out.resize(rect.size.x * rect.size.y)
		out.fill(1.0)
		return out

## One weight short of the sample count - exactly what an abandoned mask band leaves behind.
class ShortMask:
	extends RefCounted
	var invert: bool = false
	var bounds: Rect2 = Rect2()

	func weights(_grid, rect: Rect2i, _dest, _threads: int = 1) -> PackedFloat32Array:
		var out := PackedFloat32Array()
		out.resize(maxi(rect.size.x * rect.size.y - 1, 0))
		out.fill(1.0)
		return out

# =============================================================================================
# 10. Diagnostics
# =============================================================================================

## `record()` **adds** to a phase total and `count()` increments a counter; there is no
## "last value" channel. Ten phases that each ran once per chunk have to read as one total.
func test_record_adds_to_a_phase_total_and_count_increments() -> void:
	var diag = Diagnostics.new()
	diag.begin_rebuild(3)
	diag.record("chunk_apply", 4)
	diag.record("chunk_apply", 6)
	t.check_eq(diag.phase_ms("chunk_apply"), 10, "record() accumulates the phase")
	diag.count("chunks_applied")
	diag.count("chunks_applied", 2)
	t.check_eq(diag.counter("chunks_applied"), 3, "count() increments the counter")
	t.check_eq(diag.phase_ms("never_recorded"), 0, "an unknown phase reads 0, not null")
	t.check_eq(diag.counter("never_counted"), 0, "an unknown counter reads 0")
	var text: String = diag.end_rebuild()
	t.check(text.begins_with("Rebuild #3 in "), "the report is the readable one-liner (%s)" % text)
	t.check(text.contains("chunk_apply 10 ms"), "and carries the accumulated phase")
	t.check(text.contains("chunks_applied=3"), "and the counter")
	diag.begin_rebuild(4)
	t.check_eq(diag.phase_ms("chunk_apply"), 0, "a new rebuild starts from zero")

## `get_diagnostics()["last_report"]` is the report of the rebuild that just finished - the only
## readable summary a game or a tool can consume without enabling prints.
func test_last_report_is_the_finished_rebuilds_report() -> void:
	var gen := build(make_generator(64, 64.0), [make_field(6.0, Vector2(40, 40))])
	var report := String(gen.get_diagnostics()["last_report"])
	t.check(report.begins_with("Rebuild #%d in " % gen.get_rebuild_id()),
		"last_report names the last rebuild (%s)" % report)
	t.check(report.contains("compose"), "it carries the compose phase")
	t.check(report.contains("chunk_apply") or report.contains("chunk_workers"), "and a stage-7 phase")

## The one place the build pipeline still mislabels an additive phase: `on_nav_baked` records a
## per-bake duration under `nav_bake_last`, but `record()` accumulates, so the key reports the SUM
## of every bake (identical to `nav_bake_sum`). A tool reading "last bake took N ms" gets a total.
##
## Driven through the recording path directly, with two different bake durations: an async bake can
## never *complete* inside a test method (the navigation server flushes between frames, and the whole
## suite runs in one), so waiting for a real one would only time out.
func test_nav_bake_timers_distinguish_last_from_sum() -> void:
	var gen := build(make_generator(32, 32.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0), [make_field(8.0, Vector2(30, 30))])
	var diag = _diag(gen)
	var applier = applier_of(gen)
	# A tile key that does not exist: `on_nav_baked` records the timing first and then returns, which
	# is exactly the half of the function under test.
	var key := Vector2i(999, 999)
	applier._nav_bake_start[key] = Time.get_ticks_usec() - 4000
	applier.on_nav_baked(key, 0, NavigationMesh.new(), true)
	var first: int = diag.phase_ms("nav_bake_last")
	# Pretend the second bake started 8 ms ago.
	applier._nav_bake_start[key] = Time.get_ticks_usec() - 8000
	applier.on_nav_baked(key, 0, NavigationMesh.new(), true)
	var last: int = diag.phase_ms("nav_bake_last")
	t.check_eq(diag.counter("nav_bakes"), 2, "both bakes were counted")
	t.check(first >= 4, "the 4 ms bake was timed (measured %d)" % first)
	t.check(last >= 8, "the 8 ms bake was timed (measured %d)" % last)
	t.check_eq(last, diag.phase_ms("nav_bake_last"), "nav_bake_last is the last bake, not a sum")
	t.check_eq(diag.phase_ms("nav_bake_sum"), first + last, "nav_bake_sum is the total of both")
	t.check(diag.phase_ms("nav_bake_last") < diag.phase_ms("nav_bake_sum"),
		"the two keys differ once more than one bake ran")
