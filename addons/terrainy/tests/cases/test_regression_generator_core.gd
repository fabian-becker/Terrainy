extends "res://addons/terrainy/tests/framework/test_case.gd"

## Deep regression: the *generator core* of TerrainGenerator - grid derivation, height range,
## chunking, build plumbing, threading, budgets. The renderer half (chunk visuals, LOD, collision, navigation, materials) is a separate area.
##
## Every case here changes one exported property and asserts an *observable* effect: a composed
## height, the height-image bytes hash, a chunk rect, a rebuild id, counts of frames, or a
## diagnostics counter. Assign-and-read-back is not used anywhere.
##
## The cell size is 0.3 m (76.8 m / 256 cells) wherever a case compares two composes, because a
## cell that is not exactly representable is where a band split can move a height.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")
const GpuPaint = preload("res://addons/terrainy/gen/build/gpu/gpu_paint.gd")

## Bytes hash of the committed height image: the fingerprint two composes must agree on.
func _height_hash(gen: TerrainGenerator) -> int:
	var image: Image = gen.get_final_image()
	if image == null:
		return 0
	return hash(image.get_data())

## Samples per side squared of the committed height image (for messages).
func _samples(gen: TerrainGenerator) -> int:
	var image: Image = gen.get_final_image()
	return image.get_width() * image.get_height() if image != null else 0

## A relief-bearing field, so a compose actually evaluates noise instead of a flat profile.
func _noisy_field(height: float, size: Vector2, pos: Vector3 = Vector3.ZERO, weight: float = 4.0) -> TerrainFieldNode:
	var f := make_field(height, size, pos)
	var rel := TerrainReliefSource.new()
	rel.weight = weight
	f.relief_layers = [rel]
	return f

# --- 1. preserve_cell_size: size and resolution are coupled --------------------------------

func test_preserve_cell_size_couples_size_and_resolution() -> void:
	var gen := TerrainGenerator.new()
	t.check(gen.preserve_cell_size, "on by default")
	gen.terrain_size = 512.0
	t.check_eq(gen.terrain_resolution, 512, "resolution follows the world size")
	t.check_almost_eq(gen.cell_size, 1.0, "metres per cell are kept")
	t.check_almost_eq(gen.get_grid().cell, 1.0, "the grid agrees")
	# The other direction: an explicit resolution re-derives the cell size from the same pair.
	gen.terrain_resolution = 256
	t.check_almost_eq(gen.cell_size, 2.0, "resolution drives metres per cell (512 m / 256 cells)")
	t.check_almost_eq(gen.get_grid().cell, 2.0, "the grid follows the resolution too")
	# Off: the two move independently (the 0.x fixed-cell-count behaviour).
	gen.preserve_cell_size = false
	gen.terrain_size = 1024.0
	t.check_eq(gen.terrain_resolution, 256, "the cell count stays fixed")
	t.check_almost_eq(gen.cell_size, 4.0, "the terrain coarsens instead")
	gen.terrain_size = 64.0
	t.check_eq(gen.terrain_resolution, 256, "still fixed")
	t.check_almost_eq(gen.cell_size, 0.25, "and the cells shrink with the terrain")
	gen.free()

func test_explicit_cell_size_re_derives_the_resolution_even_when_preserve_is_off() -> void:
	# `_retune_sizing(true)` is forced for a direct cell_size edit: it is always explicit, unlike a
	# terrain_size change which only follows when preserve_cell_size is on.
	var gen := TerrainGenerator.new()
	gen.preserve_cell_size = false
	gen.terrain_size = 64.0
	gen.terrain_resolution = 64
	t.check_almost_eq(gen.cell_size, 1.0, "64 m / 64 cells")
	gen.cell_size = 0.5
	t.check_eq(gen.terrain_resolution, 128, "an explicit 0.5 m cell doubles the cell count")
	t.check_almost_eq(gen.cell_size, 0.5, "and survives the derivation")
	gen.free()

# --- 2. grid derivation and the chunk layout ------------------------------------------------

