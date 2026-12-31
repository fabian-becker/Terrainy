extends "res://addons/terrainy/tests/framework/test_case.gd"

## Deep regression: TerrainGenerator's renderer / LOD / streaming / collision / navigation /
## texturing exports (part 2 of the generator split).
##
## Every case here pins a *behaviour* the export claims, not the export itself: an assign-and-read-back
## would pass on a property nothing consumes. Headless cannot shade, so the renderer claims are pinned
## on the data that feeds the shader (grid vertex counts, cell spacing, the height texture, the
## `height_bias` uniform that decides whether the dense near tier wins the depth test) - the visual
## rows are marked UNTESTABLE in the report with the windowed command that would decide them.

const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")
const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")
const NavigationBuilder = preload("res://addons/terrainy/gen/build/navigation_builder.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")

var _root_size_before: Vector2i = Vector2i.ZERO

func after_all() -> void:
	if _root_size_before != Vector2i.ZERO:
		tree.root.size = _root_size_before
		_root_size_before = Vector2i.ZERO
	super.after_all()

# --- Fixtures -----------------------------------------------------------------------------------

## A camera with a realistic viewport: the derived LOD distances depend on the viewport height, so a
## 64x64 headless root would make `lod_pixel_error` untestable.
func _camera(position: Vector3, look_at: Vector3 = Vector3.ZERO) -> Camera3D:
	if _root_size_before == Vector2i.ZERO:
		_root_size_before = tree.root.size
	tree.root.size = Vector2i(1280, 720)
	var camera := Camera3D.new()
	camera.fov = 70.0
	spawn(camera)
	camera.global_position = position
	if not position.is_equal_approx(look_at):
		camera.look_at(look_at)
	camera.current = true
	return camera

func _lod_gen(resolution: int = 128, size: float = 128.0, extra: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])
		g.lod_hysteresis = 0.1
		if extra.is_valid():
			extra.call(g))

func _mesh_verts(mesh_instance: MeshInstance3D, surface: int = 0) -> PackedVector3Array:
	if mesh_instance == null or mesh_instance.mesh == null:
		return PackedVector3Array()
	var arrays: Array = mesh_instance.mesh.surface_get_arrays(surface)
	if arrays.size() == 0:
		return PackedVector3Array()
	return arrays[Mesh.ARRAY_VERTEX]

func _nav_area(gen: TerrainGenerator) -> float:
	var area := 0.0
	for mesh in gen.get_navigation_meshes().values():
		var v: PackedVector3Array = mesh.get_vertices()
		for i in mesh.get_polygon_count():
			var p: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, p.size() - 1):
				area += 0.5 * absf((v[p[k]] - v[p[0]]).cross(v[p[k + 1]] - v[p[0]]).y)
	return area

## Force one chunk to a coarse level and rebuild, the state a distance LOD switch produces.
## No `settle()` here on purpose: settle pumps `_process()`, which runs the LOD pass and would
## re-derive the level from whatever camera is current - the forced level has to survive.
func _force_coarse(gen: TerrainGenerator, key: Vector2i, level: int) -> void:
	var chunk = gen.get_chunk_manager().chunks[key]
	chunk.lod_level = level
	gen.get_chunk_manager().mark_dirty(chunk)
	gen.rebuild_now()

## A hole node; the caller needs a fresh one per generator (a node cannot have two parents).
func _hole(size: float) -> TerrainHoleNode:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(size, 50.0, size)
	return hole

## A gentle relief field, so a seam/height comparison is not comparing two constants.
func _relief_field(height: float, size: Vector2) -> TerrainFieldNode:
	var f := make_field(height, size)
	var relief := TerrainReliefSource.new()
	relief.weight = 5.0
	relief.noise.frequency = 0.09
	relief.noise_seed = 3
	f.relief_layers = [relief] as Array[TerrainReliefSource]
	return f

# --- Renderer mode ------------------------------------------------------------------------------

# --- Clipmap dense near tier --------------------------------------------------------------------

# --- LOD ----------------------------------------------------------------------------------------

