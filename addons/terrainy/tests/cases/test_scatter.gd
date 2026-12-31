extends "res://addons/terrainy/tests/framework/test_case.gd"

## TerrainScatterNode: deterministic, mask-aligned MultiMesh placement per chunk.

const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")

func _scatter() -> TerrainScatterNode:
	var s := TerrainScatterNode.new()
	s.mesh = BoxMesh.new()
	s.density = 5.0
	return s

func test_one_multimesh_per_chunk_and_on_the_surface() -> void:
	var f := make_field(5.0, Vector2(30, 30))
	var s := _scatter()
	var gen := build(make_generator(), [f, s])
	var count := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi: MultiMeshInstance3D = chunk.scatter.get(s.get_instance_id())
		t.check(mmi != null, "chunk %s has a MultiMeshInstance3D" % chunk.key)
		if mmi:
			count += mmi.multimesh.instance_count
	var expected := 64.0 * 64.0 / 100.0 * 5.0
	t.check(count > expected * 0.5 and count <= expected * 1.05, "density respected (%d ~ %.0f)" % [count, expected])
	var placed := ScatterBuilder.collect(gen, s)
	var worst := 0.0
	for xf in placed:
		worst = maxf(worst, absf(xf.origin.y - h_at(gen, xf.origin.x, xf.origin.z)))
	t.check(worst < 0.01, "instances sit on the terrain (worst %.4f)" % worst)

func test_placement_is_deterministic_and_chunk_independent() -> void:
	var s := _scatter()
	var gen := build(make_generator(), [s])
	var a := ScatterBuilder.collect(gen, s).size()
	gen.chunk_size = 16
	gen.rebuild_now()
	t.check_eq(ScatterBuilder.collect(gen, s).size(), a, "same instances with another chunk layout")
	s.noise_seed = 42
	gen.rebuild_now()
	settle(gen)
	t.check(ScatterBuilder.collect(gen, s).size() > 0, "reseeded")

func test_masks_slope_and_holes_filter_candidates() -> void:
	var s := _scatter()
	var m := TerrainMaskRegion.new()
	m.size = Vector2(20, 20)
	m.falloff = null
	m.relative_to_owner = false
	s.masks = [m]
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(6, 100, 6)
	var gen := build(make_generator(), [hole, s])
	var placed := ScatterBuilder.collect(gen, s)
	t.check(placed.size() > 0, "some instances")
	for xf in placed:
		var p := Vector2(xf.origin.x, xf.origin.z)
		t.check(absf(p.x) <= 10.5 and absf(p.y) <= 10.5, "inside the region mask")
		t.check(not TerrainyAPI.get_hole_at(gen, Vector3(p.x, 0, p.y)), "never in a hole")

func test_scatter_edit_does_not_recompose_heights() -> void:
	var s := _scatter()
	var gen := build(make_generator(), [make_field(), s])
	var rebuilds: int = gen.get_diagnostics()["rebuild_id"]
	s.density = 1.0
	settle(gen)
	t.check_eq(gen.get_diagnostics()["rebuild_id"], rebuilds, "scatter edits only refresh instances")
	t.check(ScatterBuilder.collect(gen, s).size() < 64 * 64 / 100 * 2, "density applied")

## A rebuild must not re-place instances that are still correct: the scatter refresh was queued twice
## per rebuild (commit + dirty-all) and the placement pass - a path mask over a long polyline was
## 220 us per query - cost more than the whole compose. The gate is (image_hash, holes_hash, epoch),
## so the check here is that the instances survive and a real scatter edit still refreshes them.
func test_unchanged_chunks_keep_their_instances() -> void:
	var f := make_field(5.0, Vector2(30, 30))
	var s := _scatter()
	var gen := build(make_generator(), [f, s])
	var before := ScatterBuilder.collect(gen, s)
	t.check(before.size() > 20, "instances placed (%d)" % before.size())
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	var hash_before: int = chunk.scatter_hash
	gen.rebuild_now()
	t.check(settle(gen), "rebuild settled")
	var after := ScatterBuilder.collect(gen, s)
	t.check_eq(after.size(), before.size(), "rebuild keeps the instance count")
	t.check_eq(chunk.scatter_hash, hash_before, "the gate key did not change")
	# Same transforms, same order: nothing was re-placed with a different seed or grid mapping.
	var worst := 0.0
	for i in mini(before.size(), after.size()):
		worst = maxf(worst, before[i].origin.distance_to(after[i].origin))
	t.check(worst < 0.001, "instances are identical after the rebuild (worst %.4f m)" % worst)
	# A scatter edit must still refresh: `notify_scatter_changed` bumps the epoch and queues the node
	# for a targeted pass, so the denser setting has to show up in the instance count.
	s.density = 9.0
	gen.notify_scatter_changed(s)
	t.check(settle(gen), "settled after the scatter edit")
	var denser := ScatterBuilder.collect(gen, s)
	t.check(denser.size() > before.size(), "more instances after raising the density (%d > %d)" % [
		denser.size(), before.size()])

## Trees must not land on a surface that is not shaded yet: they are the most visible thing in the
## scene, and on grey pre-p palette ground they read as placeholder junk. The queue waits while the
## rebuild is still applying chunks or the material is pending, and drains afterwards.
func test_scatter_waits_for_the_material() -> void:
	var gen := build(make_generator())
	var applier = applier_of(gen)
	t.check(applier.scatter_gate_open(), "gate open on an idle generator")
	gen.get_state().material_dirty = true
	t.check(not applier.scatter_gate_open(), "gate closed while the material is pending")
	gen.get_state().material_dirty = false
	t.check(applier.scatter_gate_open(), "gate opens again once the material is current")