func test_non_divisible_chunk_layout_matches_the_predicted_rects() -> void:
	# 100 cells in 32-cell chunks: ceil(100/32) = 4 chunks per side, the last one 4 cells wide.
	# `ChunkManager.predicted_rects` is what the compose worker hashes instead of the live chunks,
	# so it must describe exactly the chunk set the commit builds.
	var gen := build(make_generator(100, 100.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32), [make_field(5.0, Vector2(80, 80))])
	var grid = gen.get_grid()
	var predicted: Dictionary = ChunkManager.predicted_rects(grid, gen.chunk_size)
	var chunks: Dictionary = gen.get_chunk_manager().chunks
	t.check_eq(chunks.size(), 16, "ceil(100/32) = 4 chunks per side")
	t.check_eq(predicted.size(), chunks.size(), "predicted and committed chunk sets are the same size")
	var mismatched := 0
	var missing := 0
	for key in predicted:
		if not chunks.has(key):
			missing += 1
			continue
		if chunks[key].sample_rect != predicted[key]:
			mismatched += 1
	t.check_eq(missing, 0, "every predicted key exists")
	t.check_eq(mismatched, 0, "every predicted rect is the committed rect")
	var corner = chunks[Vector2i(3, 3)]
	t.check_eq(corner.sample_rect, Rect2i(96, 96, 5, 5), "the last chunk holds the 4 remaining cells")
	# Neighbours share exactly their border sample and their world rects meet without a gap.
	var a = chunks[Vector2i(0, 0)]
	var b = chunks[Vector2i(1, 0)]
	t.check_eq(b.sample_rect.position.x, a.sample_rect.position.x + a.sample_rect.size.x - 1,
		"chunk (1,0) starts on chunk (0,0)'s last sample")
	t.check_almost_eq(a.world_bounds.end.x, b.world_bounds.position.x, "world bounds meet exactly", 1e-4)
	var c = chunks[Vector2i(0, 1)]
	t.check_almost_eq(a.world_bounds.end.y, c.world_bounds.position.y, "also along Z", 1e-4)
	# Union of the chunk world rects is the terrain rect.
	var covered := Rect2(a.world_bounds)
	for chunk in chunks.values():
		covered = covered.merge(chunk.world_bounds)
	t.check(covered.is_equal_approx(gen.get_terrain_world_rect()), "the chunk set tiles the terrain rect")

func test_chunk_size_is_a_cell_count_not_metres() -> void:
	# The exported doc says "cells per chunk side", and the world size follows cell_size. The
	# regression brief calls chunk_size a metre value - this case is the second opinion on that.
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32), [make_field(4.0, Vector2(40, 40))])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check_almost_eq(chunk.world_bounds.size.x, 32.0, "32 cells at 1 m span 32 m")
	gen.preserve_cell_size = false
	gen.terrain_size = 128.0
	gen.rebuild_now()
	t.check_eq(gen.get_chunk_manager().chunks.size(), 4, "still 2x2 chunks (64 cells / 32)")
	chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	t.check_almost_eq(gen.cell_size, 2.0, "the cell size doubled")
	t.check_almost_eq(chunk.world_bounds.size.x, 64.0, "the same 32 cells now span 64 m")
	# A metre-sized chunk_size would have kept 32 m here, which it does not.

func test_chunk_resolution_sets_the_lod0_mesh_step_only() -> void:
	# `chunk_resolution` is the mesh cell count per chunk, not a chunk grid value: it derives a
	# mesh step, and collision / height data keep every cell.
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 64), [make_field(6.0, Vector2(60, 60))])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var full_vertices: int = (chunk.mesh_instance.mesh as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size()
	t.check_eq(applier_of(gen).mesh_step(chunk), 1, "chunk_resolution = 0 meshes every cell")
	t.check_eq(full_vertices, 65 * 65, "65x65 vertices for 64 cells")
	t.check_eq(gen.get_chunk_manager().chunks.size(), 1, "one 64-cell chunk")
	gen.chunk_resolution = 16
	gen.rebuild_now()
	chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var coarse_vertices: int = (chunk.mesh_instance.mesh as ArrayMesh).surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size()
	t.check_eq(applier_of(gen).mesh_step(chunk), 4, "64 cells / 16 = every 4th cell")
	t.check_eq(coarse_vertices, 17 * 17, "17x17 vertices")
	t.check_eq(chunk.heightmap.get_width(), 65, "the height data stays full resolution")
	t.check(chunk.collision_heights.size() > 0 or chunk.has_holes, "collision keeps its CPU data")

# --- 3. height range -----------------------------------------------------------------------

func test_heights_clamp_to_max_height() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.max_height = 10.0), [make_field(50.0, Vector2(40, 40))])
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "the 50 m peak is clamped at max_height")
	var top: float = gen.get_final_map().min_max().y
	t.check_almost_eq(top, 10.0, "the committed bounds report the clamped maximum", 0.001)