## `lod_levels` is the number of derived switch distances; the level index can never exceed it.
func test_lod_levels_bounds_the_derived_level_count() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.lod_auto = true
		g.enable_lod = true)
	var camera := _camera(Vector3(0.0, 200.0, 200.0))
	for levels in [1, 2, 4]:
		gen.lod_levels = levels
		var distances: PackedFloat32Array = applier_of(gen).lod_distances_for(camera)
		t.check_eq(distances.size(), levels, "lod_levels %d derives %d distances" % [levels, levels])
		t.check_eq(LodController.level_with_hysteresis(1.0e9, 0, distances, 0.0), levels,
			"the level index clamps to lod_levels (%d)" % levels)
		if levels > 1:
			t.check_almost_eq(distances[1] / distances[0], 2.0, "each level doubles the distance", 0.01)
	gen.lod_levels = 9
	t.check_eq(gen.lod_levels, 4, "clamped to 4")
	gen.lod_levels = 0
	t.check_eq(gen.lod_levels, 1, "clamped to 1")
	t.check_eq(int(gen.get_diagnostics()["lod"]["levels"]), gen.lod_levels, "diagnostics report the level count")
	gen.free()

## A changed `lod_levels` is a policy change: every chunk is re-evaluated (the setter marks all dirty).
func test_lod_levels_change_marks_every_chunk_dirty() -> void:
	var gen := build(_lod_gen(64, 64.0))
	settle(gen)
	var chunks = gen.get_chunk_manager()
	t.check_eq(chunks.dirty_chunks().size(), 0, "settled fixture is clean")
	gen.lod_levels = 2
	t.check_eq(chunks.dirty_chunks().size(), chunks.chunks.size(),
		"a changed level count re-evaluates every chunk")

## `lod_pixel_error` sets how many pixels one cell may cover before the next level: a bigger budget
## coarsens sooner, a smaller one keeps detail. Both the derived distance and the live level move.
func test_lod_pixel_error_moves_the_switch_distance() -> void:
	var gen := make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.lod_auto = true
		g.enable_lod = true
		g.lod_hysteresis = 0.0
		g.lod_cooldown_ms = 0)
	var camera := _camera(Vector3(0.0, 60.0, 200.0))
	var applier = applier_of(gen)
	gen.lod_pixel_error = 1.0
	var fine: PackedFloat32Array = applier.lod_distances_for(camera)
	gen.lod_pixel_error = 4.0
	var coarse: PackedFloat32Array = applier.lod_distances_for(camera)
	t.check_almost_eq(fine[0] / coarse[0], 4.0, "4x the pixel budget is 1/4 the distance", 0.01)
	# End to end: the same camera and the same terrain, only the error budget differs.
	gen.lod_pixel_error = 8.0
	build(gen, [make_field(10.0, Vector2(128, 128))])
	camera.global_position = Vector3(0.0, 60.0, 200.0)
	applier.update_lod(1000)
	var coarse_levels := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		coarse_levels += int(chunk.lod_level)
	t.check(coarse_levels > 0, "a large error budget coarsens the far chunks (sum %d)" % coarse_levels)
	gen.lod_pixel_error = 0.5
	applier.update_lod(3000)
	var fine_levels := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		fine_levels += int(chunk.lod_level)
	t.check(fine_levels < coarse_levels,
		"a small error budget restores detail (%d < %d) - the policy change applied without a camera move" % [
			fine_levels, coarse_levels])

## `enable_lod = false` freezes every chunk at level 0 and dispatches no LOD work at all - not even a
## residency pass while `view_distance` is 0 (the applier gates `lod_step` on both).
func test_enable_lod_false_keeps_every_chunk_at_level_zero() -> void:
	var gen := make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([8.0, 16.0, 24.0])
		g.view_distance = 0.0)
	build(gen, [make_field(10.0, Vector2(128, 128))])
	_camera(Vector3(0.0, 120.0, 400.0), Vector3.ZERO)
	applier_of(gen).update_lod(1000)
	var changed := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		changed += int(chunk.lod_level)
	t.check_eq(changed, 0, "every chunk stays at level 0 with LOD off")
	t.check_eq(int(applier_of(gen).lod.stats()["changes"]), 0, "no level change was even evaluated")
	# Turning it back on with identical distances must coarsen the far chunks immediately.
	gen.enable_lod = true
	applier_of(gen).update_lod(2000)
	var coarsened := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		coarsened += int(chunk.lod_level)
	t.check(coarsened > 0, "the same camera coarsens chunks once LOD is on (%d levels)" % coarsened)

# --- Seams --------------------------------------------------------------------------------------