## A scatter node parented to a shape places over the whole terrain unless it says otherwise - the
## tree hierarchy is composition, not placement. `TerrainMaskOwnerShape` is how "only on the dunes"
## gets expressed, and it has to follow the shape instead of copying its numbers.
func test_owner_shape_mask_confines_instances_to_its_parent() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false))
	# A small ellipse in one corner: everything outside it must stay empty.
	var shape := TerrainFieldNode.new()
	shape.region_shape = TerrainTypes.RegionShape.ELLIPSE
	shape.region_size = Vector2(40, 40)
	shape.position = Vector3(-40, 0, -40)
	shape.profile_height = 3.0
	gen.add_child(shape)
	var trees := TerrainScatterNode.new()
	trees.mesh = BoxMesh.new()
	trees.density = 12.0
	trees.slope_max = 90.0
	trees.elevation_max = 10000.0
	trees.elevation_min = -10000.0
	var mask := TerrainMaskOwnerShape.new()
	trees.masks = [mask]
	# Global scope, so the mask is demonstrably what confines the instances here; the implicit
	# `placement_scope = LOCAL` path has its own test below.
	trees.placement_scope = TerrainTypes.Space.GLOBAL
	shape.add_child(trees)
	gen.rebuild_now()
	settle(gen)
	var inside := 0
	var outside := 0
	var centre := Vector2(-40, -40)
	for chunk in gen.get_chunk_manager().chunks.values():
		for id in chunk.scatter_transforms:
			for t in chunk.scatter_transforms[id]:
				var w: Vector2 = chunk.world_bounds.get_center() + Vector2(t.origin.x, t.origin.z)
				if w.distance_to(centre) <= 20.0:
					inside += 1
				else:
					outside += 1
	t.check(inside > 0, "instances inside the owning shape (%d)" % inside)
	t.check(outside == 0, "no instances outside the owning shape (%d)" % outside)
	# Same node, no mask: the instances go everywhere. This is the behaviour the mask exists to fix.
	trees.masks = []
	trees.placement_scope = TerrainTypes.Space.GLOBAL
	gen.rebuild_now()
	settle(gen)
	var sprawl := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		for id in chunk.scatter_transforms:
			for t in chunk.scatter_transforms[id]:
				var w: Vector2 = chunk.world_bounds.get_center() + Vector2(t.origin.x, t.origin.z)
				if w.distance_to(centre) > 25.0:
					sprawl += 1
	t.check(sprawl > 0, "without the mask the scatter spans the terrain (%d)" % sprawl)

## `space` has to mean for scatter what the enum says: LOCAL is "the feature that owns me". The demo's
## `Trees` node is a child of the `Dunes` field with `space = 0` and placed over the whole 2048 m map,
## because the planner drops SCATTER units before reading `space`.
func test_local_space_confines_instances_to_the_owning_field() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false))
	var shape := TerrainFieldNode.new()
	shape.region_shape = TerrainTypes.RegionShape.ELLIPSE
	shape.region_size = Vector2(40, 40)
	shape.position = Vector3(-40, 0, -40)
	shape.profile_height = 3.0
	gen.add_child(shape)
	var trees := TerrainScatterNode.new()
	trees.mesh = BoxMesh.new()
	trees.density = 12.0
	trees.slope_min = 0.0
	trees.slope_max = 90.0
	trees.elevation_min = -10000.0
	trees.elevation_max = 10000.0
	trees.placement_scope = TerrainTypes.Space.LOCAL
	shape.add_child(trees)
	gen.rebuild_now()
	settle(gen)
	var inside := 0
	var outside := 0
	var centre := Vector2(-40, -40)
	for chunk in gen.get_chunk_manager().chunks.values():
		for id in chunk.scatter_transforms:
			for t in chunk.scatter_transforms[id]:
				var w: Vector2 = chunk.world_bounds.get_center() + Vector2(t.origin.x, t.origin.z)
				if w.distance_to(centre) <= 20.0:
					inside += 1
				else:
					outside += 1
	t.check(inside > 0, "local space keeps instances inside the owning field (%d)" % inside)
	t.check(outside == 0, "local space drops instances outside it (%d)" % outside)
	# GLOBAL is the whole terrain.
	trees.placement_scope = TerrainTypes.Space.GLOBAL
	gen.rebuild_now()
	settle(gen)
	var sprawl := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		for id in chunk.scatter_transforms:
			for t in chunk.scatter_transforms[id]:
				var w: Vector2 = chunk.world_bounds.get_center() + Vector2(t.origin.x, t.origin.z)
				if w.distance_to(centre) > 25.0:
					sprawl += 1
	t.check(sprawl > 0, "global space places over the whole terrain (%d)" % sprawl)

	# Legacy scenes wrote the inherited `space`, which used to be inert here. An explicit
	# `space = GLOBAL` meant "no scope" and must keep meaning that.
	trees.placement_scope = TerrainTypes.Space.LOCAL
	trees.space = TerrainTypes.Space.GLOBAL
	gen.rebuild_now()
	settle(gen)
	var legacy := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		for id in chunk.scatter_transforms:
			for t in chunk.scatter_transforms[id]:
				var w: Vector2 = chunk.world_bounds.get_center() + Vector2(t.origin.x, t.origin.z)
				if w.distance_to(centre) > 25.0:
					legacy += 1
	t.check(legacy > 0, "an explicit legacy space=GLOBAL is still unscoped (%d)" % legacy)