func test_heights_clamp_to_min_height() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.min_height = -5.0), [make_field(-30.0, Vector2(40, 40))])
	t.check_almost_eq(h_at(gen, 0, 0), -5.0, "the -30 m pit is clamped at min_height")
	t.check_almost_eq(gen.get_final_map().min_max().x, -5.0, "the committed bounds report the clamped minimum", 0.001)

func test_base_height_is_the_fill_value_of_the_composite() -> void:
	var gen := build(make_generator(32, 32.0, func(g: TerrainGenerator) -> void:
		g.base_height = 7.5))
	var flat := true
	for value in gen.get_procedural_map().data:
		if value != 7.5:
			flat = false
	t.check(flat, "an empty scene's composite is exactly base_height at every sample")
	t.check_almost_eq(gen.get_final_map().get_at(16, 16), 7.5, "the committed map carries it")
	# A paint height layer is an offset onto that fill, so base_height lands once, not twice.
	var layer := TerrainPaintLayer.new()
	gen.add_child(layer)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 1.0)])
	t.check_almost_eq(gen.get_procedural_map().get_at(16, 16), 7.5, "the procedural map still holds the bare fill")
	t.check_almost_eq(h_at(gen, 0, 0), 8.5, "the painted metre adds to it exactly once", 0.01)

func test_paint_layers_are_reclamped_by_the_final_clamp() -> void:
	# The clamp lives in Composer.compose() and the paint stage runs afterwards; both paint paths
	# (the commit and the incremental repaint) now clamp their painted result, so a stroke cannot
	# breach the author's range.
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.max_height = 2.0), [make_field(10.0, Vector2(40, 40))])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "the composite is clamped")
	var layer := TerrainPaintLayer.new()
	gen.add_child(layer)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 4.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "a painted raise cannot push past max_height", 0.01)
	t.check(gen.get_procedural_map() != null, "the procedural map is still there")

func test_inverted_height_range_is_normalised() -> void:
	# min_height > max_height is read as swapped, so every sample stays inside the band the author
	# typed. Feeding clampf(v, hi, lo) straight through is non-monotonic: with a base of 5 and a field
	# of 50 in a 10..0 range, the old code collapsed BOTH to 0, i.e. below min_height.
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.base_height = 5.0
		g.min_height = 10.0
		g.max_height = 0.0), [make_field(50.0, Vector2(40, 40))])
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "the field clamps to the effective upper bound")
	t.check_almost_eq(h_at(gen, 60, 60), 5.0, "and the base height is not pushed out of the band")
	var data: PackedFloat32Array = gen.get_final_map().data
	var finite := true
	var lo: float = INF
	var hi: float = -INF
	for value in data:
		if not is_finite(value):
			finite = false
			continue
		lo = minf(lo, value)
		hi = maxf(hi, value)
	t.check(finite, "no NaN/Inf with min_height > max_height")
	t.check_in_range(lo, 0.0, 10.0, "every sample is inside the normalised range (%d samples)" % data.size())
	t.check_in_range(hi, 0.0, 10.0, "and none leaks past the upper bound")
	t.check_almost_eq(hi, 10.0, "the field still reaches the effective upper bound", 0.001)

# --- 4. noise_seed determinism -------------------------------------------------------------

func test_noise_seed_is_deterministic() -> void:
	var make := func(seed_value: int) -> TerrainGenerator:
		var g := make_generator(128, 128.0, func(x: TerrainGenerator) -> void:
			x.noise_seed = seed_value)
		return build(g, [_noisy_field(8.0, Vector2(60, 60), Vector3.ZERO, 6.0)])
	var a: TerrainGenerator = make.call(7)
	var b: TerrainGenerator = make.call(7)
	var c: TerrainGenerator = make.call(8)
	var ha := _height_hash(a)
	t.check_not_eq(ha, 0, "a height image was composed")
	t.check_eq(ha, _height_hash(b), "the same seed composes identical bytes")
	t.check_not_eq(ha, _height_hash(c), "a different generator seed changes the terrain")
	a.force_rebuild()
	a.rebuild_now()
	t.check_eq(_height_hash(a), ha, "a forced rebuild of the same seed reproduces the bytes")