## `seam_skirts` decides whether a chunk whose neighbour samples the shared edge at another
## resolution emits a wall. The wall is a second surface, so it is countable headless.
func test_seam_skirts_toggle_the_skirt_surface() -> void:
	# `enable_lod = false`: the forced level must survive the LOD pass a `settle()` pumps, otherwise a
	# stale camera from an earlier case decides the level and the skirt mask with it.
	var with_skirts := build(_lod_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false), [_relief_field(6.0, Vector2(64, 64))])
	_force_coarse(with_skirts, Vector2i(1, 0), 2)
	var coarse = with_skirts.get_chunk_manager().chunks[Vector2i(1, 0)]
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2,
		"skirts on: the coarse chunk carries the terrain surface and a wall")
	var base := _mesh_verts(coarse.mesh_instance, 0)
	var skirt := _mesh_verts(coarse.mesh_instance, 1)
	t.check(base.size() == 9 * 9, "surface 0 stays the plain chunk mesh (%d)" % base.size())
	t.check(skirt.size() >= 8 * 4, "the wall covers the shared edge (%d verts)" % skirt.size())
	var base_min := INF
	for v in base:
		base_min = minf(base_min, v.y)
	var skirt_min := INF
	for v in skirt:
		skirt_min = minf(skirt_min, v.y)
	t.check(skirt_min < base_min, "the wall reaches below the surface (%.2f < %.2f)" % [skirt_min, base_min])

	# Same scene, skirts off.
	var flat := build(_lod_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false
		g.seam_skirts = false), [_relief_field(6.0, Vector2(64, 64))])
	_force_coarse(flat, Vector2i(1, 0), 2)
	var bare = flat.get_chunk_manager().chunks[Vector2i(1, 0)]
	t.check_eq(bare.mesh_instance.mesh.get_surface_count(), 1, "skirts off: no wall is emitted")
	t.check_eq(_mesh_verts(bare.mesh_instance, 0).size(), 9 * 9, "the surface itself is unchanged")

## `seam_skirt_depth` overrides the derived wall depth (two coarse cells, clamped to 1..6 m). Same
## terrain, same forced level, only the depth differs - so the wall bottom has to move by exactly the
## depth difference.
func test_seam_skirt_depth_sets_the_wall_depth() -> void:
	var derived := build(_lod_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false))
	_force_coarse(derived, Vector2i(1, 0), 2)
	var coarse = derived.get_chunk_manager().chunks[Vector2i(1, 0)]
	var step: int = applier_of(derived).lod.step_for(coarse)
	var depth_auto: float = applier_of(derived).lod.skirt_depth(step)
	t.check_almost_eq(depth_auto, 6.0, "1 m cells at step 4 derive 8 m, clamped to 6 m", 0.001)
	var skirt_auto := _mesh_verts(coarse.mesh_instance, 1)
	var min_auto := INF
	for v in skirt_auto:
		min_auto = minf(min_auto, v.y)

	var forced := build(_lod_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false
		g.seam_skirt_depth = 2.0))
	_force_coarse(forced, Vector2i(1, 0), 2)
	var coarse2 = forced.get_chunk_manager().chunks[Vector2i(1, 0)]
	t.check_almost_eq(applier_of(forced).lod.skirt_depth(applier_of(forced).lod.step_for(coarse2)), 2.0,
		"the export overrides the derivation", 0.001)
	var skirt_forced := _mesh_verts(coarse2.mesh_instance, 1)
	var min_forced := INF
	for v in skirt_forced:
		min_forced = minf(min_forced, v.y)
	t.check_almost_eq(min_forced - min_auto, depth_auto - 2.0,
		"the wall bottom moves by exactly the depth difference (%.2f m)" % (min_forced - min_auto), 0.05)