func test_generator_seed_reaches_every_relief_source() -> void:
	# The relief source has its own seed; the effective one is hash([generator_seed, source_seed]),
	# so the generator owns determinism and a source can only shift it, never escape it.
	var rel := TerrainReliefSource.new()
	t.check_eq(rel.noise_seed, 0, "the source's own seed defaults to 0")
	t.check_not_eq(rel.effective_seed(0), rel.effective_seed(1), "the generator seed moves the effective seed")
	var f := make_field(8.0, Vector2(40, 40))
	f.relief_layers = [rel]
	var grid = TerrainGrid.new(32, 32.0)
	var snap_a = f.make_snapshot({"grid": grid, "generator_xform": Transform3D.IDENTITY, "noise_seed": 5})
	var snap_b = f.make_snapshot({"grid": grid, "generator_xform": Transform3D.IDENTITY, "noise_seed": 6})
	t.check_eq(snap_a.relief_noise.size(), 1, "one relief layer in the snapshot")
	t.check_eq(snap_a.relief_noise[0].seed, rel.effective_seed(5), "the snapshot seeds the noise from the context seed")
	t.check_not_eq(snap_a.relief_noise[0].seed, snap_b.relief_noise[0].seed, "a different context seed re-seeds it")
	t.check_not_eq(snap_a.signature, snap_b.signature, "and the field signature carries the seed")
	# A source that brings its own seed still combines with the generator's.
	rel.noise_seed = 3
	t.check_not_eq(rel.effective_seed(0), rel.effective_seed(5),
		"the generator seed still moves a source that has its own seed")
	t.check_not_eq(rel.effective_seed(5), TerrainReliefSource.new().effective_seed(5),
		"and the source's own seed changes the effective seed at the same generator seed")
	f.free()

# --- 5. auto_update ------------------------------------------------------------------------

func test_auto_update_false_suppresses_edits_but_not_the_first_build() -> void:
	# A game build always builds: the very first rebuild is not gated by the flag (headless is not
	# the editor, so this is the "game build" half of the contract).
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.auto_update = false)
	var f := make_field(3.0, Vector2(20, 20))
	gen.add_child(f)
	spawn(gen)
	t.check(settle(gen), "settled")
	t.check_eq(gen.get_diagnostics()["rebuild_id"], 1, "the initial build happened")
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "and it produced the terrain")
	# An inspector edit no longer rebuilds.
	f.profile_height = 9.0
	t.check(not gen.is_rebuilding(), "no rebuild was requested by the edit")
	t.check_eq(gen.get_diagnostics()["rebuild_id"], 1, "the rebuild id did not move")
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "and the terrain still shows the old height")
	# A manual rebuild still works, and takes exactly one rebuild id.
	gen.rebuild_now()
	t.check_eq(gen.get_diagnostics()["rebuild_id"], 2, "rebuild_now() opens one rebuild, not two")
	t.check_almost_eq(h_at(gen, 0, 0), 9.0, "the manual rebuild picked up the edit")

func test_auto_update_true_rebuilds_on_an_edit() -> void:
	# The control for the case above: with the flag on, the same edit requests a rebuild.
	var gen := make_generator(64, 64.0)
	var f := make_field(3.0, Vector2(20, 20))
	gen.add_child(f)
	spawn(gen)
	t.check(settle(gen), "settled")
	t.check_eq(gen.get_diagnostics()["rebuild_id"], 1, "initial build")
	f.profile_height = 9.0
	t.check(gen.is_rebuilding(), "the edit requested a rebuild")
	t.check(settle(gen), "settled")
	t.check_eq(gen.get_diagnostics()["rebuild_id"], 2, "one more rebuild id")
	t.check_almost_eq(h_at(gen, 0, 0), 9.0, "new height committed")

func test_force_rebuild_bypasses_auto_update() -> void:
	# `force_rebuild()` requests an *immediate* rebuild and `_request_rebuild()` only refuses the
	# non-immediate path. Pinned so nobody assumes the flag gates the whole API.
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.auto_update = false), [make_field(3.0, Vector2(20, 20))])
	var before: int = gen.get_diagnostics()["rebuild_id"]
	gen.force_rebuild()
	t.check(gen.is_rebuilding(), "an immediate request is not suppressed by auto_update = false")
	t.check(settle(gen), "settled")
	t.check_eq(gen.get_diagnostics()["rebuild_id"], before + 1, "and it composed again")

# --- 6. preview_isolate_node ---------------------------------------------------------------

func test_isolate_preview_restores_bit_identical_heights() -> void:
	var a := make_field(6.0, Vector2(24, 24))
	var b := make_field(3.0, Vector2(12, 12), Vector3(20, 0, 20))
	var gen := build(make_generator(64, 64.0), [a, b])
	var full := _height_hash(gen)
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "both fields composed")
	t.check_almost_eq(h_at(gen, 20, 20), 3.0, "the second field too")
	gen.preview_isolate_node = b
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "isolating b drops a")
	t.check_almost_eq(h_at(gen, 20, 20), 3.0, "b still composes")
	t.check_not_eq(_height_hash(gen), full, "the isolated compose is a different surface")
	gen.preview_isolate_node = null
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "clearing the isolation restores a")
	t.check_eq(_height_hash(gen), full, "and the full compose is bit-identical to the original")

# --- 7. threading --------------------------------------------------------------------------

func test_multithreading_off_and_on_compose_identical_heights() -> void:
	# Cell 0.3 (76.8 m / 256 cells): the band split and the per-row world coordinate are the only
	# difference between these two runs, so one differing bit means a band read or wrote something
	# it does not own. `use_multithreading` off also forces compose_worker_threads() to 1.
	var make := func(threaded: bool) -> TerrainGenerator:
		var g := make_generator(256, 76.8, func(x: TerrainGenerator) -> void:
			x.use_multithreading = threaded)
		var f := _noisy_field(9.0, Vector2(40, 40), Vector3(-3, 0, 1), 6.0)
		var group := TerrainFieldGroup.new()
		group.add_child(make_field(4.0, Vector2(12, 12), Vector3(-8, 0, 5)))
		group.add_child(make_field(5.0, Vector2(12, 12), Vector3(2, 0, 5)))
		var smooth := TerrainSmoothModifier.new()
		smooth.radius = 1.5
		smooth.space = TerrainTypes.Space.GROUP
		group.add_child(smooth)
		var clamp_mod := TerrainClampModifier.new()
		clamp_mod.use_min = false
		clamp_mod.max_height = 12.0
		var mask := TerrainMaskRegion.new()
		mask.size = Vector2(30, 30)
		clamp_mod.mask = mask
		g.add_child(f)
		g.add_child(group)
		g.add_child(clamp_mod)
		spawn(g)
		t.check(settle(g, 60000), "settled")
		return g
	var threaded: TerrainGenerator = make.call(true)
	var serial: TerrainGenerator = make.call(false)
	t.check_eq(serial.compose_worker_threads(), 1, "use_multithreading = false means one band")
	t.check_eq(threaded.compose_worker_threads(),
		clampi(OS.get_processor_count() / 2, 1, maxi(OS.get_processor_count() - 1, 1)),
		"and on, it is half the cores unless max_worker_threads clamps it")
	if OS.get_processor_count() >= 4:
		t.check(threaded.compose_worker_threads() > 1, "the threaded run really was banded")
	t.check_almost_eq(threaded.get_grid().cell, 0.3, "the cell is not exactly representable", 1e-6)
	t.check_eq(_height_hash(threaded), _height_hash(serial),
		"threaded and serial composes are bit-identical (%d samples)" % _samples(threaded))
	t.check_almost_eq(h_at(threaded, 0, 0), h_at(serial, 0, 0), "and the queried heights agree", 0.0)