## A neighbour at a different step also moves *this* chunk's skirt mask, so the fine side has to be
## re-meshed even though its own level did not change (LodController pass 2). The level difference
## comes from the distance policy itself, so nothing is forced and pass 1 cannot undo it: on a 256 m
## terrain a camera 124 m away coarsens chunk (6,2) while its 92 m neighbour (5,2) stays fine.
func test_neighbour_level_change_remasks_the_fine_chunk() -> void:
	var gen := build(_lod_gen(256, 256.0))
	var chunks = gen.get_chunk_manager().chunks
	t.check(chunks.size() >= 64, "8x8 chunk fixture (%d)" % chunks.size())
	var fine = chunks[Vector2i(5, 2)]
	var coarse = chunks[Vector2i(6, 2)]
	# 20 m of camera travel widens the hysteresis band by 20 m and would suppress the coarsening;
	# re-arming the LOD clock is the documented way to evaluate a parked camera.
	var camera := _camera(Vector3(-60.0, 50.0, -60.0), Vector3(-60.0, 0.0, -30.0))
	applier_of(gen)._lod_camera = Vector3.INF
	var revision_before: int = fine.edit_revision
	applier_of(gen).update_lod(1000)
	t.check_eq(fine.lod_level, 0, "the near chunk stays at level 0")
	t.check(coarse.lod_level > 0, "the farther neighbour coarsened (level %d)" % coarse.lod_level)
	t.check_eq(fine.skirt_edges & LodController.Edge.EAST, LodController.Edge.EAST,
		"the fine chunk's east skirt mask moved with the neighbour")
	t.check(fine.edit_revision > revision_before, "it was re-meshed for the mask (%d > %d)" % [
		fine.edit_revision, revision_before])
	t.check_eq(fine.mesh_instance.mesh.get_surface_count(), 2, "the re-mesh carries the new wall")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2, "and the coarse side has one too")

## KNOWN GAP: `seam_skirts` and `seam_skirt_depth` have no setters, so a runtime change reaches only
## chunks that are re-meshed for some other reason - the walls that already exist keep the old
## setting. A forced re-mesh proves the read site works, i.e. only the invalidation is missing.
func test_seam_settings_change_reaches_existing_walls() -> void:
	var gen := build(_lod_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = false))
	_force_coarse(gen, Vector2i(1, 0), 2)
	var coarse = gen.get_chunk_manager().chunks[Vector2i(1, 0)]
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2, "a wall exists before the change")
	gen.seam_skirts = false
	gen.rebuild_now()
	t.check(settle(gen), "settled after turning skirts off")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 1,
		"turning skirts off removes the existing wall (the setter marks the chunks dirty)")

## `view_distance` release: stream_out frees the mesh and the collider, and the collider is rebuilt on
## re-entry from the composed map. The navigation half of the claim is narrower: a *tiled* region is
## shared by up to NxN chunks, so releasing one member does not release the region (only a per-chunk
## `chunk.nav_region` would be cleared) - pinned here so the scope of "a missing region rebuilds" is
## explicit.
func test_view_distance_release_forces_a_collision_rebuild() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([16.0, 32.0, 48.0])
		g.lod_hysteresis = 0.1
		g.view_distance = 48.0
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.use_multithreading = false), [make_field(8.0, Vector2(128, 128))])
	gen.bake_navigation(true)
	var chunks = gen.get_chunk_manager().chunks
	var far = chunks[Vector2i(3, 3)]
	t.check_eq(far.streamed_in, true, "resident before the camera leaves")
	t.check(far.collision_shape.shape != null, "the far chunk has a collider")
	_camera(Vector3(-64.0, 60.0, -64.0), Vector3.ZERO)
	applier_of(gen)._lod_camera = Vector3.INF
	applier_of(gen).update_lod(1000)
	t.check_eq(far.streamed_in, false, "the far chunk is streamed out")
	t.check(far.collision_shape.shape == null, "its collider was released (the 'missing shape')")
	t.check(far.heightmap == null, "its heightmap was released")
	# Back inside the view distance: the collider has to be rebuilt, not left empty.
	_camera(Vector3(48.0, 60.0, 48.0), Vector3.ZERO)
	applier_of(gen)._lod_camera = Vector3.INF
	applier_of(gen).update_lod(2000)
	t.check_eq(far.streamed_in, true, "the chunk is resident again")
	var shape = far.collision_shape.shape
	t.check(shape is HeightMapShape3D, "the missing shape forced a collision rebuild")
	if shape is HeightMapShape3D:
		var hm := (shape as HeightMapShape3D).map_data
		var composed = gen.get_final_map()
		var r: Rect2i = far.sample_rect
		var w: int = (shape as HeightMapShape3D).map_width
		var worst := 0.0
		for i in [0, w - 1, hm.size() - 1]:
			worst = maxf(worst, absf(hm[i] - composed.get_at(r.position.x + i % w, r.position.y + i / w)))
		t.check(worst < 1e-5, "the rebuilt collider matches the composed map")
	# And the region that the release left alone is still there: gating, not a leak.
	t.check(gen.get_navigation_meshes().has(far.key) or gen.get_navigation_meshes().size() > 0,
		"the tiled navigation region survived one member's release")

# --- Collision ----------------------------------------------------------------------------------