func test_a_local_edit_still_recomposes_the_whole_grid() -> void:
	# No region-scoped recompose exists: field maps are reused per signature (`fields_reused`), but
	# the composite walk always covers `grid.full_rect()` (composer.gd:65-81) and every chunk is
	# re-hashed against the new image. This is the structural half of "the addon cannot express a
	# partial rebuild"; the cost half is measured in D:/Repos/Terrainy-audit (compose is 96 % of a
	# 4096-cell build).
	var a := _noisy_field(6.0, Vector2(20, 20), Vector3(-20, 0, -20))
	var b := _noisy_field(9.0, Vector2(20, 20), Vector3(20, 0, 20))
	var gen := build(make_generator(64, 64.0), [a, b])
	var far_before: float = h_at(gen, 20, 20)
	t.check_almost_eq(far_before, 9.0, "the far field peaks at 9 m", 0.01)
	t.check_eq(gen.get_final_map().rect, gen.get_grid().full_rect(), "the committed map covers the whole grid")
	a.profile_height = 7.0
	gen.rebuild_now()
	var stats: Dictionary = gen.get_diagnostics()["stats"]
	t.check_eq(int(stats["evaluated"]) + int(stats["reused"]), 2, "both FIELD units are accounted for")
	t.check(int(stats["reused"]) >= 1, "the untouched field's map came from the cache (%d reused)" % int(stats["reused"]))
	t.check_eq(gen.get_final_map().rect, gen.get_grid().full_rect(), "the composite is still full-grid")
	t.check_almost_eq(h_at(gen, 20, 20), far_before, "the far field's height is bit-identical", 0.0)
	t.check_almost_eq(h_at(gen, -20, -20), 7.0, "the edited field moved", 0.01)

func test_compose_worker_threads_follows_max_worker_threads() -> void:
	var gen := make_generator(64, 64.0)
	var cores: int = OS.get_processor_count()
	t.check_eq(gen.max_worker_threads, 0, "0 = auto")
	t.check_eq(gen.compose_worker_threads(), clampi(cores / 2, 1, maxi(cores - 1, 1)), "auto: half the cores")
	gen.max_worker_threads = 1
	t.check_eq(gen.effective_worker_threads(), 1, "the per-chunk pool is capped too")
	t.check_eq(gen.compose_worker_threads(), 1, "and the compose budget follows the cap")
	gen.max_worker_threads = 2
	t.check_eq(gen.compose_worker_threads(), mini(cores / 2, 2), "a 2-thread cap lowers the band count")
	gen.max_worker_threads = 64
	t.check_eq(gen.compose_worker_threads(), clampi(cores / 2, 1, 64), "a huge cap cannot exceed half the cores")
	gen.use_multithreading = false
	t.check_eq(gen.compose_worker_threads(), 1, "multithreading off wins over the cap")
	gen.free()

# --- 8. frame budgets ---------------------------------------------------------------------

func _run_to_settle(gen: TerrainGenerator, budget_frames: int = 20000) -> Dictionary:
	var frames := 0
	var worst := 0
	var start := Time.get_ticks_msec()
	while gen.is_rebuilding() and frames < budget_frames:
		var t0 := Time.get_ticks_usec()
		step(gen)
		worst = maxi(worst, int((Time.get_ticks_usec() - t0) / 1000))
		frames += 1
		OS.delay_usec(200)
	return {"frames": frames, "worst_ms": worst, "settled": not gen.is_rebuilding(),
		"wall_ms": Time.get_ticks_msec() - start}

func test_apply_budget_extremes_still_make_progress() -> void:
	# 0 = unbudgeted, 1 = tighter than one chunk apply, 100 = more than the whole rebuild needs.
	# None of them may starve the queue or deadlock the rebuild.
	for budget in [0, 1, 100]:
		var gen := make_generator(96, 96.0, func(g: TerrainGenerator) -> void:
			g.chunk_size = 32
			g.chunk_apply_budget_ms = budget)
		for i in 3:
			gen.add_child(_noisy_field(6.0 + i, Vector2(40, 40), Vector3(-20 + i * 20, 0, 0), 3.0))
		spawn(gen)
		var run := _run_to_settle(gen)
		t.check(run["settled"], "budget %d ms: the rebuild finished (%d frames)" % [budget, run["frames"]])
		t.check(run["frames"] >= 1, "budget %d ms: at least one frame ran" % budget)
		t.check(run["worst_ms"] < 1500,
			"budget %d ms: no frame stalled the rebuild (%d ms, anti-deadlock bound)" % [budget, run["worst_ms"]])
		var unmeshed := 0
		for chunk in gen.get_chunk_manager().chunks.values():
			if chunk.mesh_instance.mesh == null:
				unmeshed += 1
		t.check_eq(unmeshed, 0, "budget %d ms: every chunk got a mesh" % budget)
		t.check_eq(gen.get_chunk_manager().dirty_chunks().size(), 0, "budget %d ms: queue drained" % budget)
		t.check(not gen.is_material_pending(), "budget %d ms: the tail ran (material refreshed)" % budget)
		if budget == 1:
			t.check(gen.get_diagnostics()["counters"].get("apply_frames", 0) > 0,
				"a 1 ms budget truncates at least one apply window (counter = truncated windows)")
		elif budget == 100:
			t.check_eq(gen.get_diagnostics()["counters"].get("apply_frames", 0), 0,
				"a 100 ms budget applies every chunk without truncating the window")
		t.check_eq(gen.get_diagnostics()["counters"].get("chunks_applied", 0), 9,
			"budget %d ms: all 9 chunks were applied exactly once" % budget)

func test_tail_budget_is_a_reserve_not_an_allowance() -> void:
	var gen := build(make_generator(64, 64.0), [make_field(3.0, Vector2(20, 20))])
	var applier = applier_of(gen)
	var estimate: float = applier._tail_estimate_ms
	applier._budgeted_window = true
	applier._budget_start_usec = Time.get_ticks_usec()
	t.check(not applier.can_spend_tail(1), "a frame that committed a chunk always defers the tail")
	# A 100 ms reserve cannot be met by an 8 ms apply budget, so the tail waits for its own frame.
	gen.tail_budget_ms = 100
	t.check(not applier.can_spend_tail(0), "a reserve larger than the budget defers the tail")
	# 0 does not disable the gate: it falls back to the measured tail cost.
	gen.tail_budget_ms = 0
	applier._budget_start_usec = Time.get_ticks_usec() - 7500
	t.check_eq(applier.can_spend_tail(0), 0.5 >= estimate,
		"tail_budget_ms = 0 needs the measured estimate (%.2f ms) to fit" % estimate)
	applier._budget_start_usec = Time.get_ticks_usec() - 7900
	t.check_eq(applier.can_spend_tail(0), 0.1 >= estimate, "same at 0.1 ms of room")
	applier._budgeted_window = false
	t.check(applier.can_spend_tail(0), "an unbudgeted window always allows the tail")

# --- 9. debug flags -----------------------------------------------------------------------

func test_debug_flags_change_only_the_logging() -> void:
	var hashes := {}
	var last: TerrainGenerator = null
	for combo in [[false, false], [true, false], [false, true], [true, true]]:
		var g := make_generator(96, 96.0, func(x: TerrainGenerator) -> void:
			x.debug_diagnostics = combo[0]
			x.debug_logging = combo[1])
		build(g, [_noisy_field(9.0, Vector2(50, 50))])
		hashes[str(combo)] = _height_hash(g)
		t.check_eq(diagnostics_of(g).warn_enabled, combo[0],
			"warn_enabled follows debug_diagnostics (headless: no editor hint) [%s]" % str(combo))
		t.check_eq(diagnostics_of(g).is_report_enabled(), combo[1],
			"the print-the-report flag follows debug_logging [%s]" % str(combo))
		t.check(g.get_diagnostics()["last_report"].begins_with("Rebuild #"),
			"the report string is produced either way [%s]" % str(combo))
		last = g
	var reference = hashes["[false, false]"]
	for key in hashes:
		t.check_eq(hashes[key], reference, "identical heights with the flags %s" % key)
	# The member is `_diagnostics`; `gen.diagnostics` does not exist, and a per-frame access to it
	# prints one SCRIPT ERROR per frame (the harness turns any script error into a failure).
	t.check(last.get("diagnostics") == null, "there is no `diagnostics` property to read by mistake")
	t.check(diagnostics_of(last) != null, "the diagnostics object is the private one")
	last.debug_diagnostics = true
	t.check_eq(diagnostics_of(last).warn_enabled, true, "toggling the flag after _ready reaches the object too")
	last.debug_logging = true
	t.check_eq(diagnostics_of(last).is_report_enabled(), true, "and so does debug_logging")