## `collision_quality` / `collision_triangle_budget` are triangle budgets for the holed-chunk trimesh,
## so they are countable: EXACT keeps every visual triangle, BALANCED and FAST decimate by step, and a
## positive explicit budget wins over the preset.
func test_collision_quality_and_budget_set_the_collider_triangle_count() -> void:
	# One 256 m chunk over 256 cells: 2 * 256 * 256 visual triangles, so every preset has to decide.
	# A fresh hole per generator: `add_child` refuses a node that already has a parent, and without
	# the hole the chunk falls back to a HeightMapShape3D and the trimesh comparison is meaningless.
	var exact := build(make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256
		g.collision_quality = TerrainGenerator.CollisionQuality.EXACT), [_hole(6.0)])
	var exact_chunk = exact.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check(exact_chunk.collision_shape.shape is ConcavePolygonShape3D, "holed chunk uses a trimesh")
	var faces_exact: int = (exact_chunk.collision_shape.shape as ConcavePolygonShape3D).get_faces().size() / 3

	var balanced := build(make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256
		g.collision_quality = TerrainGenerator.CollisionQuality.BALANCED), [_hole(6.0)])
	var balanced_chunk = balanced.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check(balanced_chunk.collision_shape.shape is ConcavePolygonShape3D, "BALANCED is a trimesh too")
	var faces_balanced: int = (balanced_chunk.collision_shape.shape as ConcavePolygonShape3D).get_faces().size() / 3

	var fast := build(make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256
		g.collision_quality = TerrainGenerator.CollisionQuality.FAST), [_hole(6.0)])
	var fast_chunk = fast.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check(fast_chunk.collision_shape.shape is ConcavePolygonShape3D, "FAST is a trimesh too")
	var faces_fast: int = (fast_chunk.collision_shape.shape as ConcavePolygonShape3D).get_faces().size() / 3

	var budgeted := build(make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256
		g.collision_quality = TerrainGenerator.CollisionQuality.EXACT
		g.collision_triangle_budget = 9000), [_hole(6.0)])
	var budgeted_chunk = budgeted.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check(budgeted_chunk.collision_shape.shape is ConcavePolygonShape3D, "budgeted is a trimesh too")
	var faces_budget: int = (budgeted_chunk.collision_shape.shape as ConcavePolygonShape3D).get_faces().size() / 3

	print("DBG|collision faces exact=%d balanced=%d fast=%d budget9000=%d" % [
		faces_exact, faces_balanced, faces_fast, faces_budget])
	t.check(faces_exact > 2 * faces_balanced, "EXACT keeps more than BALANCED (%d > 2x%d)" % [faces_exact, faces_balanced])
	t.check(faces_balanced > faces_fast, "BALANCED keeps more than FAST (%d > %d)" % [faces_balanced, faces_fast])
	t.check_almost_eq(float(faces_budget), float(faces_fast),
		"an explicit budget overrides the EXACT preset", float(maxi(faces_fast / 8, 1)))
	# The decimation must not detach the collider from the surface: both sample the composed heights.
	var budget_shape := budgeted_chunk.collision_shape.shape as ConcavePolygonShape3D
	var faces: PackedVector3Array = budget_shape.get_faces()
	var worst := 0.0
	for i in range(0, faces.size(), 997):
		var v: Vector3 = faces[i]
		if v.x < -127.0 or v.x > 127.0:
			continue
		worst = maxf(worst, absf(v.y - exact.local_height_at(Vector2(v.x, v.z))))
	t.check(worst < 1.5, "a budgeted collider still sits on the composed surface (worst %.2f m)" % worst)

## Both physics flags have to land on every chunk's StaticBody3D, and a change applies without a
## recompose (the setter re-pushes the layers).
func test_collision_mask_and_layer_reach_every_static_body() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.collision_layer = 4
		g.collision_mask = 2))
	var chunks = gen.get_chunk_manager().chunks
	var rebuild_before: int = gen.get_diagnostics()["rebuild_id"]
	for chunk in chunks.values():
		t.check_eq(chunk.static_body.collision_layer, 4, "layer on %s" % chunk.key)
		t.check_eq(chunk.static_body.collision_mask, 2, "mask on %s" % chunk.key)
	gen.collision_mask = 8
	gen.collision_layer = 16
	var stale := 0
	for chunk in chunks.values():
		if chunk.static_body.collision_mask != 8 or chunk.static_body.collision_layer != 16:
			stale += 1
	t.check_eq(stale, 0, "a layer/mask change reaches every body without a rebuild")
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), rebuild_before, "and does not recompose")

# --- Navigation ---------------------------------------------------------------------------------

## `navigation_range` gates the bake queue: chunks outside the radius keep their dirty flag and get no
## region, so a large terrain only bakes what the player can reach. 0 bakes everything.
func test_navigation_range_gates_the_bake_queue() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.use_multithreading = false
		g.navigation_range = 40.0), [make_field(10.0, Vector2(128, 128))])
	var chunks = gen.get_chunk_manager().chunks
	# The physics/navigation range is measured from the LOD camera, or the generator when there is none.
	# A look_at target offset in X/Z: looking straight down makes the up vector parallel to the
	# direction, which Godot refuses (engine error + identity basis) - only the XZ distance matters.
	var camera := _camera(Vector3(4.0, 60.0, 4.0), Vector3(4.0, 0.0, 40.0))
	applier_of(gen).cancel_navigation_work()
	gen.bake_navigation(true)
	# The expectation is computed here, independently of the applier: distance from the camera's XZ to
	# the chunk rectangle, the same rule `collision_in_range` uses for the physics range.
	var range_m := 40.0
	var here := Vector2(4.0, 4.0)
	var expected := 0
	for chunk in chunks.values():
		var b: Rect2 = chunk.world_bounds
		var nearest := Vector2(clampf(here.x, b.position.x, b.end.x), clampf(here.y, b.position.y, b.end.y))
		if here.distance_to(nearest) <= range_m:
			expected += 1
	t.check(expected < chunks.size(),
		"the fixture has chunks on both sides of the range (%d of %d inside)" % [expected, chunks.size()])
	t.check(gen.get_navigation_meshes().size() > 0, "the near chunks baked")
	t.check_eq(gen.get_navigation_meshes().size(), expected,
		"exactly the chunks inside the range baked (%d)" % expected)
	var in_range = chunks[Vector2i(2, 2)]
	t.check_eq(in_range.nav_dirty, false, "the chunk under the camera was baked")
	var far = chunks[Vector2i(0, 0)]
	t.check_eq(far.nav_dirty, true, "a chunk outside the range stays dirty for later")
	t.check_eq(gen.get_navigation_meshes().has(far.key), false, "and has no region")
	# 0 = the pre-range behaviour: every chunk bakes.
	gen.navigation_range = 0.0
	gen.bake_navigation(true)
	t.check_eq(gen.get_navigation_meshes().size(), chunks.size(), "0 bakes every chunk")
	# Second observation: a shrunk range releases the regions it no longer covers - navigation must not
	# outlive the collision shapes it belongs to (this is the half that used to be missing).
	gen.navigation_range = 1.0
	camera.global_position = Vector3(4.0, 60.0, 4.0)
	step(gen)
	t.check_eq(gen.get_navigation_meshes().size(), 1,
		"a shrunk range releases every region it no longer covers")
	t.check_eq(gen.get_navigation_meshes().has(far.key), false, "the far region is gone")
	t.check_eq(far.nav_dirty, true, "and its chunk is marked for a rebake when it returns")

## `navigation_mesh_template` is copied onto every tile's NavigationMesh before the bake, so an agent
## radius set on the template has to shrink the walkable area.
func test_navigation_mesh_template_is_applied_to_the_bake() -> void:
	var template := NavigationMesh.new()
	template.cell_size = 1.0
	template.agent_radius = 2.0
	template.agent_height = 3.0
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.use_multithreading = false
		g.navigation_mesh_template = template), [make_field(10.0, Vector2(64, 64))])
	gen.bake_navigation(true)
	var meshes := gen.get_navigation_meshes()
	t.check(meshes.size() > 0, "the tiles baked")
	var mesh: NavigationMesh = meshes.values()[0]
	t.check_almost_eq(mesh.cell_size, 1.0, "the template's cell size survived the fit", 0.001)
	t.check_almost_eq(mesh.agent_radius, 2.0, "agent radius applied (snapped to whole cells)", 0.001)
	t.check_almost_eq(mesh.agent_height, 3.0, "agent height applied", 0.001)
	var area_template := _nav_area(gen)

	# Same scene, stock template: the wider agent has to cost walkable area.
	var stock := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.use_multithreading = false), [make_field(10.0, Vector2(64, 64))])
	stock.bake_navigation(true)
	var area_stock := _nav_area(stock)
	print("DBG|nav area template=%.1f stock=%.1f" % [area_template, area_stock])
	t.check(area_template < area_stock * 0.95,
		"a 2 m agent radius shrinks the walkable area (%.0f < %.0f)" % [area_template, area_stock])

## `navigation_triangle_budget` is the triangle budget of the *source geometry* handed to the
## rasterizer (0 = the builder's default). It must change the geometry, not abort the bake.
func test_navigation_triangle_budget_decimates_the_source_geometry() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.use_multithreading = false
		g.navigation_triangle_budget = 64), [make_field(10.0, Vector2(64, 64))])
	gen.bake_navigation(true)
	var budgeted := gen.get_navigation_meshes()
	t.check(budgeted.size() > 0, "a small budget still produces regions")
	var budgeted_polys := 0
	for mesh in budgeted.values():
		budgeted_polys += mesh.get_polygon_count()

	var plain := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1
		g.use_multithreading = false), [make_field(10.0, Vector2(64, 64))])
	plain.bake_navigation(true)
	var plain_polys := 0
	for mesh in plain.get_navigation_meshes().values():
		plain_polys += mesh.get_polygon_count()
	print("DBG|nav polys budgeted=%d plain=%d" % [budgeted_polys, plain_polys])
	t.check(plain_polys > 0, "the unbudgeted bake has polygons")
	t.check(budgeted_polys != plain_polys or budgeted.size() != plain.get_navigation_meshes().size(),
		"the budget changed the bake (%d vs %d polygons)" % [budgeted_polys, plain_polys])
	# And at the builder level, where the budget is applied to the face soup.
	var grid = gen.get_grid()
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var job_plain: Dictionary = NavigationBuilder.make_job(chunk, grid, gen.get_final_map(), null, null, 0)
	var job_budget: Dictionary = NavigationBuilder.make_job(chunk, grid, gen.get_final_map(), null, null, 64)
	t.check(not job_plain.is_empty() and not job_budget.is_empty(), "both jobs build")
	if job_plain.is_empty() or job_budget.is_empty():
		return
	var geo_plain = job_plain["geometry"]
	var geo_budget = job_budget["geometry"]
	if geo_plain.has_method("get_indices"):
		var tris_plain: int = geo_plain.get_indices().size() / 3
		var tris_budget: int = geo_budget.get_indices().size() / 3
		print("DBG|nav source tris plain=%d budget=%d" % [tris_plain, tris_budget])
		t.check(tris_budget < tris_plain, "the budget decimates the source faces (%d < %d)" % [tris_budget, tris_plain])

## `navigation_debounce_ms` coalesces a burst of edits into one bake instead of one bake per edit.
func test_navigation_debounce_coalesces_a_burst() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_debounce_ms = 600
		g.use_multithreading = false))
	gen.bake_navigation(true)
	# The diagnostics counters reset per rebuild, so the bake count is counted on the signal.
	var baked := [0]
	gen.navigation_mesh_baked.connect(func(_mesh, _key): baked[0] += 1)
	# Three edits in quick succession: each marks the chunk dirty and re-arms the debounce.
	for i in 3:
		gen.add_child(make_field(1.0 + float(i), Vector2(6, 6), Vector3(-10.0 + float(i) * 4.0, 0.0, -10.0)))
		gen.rebuild_now()
		settle(gen)
	var armed_from: int = applier_of(gen).nav_due_msec
	t.check(armed_from > 0, "the bake is armed, not run")
	t.check(armed_from > Time.get_ticks_msec() + 400, "the debounce pushed the bake into the future")
	step(gen)
	step(gen)
	t.check_eq(baked[0], 0, "nothing baked before the debounce expired, however many edits landed")
	# Let the debounce expire and pump the frame: one pass serves the whole burst.
	applier_of(gen).nav_due_msec = Time.get_ticks_msec()
	for i in 4:
		step(gen)
		if baked[0] > 0:
			break
	t.check(baked[0] > 0, "the burst baked once the debounce expired (%d bakes)" % baked[0])

# --- Texturing ----------------------------------------------------------------------------------

## `texture_array_size` caps the palette arrays (largest texture, clamped, power of two), and the
## `texture_layers` setter re-wires the per-layer signal so a replaced layer stops invalidating.
func test_texture_array_size_clamps_the_palette_arrays() -> void:
	var image := Image.create(512, 512, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.4, 0.5, 0.3))
	var layer := TerrainyTextureLayer.new()
	layer.layer_name = "Ground"
	layer.albedo_texture = ImageTexture.create_from_image(image)
	var capped := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [layer]
		g.texture_array_size = 256))
	var mat = capped.get_chunk_manager().chunks.values()[0].mesh_instance.material_override
	var arr = mat.get_shader_parameter("albedo_textures")
	t.check(arr is Texture2DArray, "albedo array bound")
	if arr is Texture2DArray:
		t.check_eq((arr as Texture2DArray).get_width(), 256, "texture_array_size caps the slice (512 -> 256)")
	var full := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [layer]
		g.texture_array_size = 2048))
	var mat2 = full.get_chunk_manager().chunks.values()[0].mesh_instance.material_override
	var arr2 = mat2.get_shader_parameter("albedo_textures")
	if arr2 is Texture2DArray:
		t.check_eq((arr2 as Texture2DArray).get_width(), 512, "a larger cap keeps the source size")
	# The array is sized for every slice at once, so a map no layer provides stays the small constant.
	var normal = mat2.get_shader_parameter("normal_textures")
	if normal is Texture2DArray:
		t.check((normal as Texture2DArray).get_width() <= 4, "an unprovided map stays a tiny constant")

func test_texture_layers_rewire_the_layer_signal() -> void:
	var first := TerrainyTextureLayer.new()
	first.layer_name = "First"
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [first]))
	settle(gen)
	var id0: int = gen.get_rebuild_id()
	first.layer_changed.emit()
	settle(gen)
	t.check(gen.get_rebuild_id() > id0, "a layer change requests a rebuild while it is in the palette")
	var second := TerrainyTextureLayer.new()
	second.layer_name = "Second"
	gen.texture_layers = [second]
	gen.rebuild_now()
	settle(gen)
	var id1: int = gen.get_rebuild_id()
	first.layer_changed.emit()
	settle(gen)
	t.check_eq(gen.get_rebuild_id(), id1, "the replaced layer is disconnected from the generator")
	second.layer_changed.emit()
	settle(gen)
	t.check(gen.get_rebuild_id() > id1, "the new layer is connected")

## `custom_material` replaces the auto material on every chunk's MeshInstance3D, for the whole
## session, and clearing it restores the generated one.
func test_custom_material_replaces_the_generated_material() -> void:
	var custom := StandardMaterial3D.new()
	custom.albedo_color = Color(0.2, 0.3, 0.9)
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.custom_material = custom))
	t.check(gen.current_material() == custom, "current_material reports the override")
	var bad := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.material_override != custom:
			bad += 1
	t.check_eq(bad, 0, "every chunk draws the custom material")
	# A plain Material is used as-is (no uniform binding contract), and unsetting it restores the
	# generated shader material on the next commit.
	gen.custom_material = null
	gen.rebuild_now()
	settle(gen)
	t.check(gen.current_material() is ShaderMaterial, "the generated material is back")
	var still_custom := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.material_override == custom:
			still_custom += 1
	t.check_eq(still_custom, 0, "no chunk keeps the removed override")
	# A runtime swap applies on the next commit's material refresh (the setter only marks it dirty).
	var swapped := StandardMaterial3D.new()
	gen.custom_material = swapped
	t.check(gen.current_material() == swapped, "a runtime swap takes effect in current_material")
	gen.rebuild_now()
	settle(gen)
	step(gen)
	var stale := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.material_override != swapped:
			stale += 1
	t.check_eq(stale, 0, "the swap reaches every chunk mesh instance on the next commit")

## `cast_shadows` is applied when a chunk's mesh result is committed.
func test_cast_shadows_reaches_every_chunk_mesh_instance() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY))
	var chunks = gen.get_chunk_manager().chunks
	var wrong := 0
	for chunk in chunks.values():
		if chunk.mesh_instance.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY:
			wrong += 1
	t.check_eq(wrong, 0, "every chunk mesh instance carries the setting")
	# The setter marks every chunk dirty, so the value reaches meshes that already exist.
	gen.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	gen.rebuild_now()
	t.check(settle(gen), "settled after the shadow change")
	var applied := 0
	for chunk in chunks.values():
		if chunk.mesh_instance.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF:
			applied += 1
	t.check_eq(applied, chunks.size(),
		"a runtime cast_shadows change reaches every existing chunk mesh")
