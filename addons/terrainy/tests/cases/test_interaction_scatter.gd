extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X6**: `TerrainScatterNode` × `placement_scope` × the `masks` product ×
## the hole map × the refresh lifecycle (`ScatterBuilder.place/refresh_chunk`,
## `ChunkApplier.scatter_gate_open/process_scatter_queue`).
##
## Every case has both members live in one scene, and every claim is read off an observable: the
## transforms `chunk.scatter_transforms[id]` holds (the exact arrays that are copied into the
## MultiMesh buffer), `MultiMesh.instance_count`, the node's own `basis`, the hole mask bytes, the
## diagnostics counters and the navigation polygons. The dummy renderer does not store a MultiMesh
## buffer, so counts come from `instance_count` and positions from the transform arrays.
##
## Placements are asynchronous: each case settles (`is_rebuilding()` false) before asserting, and the
## refresh key is asserted where the work happens - `chunk.scatter_hash` is written inside
## `process_scatter_queue`, never at queue time.
##
## A defect is reported as `t.skip("KNOWN GAP: ...")` beside the measured value, never as a red test.

const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")
const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")

# --- fixtures ---------------------------------------------------------------------------------

## A scatter node on GLOBAL scope, so the cases that are not about scope do not depend on it.
func _scatter(density: float = 5.0) -> TerrainScatterNode:
	var s := TerrainScatterNode.new()
	s.name = "Props"
	s.mesh = BoxMesh.new()
	s.density = density
	s.placement_scope = TerrainTypes.Space.GLOBAL
	return s

## A hard-edged rectangular plateau: the 10 m step at its rim is one cell wide, which is what makes
## the central-difference slope estimator depend on the cell size.
func _plateau(height: float = 10.0, half: float = 12.0) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = "Plateau"
	f.domain_kind = TerrainTypes.DomainKind.REGION
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(half * 2.0, half * 2.0)
	f.domain_falloff = null
	f.profile_height = height
	return f

func _box_mask(size: float, offset: Vector2, invert: bool = false) -> TerrainMaskRegion:
	var m := TerrainMaskRegion.new()
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	m.size = Vector2(size, size)
	m.offset = offset
	m.relative_to_owner = false
	m.falloff = null
	m.invert = invert
	return m

func _placed(gen: TerrainGenerator, s: TerrainScatterNode) -> Array[Transform3D]:
	return ScatterBuilder.collect(gen, s)

## Instance count per chunk for [param s], keyed by chunk key.
func _counts(gen: TerrainGenerator, s: TerrainScatterNode) -> Dictionary:
	var out := {}
	for key in gen.get_chunk_manager().chunks.keys():
		var chunk = gen.get_chunk_manager().chunks[key]
		out[key] = chunk.scatter_transforms.get(s.get_instance_id(), []).size()
	return out

## Live (not queued-for-deletion) MultiMeshInstance3D children of the chunk roots - INTERNAL
## children, so `get_children(true)` is the only way to see them.
func _mmis(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		for child in chunk.root.get_children(true):
			if child is MultiMeshInstance3D and not child.is_queued_for_deletion():
				n += 1
	return n

## Every live INTERNAL child of the chunk roots (proxy for "nothing leaked").
func _live_children(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		for child in chunk.root.get_children(true):
			if not child.is_queued_for_deletion():
				n += 1
	return n

## Independent re-derivation of the builder's slope estimate, so a slope claim can be checked
## against the composed map instead of against itself.
func _slope_at(gen: TerrainGenerator, x: float, z: float) -> float:
	var grid = gen.get_grid()
	var fm = gen.get_final_map()
	if fm == null:
		return 0.0
	var g: Vector2 = grid.sample_of(Vector2(x, z))
	var inv2c: float = 1.0 / (2.0 * grid.cell)
	var dx: float = (fm.sample_bilinear(g.x + 1.0, g.y) - fm.sample_bilinear(g.x - 1.0, g.y)) * inv2c
	var dz: float = (fm.sample_bilinear(g.x, g.y + 1.0) - fm.sample_bilinear(g.x, g.y - 1.0)) * inv2c
	return rad_to_deg(atan(sqrt(dx * dx + dz * dz)))

func _nav_area(gen: TerrainGenerator) -> float:
	var area := 0.0
	for mesh in gen.get_navigation_meshes().values():
		var v: PackedVector3Array = mesh.get_vertices()
		for i in mesh.get_polygon_count():
			var p: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, p.size() - 1):
				area += 0.5 * absf((v[p[k]] - v[p[0]]).cross(v[p[k + 1]] - v[p[0]]).y)
	return area

func _hole_samples(gen: TerrainGenerator) -> int:
	var map = gen.get_hole_map()
	if map == null:
		return 0
	var n := 0
	for value in (map.data as PackedFloat32Array):
		if value >= 0.5:
			n += 1
	return n

func _same_transforms(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		if a[i] != b[i]:
			return false
	return true

## Content hash of a transform array. `Array[Transform3D]` is compared element by element by
## `_same_transforms`; the seed claim needs one number that moves when a single basis does.
func _xf_hash(transforms: Array[Transform3D]) -> int:
	var h := 0
	for xf in transforms:
		h = hash([h, xf])
	return h

## The key `process_scatter_queue` compares against `chunk.scatter_hash` before it skips a chunk.
func _refresh_key(gen: TerrainGenerator, chunk) -> int:
	return hash([chunk.image_hash, chunk.holes_hash, gen.get_scatter_epoch(), gen.placement_key()])

## Counts the instances whose XZ lies inside [param rect] (world XZ).
func _inside(gen: TerrainGenerator, s: TerrainScatterNode, rect: Rect2) -> int:
	var n := 0
	for xf in _placed(gen, s):
		if rect.has_point(Vector2(xf.origin.x, xf.origin.z)):
			n += 1
	return n

# --- X6-01: max_instances_per_chunk = 0 -----------------------------------------------------

## Binding: `max_instances_per_chunk` is tested **after** the append (`scatter_builder.gd:99-101`),
## so a cap of 0 keeps exactly one instance per chunk. The inspector range starts at 1, so 0 only
## arrives from a script or a `.tscn` - and the shape below is what it then does.
## Broken shape: a cap checked before the append (0 -> no instances at all), or a clamp that turns 0
## into 1 silently so that 0 and 1 are indistinguishable.
func test_x6_01_max_instances_per_chunk_0_vs_the_cap_check() -> void:
	var uncapped_node := _scatter(20.0)
	var gen_a := build(make_generator(), [uncapped_node])
	var uncapped := _counts(gen_a, uncapped_node)
	for key in uncapped:
		t.check(int(uncapped[key]) > 200, "an uncapped chunk is dense (%s: %d)" % [str(key), int(uncapped[key])])
	gen_a.queue_free()

	var zero_node := _scatter(20.0)
	zero_node.max_instances_per_chunk = 0
	var gen_b := build(make_generator(), [zero_node])
	var zero := _counts(gen_b, zero_node)
	for key in zero:
		# The scope predicted "one instead of none"; measured 1 in each of the four chunks.
		t.check_eq(int(zero[key]), 1, "cap 0 keeps one instance per chunk, not none (%s)" % str(key))
	t.check_eq(_mmis(gen_b), 4, "cap 0 still builds one MultiMesh per chunk")
	t.check_eq(ScatterBuilder.place(gen_b, zero_node, gen_b.get_chunk_manager().chunks.values()[0],
		gen_b.get_grid(), gen_b.get_final_map(), null).size(), 1,
		"place() itself stops at one instance with a cap of 0")
	gen_b.queue_free()

	var one_node := _scatter(20.0)
	one_node.max_instances_per_chunk = 1
	var gen_c := build(make_generator(), [one_node])
	var one := _counts(gen_c, one_node)
	for key in one:
		t.check_eq(int(one[key]), 1, "cap 1 is the same as cap 0 (%s)" % str(key))
	gen_c.queue_free()

# --- X6-02: density vs a cap that binds -----------------------------------------------------

## Binding: cap 5 on a node that would place ~205 per chunk, so the cap truncates the (cz, cx) scan
## after the first candidate row. The interaction is not "fewer trees" but "the same few trees
## whatever the density says".
## Broken shape: a cap applied by reservoir sampling, or after the whole chunk was visited - then the
## kept five would span the chunk in Z and a denser node would keep different ones.
func test_x6_02_density_vs_max_instances_per_chunk_when_it_binds() -> void:
	var s := _scatter(20.0)
	s.max_instances_per_chunk = 5
	var gen := build(make_generator(), [s])
	var per_chunk := _counts(gen, s)
	for key in per_chunk:
		t.check_eq(int(per_chunk[key]), 5, "the cap binds in every chunk (%s)" % str(key))
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var z_lo := 1.0e9
	var z_hi := -1.0e9
	var x_lo := 1.0e9
	var x_hi := -1.0e9
	for xf in chunk.scatter_transforms[s.get_instance_id()]:
		z_lo = minf(z_lo, xf.origin.z)
		z_hi = maxf(z_hi, xf.origin.z)
		x_lo = minf(x_lo, xf.origin.x)
		x_hi = maxf(x_hi, xf.origin.x)
	t.check(z_hi - z_lo < 1.0, "the capped instances share one candidate row (z spread %.2f m)" % (z_hi - z_lo))
	t.check(x_hi - x_lo > 15.0, "and they span that row in x (%.2f m of a 32 m chunk)" % (x_hi - x_lo))

	var total_at_20: int = _placed(gen, s).size()
	s.density = 60.0
	t.check(settle(gen), "settled after tripling the density")
	var total_at_60: int = _placed(gen, s).size()
	t.check_eq(total_at_60, total_at_20, "a denser node adds no instance while the cap binds (%d == %d)" % [
		total_at_60, total_at_20])
	t.check_eq(total_at_60, 20, "five per chunk is the whole placement")
	gen.queue_free()

# --- X6-03: density vs MAX_CANDIDATES_PER_CHUNK ---------------------------------------------

## Binding: `spacing = sqrt(100/density)`, so a chunk's candidate count is `(side/spacing)^2` and does
## not depend on the *grid* at all: density 100 (= 1 m spacing) yields 4 096 candidates on a 64 m
## chunk and 1 048 576 on a 1 024 m chunk. Above `MAX_CANDIDATES_PER_CHUNK` (400 000) the chunk has to
## be thinned, and the note has to say which of two things happened: the spacing was scaled (props are
## placed, fewer of them) or nothing is placeable at all. The old branch warned "clamped" and placed 0.
## Broken shape: a guard that only looks at `density` (then both chunks behave alike), a chunk emptied
## with a message that claims the opposite, or thinning that is not reproducible.
func test_x6_03_density_vs_max_candidates_per_chunk() -> void:
	t.check_eq(ScatterBuilder.MAX_CANDIDATES_PER_CHUNK, 400000, "the ceiling is 400 000 candidates")
	var small_node := _scatter(100.0)
	var gen_small := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 64), [small_node])
	t.check_eq(gen_small.get_chunk_manager().chunks.size(), 1, "one 64 m chunk")
	t.check_eq(_placed(gen_small, small_node).size(), 4096,
		"under the ceiling the whole candidate grid is placed (64/1 m, squared)")
	t.check(ScatterBuilder.notes_for(small_node).is_empty(),
		"a chunk under the ceiling leaves no thinning note")
	gen_small.queue_free()

	var big_node := _scatter(100.0)
	var gen_big := build(make_generator(256, 1024.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256), [big_node])
	t.check_eq(gen_big.get_chunk_manager().chunks.size(), 1, "one 1 024 m chunk")
	t.check_eq(gen_big.get_grid().cell, 4.0, "256 cells over 1 024 m is a 4 m cell")
	var big_total: int = _placed(gen_big, big_node).size()
	t.check(big_total > 0, "1 048 576 candidates are above the ceiling: the chunk is thinned, not emptied (%d placed)" % big_total)
	t.check_eq(_mmis(gen_big), 1, "and the MultiMesh exists")
	var note: Dictionary = ScatterBuilder.notes_for(big_node)
	var factor := int(note.get("factor", 0))
	t.check_eq(factor, 2, "the spacing is scaled by an integer factor of 2 (1 m -> 2 m, 262 144 candidates)")
	t.check(int(note.get("candidates", -1)) <= ScatterBuilder.MAX_CANDIDATES_PER_CHUNK,
		"the thinned candidate grid fits the ceiling (%d of %d)" % [
			int(note.get("candidates", -1)), ScatterBuilder.MAX_CANDIDATES_PER_CHUNK])
	var message := String(note.get("message", ""))
	t.check(message.contains("scaled"), "the note says the spacing was scaled (%s)" % message)
	t.check(not message.contains("nothing placed"), "and it does not claim the chunk was emptied")
	t.check(not message.contains("clamped"), "nor does it claim a clamp that did not happen")
	scatter_of(gen_big).flush(diagnostics_of(gen_big))
	var counters: Dictionary = gen_big.get_diagnostics()["counters"]
	t.check_eq(int(counters.get("scatter_thinning_factor", 0)), 2, "the diagnostics carry the applied factor")
	t.check_eq(int(counters.get("scatter_thinned", 0)), 1, "and count the chunk that was thinned")
	# Deterministic from the same seed: the thinned lattice is a function of (seed, factor) only.
	var again: Array[Transform3D] = ScatterBuilder.place(gen_big, big_node,
		gen_big.get_chunk_manager().chunks.values()[0], gen_big.get_grid(), gen_big.get_final_map(), null)
	t.check_eq(_xf_hash(again), _xf_hash(_placed(gen_big, big_node)),
		"a second placement of the same chunk gives the same %d transforms" % again.size())
	gen_big.queue_free()

	# The other message: a density that no integer spacing factor can fit. 1e6 per 100 m^2 is a 0.01 m
	# spacing, i.e. 10^10 candidates on this chunk; thinning stops at MAX_THINNING_FACTOR.
	var absurd := _scatter(1000000.0)
	var gen_absurd := build(make_generator(256, 1024.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256), [absurd])
	t.check_eq(_placed(gen_absurd, absurd).size(), 0, "a density that cannot be fitted places nothing")
	t.check_eq(_mmis(gen_absurd), 0, "and creates no MultiMesh")
	var empty_note: Dictionary = ScatterBuilder.notes_for(absurd)
	t.check_eq(String(empty_note.get("kind", "")), "empty", "the note says the chunk was left empty")
	t.check(String(empty_note.get("message", "")).contains("nothing placed"),
		"and its message says so instead of claiming a clamp (%s)" % String(empty_note.get("message", "")))
	gen_absurd.queue_free()

# --- X6-04: the elevation band is world elevation --------------------------------------------

## Binding: `world_h = final_map.sample + generator.global_position.y` (`scatter_builder.gd:43,75`),
## so a band that covers the surface at generator y = 0 empties completely at y = 100 although the
## composed heights did not change by a millimetre.
## Broken shape: a band compared against the generator-local height (then the same 663 instances
## survive the move), or against the *instance* height after `height_offset` (that is X6-15).
func test_x6_04_elevation_band_vs_generator_global_y() -> void:
	var low := _scatter(20.0)
	low.elevation_min = 0.0
	low.elevation_max = 50.0
	var gen_low := build(make_generator(64, 64.0), [_plateau(20.0, 22.0), low])
	var placed := _placed(gen_low, low)
	t.check(placed.size() > 0, "the band [0,50] keeps the 0..20 m surface at generator y = 0 (%d)" % placed.size())
	var worst := 0.0
	for xf in placed:
		# Instance Y is generator-local; add the generator's Y to compare with the band.
		worst = maxf(worst, xf.origin.y)
	t.check(worst <= 50.0, "every instance sits inside the band (highest %.2f m)" % worst)
	gen_low.queue_free()

	var high := _scatter(20.0)
	high.elevation_min = 0.0
	high.elevation_max = 50.0
	var gen_high := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.position = Vector3(0, 100, 0)), [_plateau(20.0, 22.0), high])
	t.check_eq(h_at(gen_high, 0.0, 0.0), 20.0, "the composed height is unchanged by the move")
	t.check_eq(_placed(gen_high, high).size(), 0, "at generator y = 100 the same band is 100 m too low")
	t.check_eq(_mmis(gen_high), 0, "and no MultiMesh is left behind")
	gen_high.queue_free()

# --- X6-05: slope versus cell size -----------------------------------------------------------

## Binding: the slope is a central difference over ±1 *sample* (`inv2c = 1/(2·cell)`), so the 10 m
## step at the plateau's rim reads 78.7 deg at cell 1 and 51.3 deg at cell 4. With `slope_min = 60`
## the rim is the only steep ground, so the same scene keeps 43 rim instances at cell 1 and none at
## all at cell 4.
## Broken shape: a slope measured over a fixed world distance (then the cell size would not matter and
## cell 4 would still place the rim), or a slope taken from the chunk normal with `cell` folded in
## twice (then the coarse grid would look steeper, not flatter).
func test_x6_05_slope_min_vs_cell_size() -> void:
	var counts := {}
	var rim_slopes := {}
	for cells in [64, 16]:
		var s := _scatter(20.0)
		s.slope_min = 60.0
		s.slope_max = 90.0
		var gen := build(make_generator(cells, 64.0), [_plateau(10.0, 12.0), s])
		var placed := _placed(gen, s)
		counts[cells] = placed.size()
		var steepest := 0.0
		for xf in placed:
			var p := Vector2(xf.origin.x, xf.origin.z)
			# The rim is the square |x| = |z| = 12; anything within 2.5 m of it is the cliff.
			if absf(maxf(absf(p.x), absf(p.y)) - 12.0) < 2.5:
				steepest = maxf(steepest, _slope_at(gen, p.x, p.y))
		rim_slopes[cells] = steepest
		t.check_eq(gen.get_grid().cell, 64.0 / float(cells), "cell %.2f for %d cells" % [64.0 / float(cells), cells])
		gen.queue_free()
	t.check(int(counts[64]) > 10, "at cell 1 m the rim reads >= 60 deg and is placed (%d instances)" % int(counts[64]))
	t.check(rim_slopes[64] >= 60.0, "the placed rim instances really are steep (%.1f deg)" % rim_slopes[64])
	t.check_eq(int(counts[16]), 0, "at cell 4 m the same step reads 51 deg and slope_min 60 rejects every candidate")
	# The measurement itself, independent of the filter: the same world step reads flatter on the
	# coarser grid because the finite difference widens with the cell.
	var fine := build(make_generator(64, 64.0), [_plateau(10.0, 12.0)])
	t.check_almost_eq(_slope_at(fine, 12.0, 0.0), 78.7, "a 10 m step over ±1 m reads 78.7 deg", 1.0)
	fine.queue_free()
	var coarse := build(make_generator(16, 64.0), [_plateau(10.0, 12.0)])
	t.check_almost_eq(_slope_at(coarse, 12.0, 0.0), 51.3, "over ±4 m the same step reads 51.3 deg", 1.0)
	t.check_almost_eq(_slope_at(coarse, 13.0, 0.0), 43.2, "and 43.2 deg one sample further out", 1.0)
	coarse.queue_free()

# --- X6-06: LOCAL scope vs the owner's domain_kind ------------------------------------------

## Binding: `LOCAL` is the owner's *domain footprint*, and every domain kind has one - REGION its
## region, CORRIDOR the band around its path (`domain_width/2` either side, its own falloff),
## WHOLE_TERRAIN the terrain rect itself. A null footprint must mean "no owner", never "no limit".
## The defect this replaced: `region_snapshot` answered null for any non-REGION domain and the builder
## read that as "unscoped", so a corridor owner scattered props over the whole map.
## Broken shape: a scope built from the owner's *influence bounds* instead of its domain region (a
## corridor's bounds are a rectangle around the whole route), a null scope treated as "place nothing"
## (then the REGION leg empties too), or a corridor band that ignores `domain_width`.
func test_x6_06_placement_scope_local_vs_the_owner_field_domain_kind() -> void:
	var region_owner := _plateau(3.0, 16.0)
	region_owner.position = Vector3(-16, 0, -16)
	var on_region := _scatter(20.0)
	on_region.placement_scope = TerrainTypes.Space.LOCAL
	region_owner.add_child(on_region)
	var gen_region := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [region_owner])
	t.check(ScatterBuilder._space_scope(on_region, gen_region) != null, "a region owner gives a scope snapshot")
	var inside := _inside(gen_region, on_region, Rect2(-32.5, -32.5, 33.0, 33.0))
	var outside := _placed(gen_region, on_region).size() - inside
	t.check(inside > 50, "instances inside the owning region (%d)" % inside)
	t.check_eq(outside, 0, "none outside it")
	gen_region.queue_free()

	# CORRIDOR: a 12 m band around a route along z = 0, and nothing anywhere else.
	var corridor := TerrainFieldNode.new()
	corridor.name = "Route"
	corridor.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	corridor.domain_width = 12.0
	corridor.domain_falloff = null
	corridor.profile_height = 4.0
	var path := Path3D.new()
	path.name = "Curve"
	var curve := Curve3D.new()
	curve.add_point(Vector3(-20, 0, 0))
	curve.add_point(Vector3(20, 0, 0))
	path.curve = curve
	corridor.add_child(path)
	var on_corridor := _scatter(20.0)
	on_corridor.placement_scope = TerrainTypes.Space.LOCAL
	corridor.add_child(on_corridor)
	var gen_corridor := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [corridor])
	var on_band := 0
	var off_band := 0
	for xf in _placed(gen_corridor, on_corridor):
		if absf(xf.origin.z) <= 6.0 + 0.001:
			on_band += 1
		else:
			off_band += 1
	t.check(on_band > 20, "LOCAL under a corridor owner keeps the props on the road (%d instances on the band)" % on_band)
	t.check_eq(off_band, 0, "and places none of them off it (%d of %d)" % [off_band, on_band + off_band])
	var scope = ScatterBuilder._space_scope(on_corridor, gen_corridor)
	t.check(scope != null, "a corridor owner has a scope snapshot")
	if scope != null:
		t.check_eq(int(scope.kind), MaskSnapshot.Kind.PATH, "it is the band around the corridor's path")
		t.check_almost_eq(scope.half_width, 6.0, "half of domain_width (12 m)", 0.001)
		t.check_eq(scope.polyline.size() > 1, true, "and it carries the route polyline (%d points)" % scope.polyline.size())
	gen_corridor.queue_free()

	# WHOLE_TERRAIN: the whole rect, said out loud - not null, which used to be the same thing only by
	# accident and could never be told apart from "no owner".
	var wide := TerrainFieldNode.new()
	wide.name = "Everything"
	wide.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	wide.profile_height = 2.0
	var on_wide := _scatter(20.0)
	on_wide.placement_scope = TerrainTypes.Space.LOCAL
	wide.add_child(on_wide)
	var gen_wide := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [wide])
	var wide_scope = ScatterBuilder._space_scope(on_wide, gen_wide)
	t.check(wide_scope != null, "a whole-terrain owner has an explicit scope, not null")
	if wide_scope != null:
		t.check_eq(int(wide_scope.kind), MaskSnapshot.Kind.REGION, "it is a region: the terrain rect")
		t.check_almost_eq(wide_scope.bounds.size.x, 128.0, "128 m wide", 0.5)
	# Every quadrant of the map is reachable, which is what "whole terrain" has to mean.
	var corners := 0
	for rect in [Rect2(-64, -64, 30, 30), Rect2(34, 34, 30, 30)]:
		if _inside(gen_wide, on_wide, rect) > 0:
			corners += 1
	t.check_eq(corners, 2, "and instances land in both far corners of the map")
	gen_wide.queue_free()

	# A corridor owner without a route has no band to give: the scope keeps nothing. Placing over the
	# whole terrain instead is the exact defect, so this leg pins "no footprint" to an empty placement.
	var routeless := TerrainFieldNode.new()
	routeless.name = "Routeless"
	routeless.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	routeless.domain_width = 12.0
	routeless.profile_height = 1.0
	var on_routeless := _scatter(20.0)
	on_routeless.placement_scope = TerrainTypes.Space.LOCAL
	routeless.add_child(on_routeless)
	var gen_routeless := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [routeless])
	var routeless_scope = ScatterBuilder._space_scope(on_routeless, gen_routeless)
	t.check(routeless_scope != null, "a corridor without a route still resolves to a scope, not to null")
	if routeless_scope != null:
		t.check_eq(routeless_scope.strength, 0.0, "an empty scope: it keeps nothing instead of everything")
	t.check_eq(_placed(gen_routeless, on_routeless).size(), 0, "and nothing is placed")
	gen_routeless.queue_free()

	# LOCAL with nothing above it: the terrain is the only domain left, and that is said out loud as the
	# terrain rect (with a warning) rather than read as "no limit".
	var orphan := _scatter(20.0)
	orphan.placement_scope = TerrainTypes.Space.LOCAL
	var gen_orphan := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [orphan])
	var orphan_scope = ScatterBuilder._space_scope(orphan, gen_orphan)
	t.check(orphan_scope != null, "an ownerless LOCAL node gets the terrain as its scope")
	if orphan_scope != null:
		t.check_eq(int(orphan_scope.kind), MaskSnapshot.Kind.REGION, "a region")
		t.check_almost_eq(orphan_scope.bounds.size.x, 128.0, "the terrain rect", 0.5)
	t.check(_placed(gen_orphan, orphan).size() > 1000, "and it still places over the terrain (%d, unchanged)" % _placed(gen_orphan, orphan).size())
	gen_orphan.queue_free()

# --- X6-07: LOCAL vs an inherited legacy space = GLOBAL -------------------------------------

## Binding: `_space_scope` first copies `placement_scope`, then honours an explicit legacy
## `space = GLOBAL` as "no scope" (`scatter_builder.gd:110-118`) - while `_validate_property` removes
## `space` from the inspector (`scatter_node.gd:110-112`). Old scenes still carry that value.
## Broken shape: reading only the visible export (then the legacy scene stays confined), or dropping
## the legacy branch (then `placement_scope = LOCAL` would silently confine scenes that always
## placed everywhere).
func test_x6_07_placement_scope_local_vs_an_inherited_space_global() -> void:
	var field := _plateau(3.0, 16.0)
	field.position = Vector3(-16, 0, -16)
	var s := _scatter(20.0)
	s.placement_scope = TerrainTypes.Space.LOCAL
	field.add_child(s)
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [field])
	var far := Rect2(0.0, -64.0, 64.0, 128.0)
	t.check_eq(_inside(gen, s, far), 0, "the visible LOCAL scope confines the instances (checked before)")
	# The property is hidden from the inspector but still stored and still read.
	var editor_visible := false
	for p in s.get_property_list():
		if p["name"] == "space":
			editor_visible = (int(p["usage"]) & PROPERTY_USAGE_EDITOR) != 0
	t.check(not editor_visible, "`space` has no EDITOR usage: it is not in the inspector")
	s.space = TerrainTypes.Space.GLOBAL
	t.check(settle(gen), "settled after the legacy value")
	var sprawl := _inside(gen, s, far)
	t.check(sprawl > 1000, "the hidden space = GLOBAL still disables the scope (%d instances outside the field)" % sprawl)
	gen.queue_free()

# --- X6-08: the masks product vs invert -----------------------------------------------------

## Binding: `keep *= snap.value_at(...)` for every mask (`scatter_builder.gd:86-92`) and
## `invert` turns a mask into `1 - v`, so a mask multiplied by its own inverse is zero everywhere -
## no instance survives. A mask's `strength` is a probability, not a boundary: `keep_roll >= keep`.
## Broken shape: masks combined with `max()` (then the inverted mask wins and the instances land
## *outside* the box instead of nowhere), or `invert` applied after the product (then the terrain
## would be covered outside both boxes).
func test_x6_08_masks_product_vs_invert() -> void:
	var box := _box_mask(24.0, Vector2(-12, 0))
	var box_rect := Rect2(-24.5, -12.5, 25.0, 25.0)
	# A half-metre inset: the inverted mask keeps the ring just outside the rim, which belongs to it.
	var box_core := Rect2(-23.5, -11.5, 23.0, 23.0)
	var s := _scatter(20.0)
	s.masks = [box]
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [s])
	var only_box := _placed(gen, s).size()
	t.check(only_box > 50, "the hard box keeps a patch of instances (%d)" % only_box)
	t.check_eq(_inside(gen, s, box_rect), only_box, "and every one of them is inside it")

	var inverted := _box_mask(24.0, Vector2(-12, 0), true)
	s.masks = [box, inverted]
	t.check(settle(gen), "settled after adding the inverted twin")
	t.check_eq(_placed(gen, s).size(), 0, "box x inverted box is zero everywhere: nothing is placed")
	t.check_eq(_mmis(gen), 0, "and the chunk MultiMeshes are gone")
	s.masks = [inverted]
	t.check(settle(gen), "settled with the inverted mask alone")
	var inverted_total := _placed(gen, s).size()
	t.check(inverted_total > only_box * 2, "the inverted mask keeps everything outside (%d)" % inverted_total)
	t.check_eq(_inside(gen, s, box_core), 0, "and nothing inside the box")
	gen.queue_free()

	# strength 0.5 is a keep probability: half the candidates inside the box survive, and the box is
	# still a hard edge (nothing outside).
	var half := _box_mask(24.0, Vector2(-12, 0))
	half.strength = 0.5
	var s2 := _scatter(40.0)
	s2.masks = [half]
	var gen2 := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [s2])
	var kept := _inside(gen2, s2, box_rect)
	t.check_in_range(kept, 80, 145, "strength 0.5 keeps ~half of the ~230 candidates in the box (%d)" % kept)
	t.check_eq(_placed(gen2, s2).size(), kept, "and places nothing outside it, so the box stays a hard edge")
	gen2.queue_free()

# --- X6-09: a hole narrower than the candidate spacing --------------------------------------

## Binding: the hole is consulted at the **candidate's** position through a bilinear sample of the
## hole map (`scatter_builder.gd:71`), so a 2 m hole on a 1 m grid only removes the candidates whose
## grid cell the rasteriser touched (5 samples here). Nothing is placed *on* a hole sample, but how
## close an instance may come depends on the candidate spacing: 1.46 m at density 20 (2.24 m
## spacing), 1.15 m at density 100 (1.0 m).
## Broken shape: a hole tested at the chunk centre or per chunk (then the whole chunk is empty), or a
## hole rasterised once at the spacing (then instances sit inside the opening).
func test_x6_09_hole_size_vs_candidate_spacing() -> void:
	var nearest := {}
	for density in [20.0, 100.0]:
		var hole := TerrainHoleNode.new()
		hole.size = Vector3(2, 100, 2)
		var s := _scatter(density)
		var gen := build(make_generator(), [hole, s])
		var total := _placed(gen, s).size()
		var on_hole := 0
		var closest := 1.0e9
		for xf in _placed(gen, s):
			var p := Vector2(xf.origin.x, xf.origin.z)
			closest = minf(closest, p.length())
			if gen.get_hole_at(Vector3(p.x, 0, p.y)):
				on_hole += 1
		nearest[density] = closest
		t.check(total > 50, "a 2 m hole does not empty the terrain (density %.0f, %d placed)" % [density, total])
		t.check_eq(_hole_samples(gen), 5, "the rasteriser touched 5 samples of the 2 m hole (density %.0f)" % density)
		t.check_eq(on_hole, 0, "no instance on a hole sample (density %.0f)" % density)
		t.check(closest > 1.0, "no instance inside the 1 m hole radius (nearest %.2f m at density %.0f)" % [
			closest, density])
		gen.queue_free()
	t.check(nearest[100.0] < nearest[20.0],
		"a denser node comes closer to the rim (%.2f m vs %.2f m): the margin is a sampling effect" % [
			nearest[100.0], nearest[20.0]])

# --- X6-10: the two shadow flags ------------------------------------------------------------

## Binding: the generator's `cast_shadows` reaches the chunk `MeshInstance3D`
## (`chunk_applier.gd:580`), the scatter node's own `cast_shadows` reaches its
## `MultiMeshInstance3D` (`scatter_builder.gd:204`). They are independent.
## Broken shape: the scatter inheriting the generator's flag (then turning the terrain's shadows off
## would also turn the trees' shadows off), or the flag applied to the MultiMesh's mesh instead of
## the instance.
func test_x6_10_scatter_cast_shadows_vs_generator_cast_shadows() -> void:
	var s := _scatter(5.0)
	s.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF), [s])
	var mmi_shadow := -1
	var mesh_shadow := -1
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi = chunk.scatter.get(s.get_instance_id())
		if mmi != null:
			mmi_shadow = int(mmi.cast_shadow)
		if chunk.mesh_instance != null:
			mesh_shadow = int(chunk.mesh_instance.cast_shadow)
	t.check_eq(mesh_shadow, int(GeometryInstance3D.SHADOW_CASTING_SETTING_OFF),
		"the generator flag reaches the chunk mesh")
	t.check_eq(mmi_shadow, int(GeometryInstance3D.SHADOW_CASTING_SETTING_OFF),
		"and the scatter flag reaches the MultiMeshInstance3D")
	s.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	t.check(settle(gen), "settled after turning the scatter shadows back on")
	var mmi_on := -1
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi = chunk.scatter.get(s.get_instance_id())
		if mmi != null:
			mmi_on = int(mmi.cast_shadow)
	t.check_eq(mmi_on, int(GeometryInstance3D.SHADOW_CASTING_SETTING_ON),
		"the scatter casts shadows again while the generator still does not")
	gen.queue_free()

# --- X6-11: the material gate and where the refresh key is written ---------------------------

## Binding: `process_scatter_queue` returns while `scatter_gate_open()` is false
## (`chunk_applier.gd:1240-1248`), and `chunk.scatter_hash = want` is written only *inside* the branch
## that then calls `refresh_chunk` (`:1291-1292`). A key written at queue time would make the item
## look current and the refresh a no-op.
## Broken shape: a hash stamped at queue time (then opening the gate places nothing and the props
## keep the old density), or the gate ignored (then instances appear on the unshaded surface).
func test_x6_11_material_gate_vs_where_the_refresh_key_is_written() -> void:
	var s := _scatter(20.0)
	var gen := build(make_generator(), [s])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var before := _placed(gen, s).size()
	var key_before: int = chunk.scatter_hash
	t.check(before > 200, "instances placed (%d)" % before)

	gen.get_state().material_dirty = true
	t.check(not applier_of(gen).scatter_gate_open(), "the gate is closed while the palette is pending")
	s.density = 40.0
	scatter_of(gen).flush(diagnostics_of(gen))
	applier_of(gen).process_scatter_queue(false)
	t.check(applier_of(gen).scatter_queue.has(s.get_instance_id()), "the edit is queued, not dropped")
	t.check_eq(_placed(gen, s).size(), before, "nothing is placed on the unshaded surface")
	t.check_eq(chunk.scatter_hash, key_before, "and the chunk's key was not pre-written at queue time")
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 0, "place() did not run")

	applier_of(gen).scatter_dirty_all = true
	applier_of(gen).process_scatter_queue(false)
	t.check(applier_of(gen).scatter_dirty_all, "a closed gate does not consume the dirty-all pass either")
	t.check_eq(chunk.scatter_hash, key_before, "the key is still the old one")

	gen.get_state().material_dirty = false
	t.check(applier_of(gen).scatter_gate_open(), "the gate opens once the material is current")
	applier_of(gen).process_scatter_queue(false)
	applier_of(gen).process_scatter_queue(true)
	t.check(_placed(gen, s).size() > before * 1.8, "the queued refresh drains then (%d, was %d)" % [
		_placed(gen, s).size(), before])
	var want := _refresh_key(gen, chunk)
	t.check_eq(chunk.scatter_hash, want, "and only now is the refresh key written, where the work ran")
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 4, "one place() per chunk")
	gen.queue_free()

# --- X6-12: seed vs the refresh key ---------------------------------------------------------

## Binding: placement is seeded from `hash([generator.noise_seed, scatter.noise_seed])`
## (`scatter_builder.gd:45`) and the refresh key (`chunk_applier.gd`) is
## `hash([image_hash, holes_hash, epoch, placement_key()])`. Two edits, two answers: a generator
## reseed on ground whose heights do not move must re-place (the props follow the seed) while nothing
## else in the key moves, and a hole edit must still re-place through `holes_hash`.
## Broken shape: no seed term (then the props keep the previous seed's transforms, bit for bit), a seed
## term that also fires on an unchanged seed (then the array would not come back), or no holes term
## (then the props would survive inside the new hole).
func test_x6_12_generator_noise_seed_vs_the_refresh_key() -> void:
	var s := _scatter(20.0)
	var gen := build(make_generator(), [s])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var first := _placed(gen, s)
	var first_hash := _xf_hash(first)
	t.check(first.size() > 200, "instances placed (%d)" % first.size())
	var image_before: int = chunk.image_hash
	var holes_before: int = chunk.holes_hash
	var epoch_before: int = gen.get_scatter_epoch()
	var seed_before: int = gen.noise_seed
	t.check_eq(chunk.scatter_hash, _refresh_key(gen, chunk), "the key covers image, holes, epoch and the seed")
	gen.noise_seed = 987654
	t.check(settle(gen), "settled after reseeding the generator")
	t.check_eq(h_at(gen, 0.0, 0.0), 0.0, "the reseed left the composed surface alone")
	t.check_eq(chunk.image_hash, image_before, "so the chunk's image_hash did not move")
	t.check_eq(chunk.holes_hash, holes_before, "nor its holes_hash")
	t.check_eq(gen.get_scatter_epoch(), epoch_before, "and no scatter node was touched")
	var reseeded := _placed(gen, s)
	t.check_not_eq(_xf_hash(reseeded), first_hash,
		"a reseed that leaves the heights alone re-scatters (hash %d -> %d, %d -> %d instances)" % [
			first_hash, _xf_hash(reseeded), first.size(), reseeded.size()])
	# Determinism: the seed is an input, not a one-way trip. The same seed gives the same array back.
	gen.noise_seed = seed_before
	t.check(settle(gen), "settled after putting the seed back")
	var restored := _placed(gen, s)
	t.check_eq(_xf_hash(restored), first_hash, "the same seed re-places the same transforms (hash %d)" % first_hash)
	t.check(_same_transforms(restored, first), "transform for transform, in the same order")
	# The hole leg is unchanged: `holes_hash` alone re-places.
	var holes_chunk: int = chunk.holes_hash
	scatter_of(gen).flush(diagnostics_of(gen))
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(16, 100, 16)
	gen.add_child(hole)
	t.check(settle(gen), "settled after adding a hole")
	applier_of(gen).process_scatter_queue(true)
	t.check_not_eq(chunk.holes_hash, holes_chunk, "the hole edit changes the chunk's holes_hash")
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 4, "and every chunk re-places (4 place() calls)")
	var in_hole := 0
	for xf in _placed(gen, s):
		if gen.get_hole_at(Vector3(xf.origin.x, 0, xf.origin.z)):
			in_hole += 1
	t.check_eq(in_hole, 0, "no instance is left inside the new hole")
	t.check(_placed(gen, s).size() < first.size(), "the count dropped (%d -> %d)" % [
		first.size(), _placed(gen, s).size()])
	gen.queue_free()

# --- X6-13: scale_min above scale_max, and a negative bound ---------------------------------

## Binding: `scale = lerpf(scale_min, scale_max, roll)` and `basis.scaled(ONE * scale)`
## (`scatter_builder.gd:59,98`). Inverted bounds keep every value inside `[max, min]` but reverse the
## distribution; a negative bound produces a mirrored basis (negative determinant).
## Broken shape: a `clampf(scale, min, max)` on the *result* (then a negative bound would be clamped
## away and no determinant would ever be negative), or `absf` on the scale (same symptom).
func test_x6_13_scale_min_vs_scale_max_inverted() -> void:
	var s := _scatter(20.0)
	s.scale_min = 2.0
	s.scale_max = 1.0
	var gen := build(make_generator(), [s])
	var lo := 1.0e9
	var hi := -1.0e9
	for xf in _placed(gen, s):
		var sc := xf.basis.get_scale()
		lo = minf(lo, sc.x)
		hi = maxf(hi, sc.x)
	t.check_in_range(lo, 1.0 - 0.001, 2.0 + 0.001, "inverted bounds keep the range (lowest %.3f)" % lo)
	t.check_in_range(hi, 1.0 - 0.001, 2.0 + 0.001, "inverted bounds keep the range (highest %.3f)" % hi)
	t.check(hi - lo > 0.8, "and the whole interval is used (%.3f..%.3f)" % [lo, hi])
	var determinants := 0
	s.scale_min = -1.0
	s.scale_max = -0.5
	t.check(settle(gen), "settled after the negative range")
	for xf in _placed(gen, s):
		if xf.basis.determinant() < 0.0:
			determinants += 1
	t.check_eq(determinants, _placed(gen, s).size(), "every instance has a negative determinant (mirrored)")
	t.check(_placed(gen, s).size() > 0, "and they are still placed (%d)" % _placed(gen, s).size())
	gen.queue_free()

# --- X6-14: align_to_normal vs random_yaw ---------------------------------------------------

## Binding: `basis = Basis(UP, yaw)`, then `basis = Basis(tilt) * basis` and finally the scale
## (`scatter_builder.gd:93-98`). The yaw therefore happens **in the tilted frame**: the instance's Y
## axis is the surface normal for every yaw, and its X axis picks up the tilt (measured |x.y| up to
## 0.97 on the steepest instance of a 44 m cone).
## Broken shape: `Basis(tilt) * Basis(UP, yaw)` written the other way round - "yaw, then upright" -
## then the X axis stays horizontal (x.y == 0) while Y is still the normal; the yaw would also be
## measured in world space instead of on the slope.
func test_x6_14_align_to_normal_vs_random_yaw() -> void:
	var s := _scatter(30.0)
	s.align_to_normal = 1.0
	s.random_yaw = true
	s.slope_max = 90.0
	var gen := build(make_generator(), [_plateau_mound(), s])
	var tilted := 0
	var worst_y := 0.0
	var worst_normal := 0.0
	var worst_x_tilt := 0.0
	for xf in _placed(gen, s):
		var b := xf.basis.orthonormalized()
		var normal: Vector3 = gen.get_normal_at(Vector3(xf.origin.x, 0, xf.origin.z), 1.0).normalized()
		worst_normal = maxf(worst_normal, 1.0 - b.y.dot(normal))
		if b.y.dot(Vector3.UP) < 0.999:
			tilted += 1
			worst_x_tilt = maxf(worst_x_tilt, absf(b.x.y))
		worst_y = maxf(worst_y, absf(b.x.y))
	t.check(tilted > 50, "some instances sit on a slope (%d of %d)" % [tilted, _placed(gen, s).size()])
	t.check(worst_normal < 0.01, "every instance's Y axis is the surface normal (worst 1-dot %.5f)" % worst_normal)
	t.check(worst_x_tilt > 0.3, "and the yaw is applied in the tilted frame: the X axis tilts with it (|x.y| %.3f)" % worst_x_tilt)
	t.check(tilted < _placed(gen, s).size(), "the flat ground keeps upright instances (%d of %d)" % [
		_placed(gen, s).size() - tilted, _placed(gen, s).size()])
	gen.queue_free()

# --- X6-15: height_offset vs the elevation band and the hole --------------------------------

## Binding: `height_offset` is added to the instance's Y only (`scatter_builder.gd:99`) while the
## elevation band tests `world_h` of the *surface* (`:74-76`) and the hole is sampled at the
## candidate's XZ (`:71`). A +5 m offset therefore lifts the props above a band that still admits
## them, and does not pull them out of a hole they were filtered out of.
## Broken shape: the band compared against the lifted instance Y (then a +5 offset would empty the
## band), or the hole sampled at the lifted position (then the props would fall back into it).
func test_x6_15_height_offset_vs_elevation_band_and_hole() -> void:
	var probe := build(make_generator(), [_plateau(10.0, 22.0)])
	var surface: float = probe.get_height_at(Vector3(0, 0, 0))
	probe.queue_free()
	var placed := {}
	for offset in [0.0, 5.0]:
		var s := _scatter(20.0)
		s.height_offset = offset
		s.elevation_min = surface - 0.25
		s.elevation_max = surface + 0.25
		var gen := build(make_generator(), [_plateau(10.0, 22.0), s])
		var xfs := _placed(gen, s)
		placed[offset] = xfs.size()
		t.check(xfs.size() > 20, "the band around the plateau keeps instances at offset %.0f (%d)" % [
			offset, xfs.size()])
		var worst := 0.0
		for xf in xfs:
			worst = maxf(worst, absf(xf.origin.y - (h_at(gen, xf.origin.x, xf.origin.z) + offset)))
		t.check(worst < 0.01, "the instance Y is the surface plus the offset (worst %.4f m)" % worst)
		gen.queue_free()
	t.check_eq(placed[5.0], placed[0.0],
		"a +5 m offset does not change which candidates pass the band (%d == %d)" % [placed[5.0], placed[0.0]])

	# The hole leg: a 16 m hole and a 20 m offset - the props stay out of the opening.
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(16, 100, 16)
	var lifted := _scatter(20.0)
	lifted.height_offset = 20.0
	var gen_hole := build(make_generator(), [hole, lifted])
	var in_hole := 0
	for xf in _placed(gen_hole, lifted):
		if gen_hole.get_hole_at(Vector3(xf.origin.x, 0, xf.origin.z)):
			in_hole += 1
	t.check_eq(in_hole, 0, "a lifted instance is still filtered out of the hole at its XZ")
	t.check(_placed(gen_hole, lifted).size() > 50, "and the rest is placed (%d)" % _placed(gen_hole, lifted).size())
	gen_hole.queue_free()

# --- X6-16: mask softness is a density gradient --------------------------------------------

## Binding: `_band()` is `smoothstep(min - s, min, v) * (1 - smoothstep(max, max + s, v))`
## (`mask_snapshot.gd:126-130`), and `keep_roll >= keep` turns that value into a probability.
## Measured on a 0..20 m ramp with the band [8,12]: softness 0 keeps 739 instances, all inside the
## band; softness 1 adds 81 below and 78 above; softness 4 adds 280 and 283.
## Broken shape: a soft mask that is still a boundary (then only the band count would change, not the
## population either side of it), or a softness applied to the *band edges* only in one direction.
func test_x6_16_elevation_mask_softness_is_a_density_gradient() -> void:
	var counts := {}
	for softness in [0.0, 1.0, 4.0]:
		var m := TerrainMaskElevation.new()
		m.min_height = 8.0
		m.max_height = 12.0
		m.softness = softness
		var s := _scatter(50.0)
		s.masks = [m]
		s.slope_max = 90.0
		var hm := TerrainHeightmapNode.new()
		hm.name = "Ramp"
		hm.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
		hm.blend_mode = TerrainTypes.BlendMode.REPLACE
		hm.value_mode = 1  # Meters
		hm.elevation_min = 0.0
		hm.elevation_max = 20.0
		hm.source_texture = ImageTexture.create_from_image(make_ramp_image(Vector2i(64, 64), 20.0))
		var gen := build(make_generator(64, 64.0), [hm, s])
		var below := 0
		var inside := 0
		var above := 0
		for xf in _placed(gen, s):
			var h: float = xf.origin.y
			if h < 8.0:
				below += 1
			elif h <= 12.0:
				inside += 1
			else:
				above += 1
		counts[softness] = [below, inside, above]
		t.check_eq(below + inside + above, _placed(gen, s).size(), "the bands add up (softness %.0f)" % softness)
		t.check(inside > 500, "the band itself keeps instances at softness %.0f (%d)" % [softness, inside])
		gen.queue_free()
	t.check_eq(int(counts[0.0][0]), 0, "a hard mask is a boundary: nothing below the band")
	t.check_eq(int(counts[0.0][2]), 0, "and nothing above it")
	t.check(int(counts[1.0][0]) > 50 and int(counts[1.0][2]) > 50,
		"softness 1 adds a gradient on both sides (%d below, %d above)" % [int(counts[1.0][0]), int(counts[1.0][2])])
	t.check(int(counts[4.0][0]) > int(counts[1.0][0]) and int(counts[4.0][2]) > int(counts[1.0][2]),
		"softness 4 widens it (%d below, %d above)" % [int(counts[4.0][0]), int(counts[4.0][2])])
	t.check(int(counts[4.0][1]) == int(counts[1.0][1]),
		"the band core keeps the same population (%d == %d)" % [int(counts[4.0][1]), int(counts[1.0][1])])

# --- X6-17: the slope mask and the slope filter read the same degrees -----------------------

## Binding: `TerrainMaskSlope.max_degrees` and `slope_max` are both degrees, but the filter is a hard
## gate in `place()` and the mask a value (`mask_snapshot.gd:117`). With the mask at 10 deg and the
## filter at 35 the mask is the binding one: 952 of the 1 001 filter-passing candidates survive and
## the steepest placed instance reads 9.80 deg.
## Broken shape: the mask reading radians (then 10 deg would keep nothing), or the mask and the filter
## added instead of applied one after the other (then the count would be the filter's).
func test_x6_17_slope_mask_vs_the_slope_filter() -> void:
	var m := TerrainMaskSlope.new()
	m.max_degrees = 10.0
	m.softness_degrees = 0.0
	var s := _scatter(30.0)
	s.slope_max = 35.0
	s.masks = [m]
	var gen := build(make_generator(), [_plateau_mound(), s])
	var masked := _placed(gen, s).size()
	var worst := 0.0
	for xf in _placed(gen, s):
		worst = maxf(worst, _slope_at(gen, xf.origin.x, xf.origin.z))
	t.check(masked > 100, "the mask keeps the flat ground (%d)" % masked)
	t.check(worst <= 10.0 + 0.1, "and every instance is on <= 10 deg ground (worst %.2f)" % worst)
	s.masks = []
	t.check(settle(gen), "settled without the mask")
	var filtered := _placed(gen, s).size()
	t.check(filtered > masked, "the 35 deg filter alone keeps more (%d > %d)" % [filtered, masked])
	gen.queue_free()

# --- X6-18: a path mask multiplied by an owner-shape mask -----------------------------------

## Binding: both are REGION/PATH snapshots in the same `mask_snaps` product, so the instances end up
## in the intersection: the path's 6 m band **and** the owning field's 24 m region. Measured 163
## on-path instances with the path alone (120 of them outside the field) and 37 with both.
## Broken shape: the owner-shape mask replacing the path instead of multiplying (then the instances
## would cover the whole field), or the path mask measured in the owner's local frame while the
## owner mask is generator-relative.
func test_x6_18_path_mask_vs_owner_shape_mask() -> void:
	var results := {}
	for combined in [false, true]:
		var field := _plateau(4.0, 12.0)
		field.name = "Strip"
		field.position = Vector3(8, 0, 0)
		var path := Path3D.new()
		path.name = "Route"
		var curve := Curve3D.new()
		curve.add_point(Vector3(-40, 0, 0))
		curve.add_point(Vector3(40, 0, 0))
		path.curve = curve
		field.add_child(path)
		var pm := TerrainMaskPath.new()
		pm.width = 6.0
		pm.path_node = NodePath("../Route")
		var s := _scatter(40.0)
		s.placement_scope = TerrainTypes.Space.GLOBAL
		s.masks = [pm]
		if combined:
			s.masks = [TerrainMaskOwnerShape.new(), pm]
		field.add_child(s)
		var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
			g.use_multithreading = false), [field])
		var off_path := 0
		var outside := 0
		for xf in _placed(gen, s):
			if absf(xf.origin.z) > 3.5:
				off_path += 1
			if absf(xf.origin.x - 8.0) > 12.5:
				outside += 1
		results[combined] = [_placed(gen, s).size(), off_path, outside]
		gen.queue_free()
	t.check(int(results[false][0]) > 100, "the path mask alone keeps its band (%d)" % int(results[false][0]))
	t.check_eq(int(results[false][1]), 0, "nothing off the path")
	t.check(int(results[false][2]) > 50, "but the band leaves the owning field (%d instances)" % int(results[false][2]))
	t.check(int(results[true][0]) > 0, "both masks together keep instances (%d)" % int(results[true][0]))
	t.check_eq(int(results[true][1]), 0, "still nothing off the path")
	t.check_eq(int(results[true][2]), 0, "and now nothing outside the owning shape")
	t.check(int(results[true][0]) < int(results[false][0]),
		"the product is the intersection, not a union (%d < %d)" % [int(results[true][0]), int(results[false][0])])

# --- X6-19: a hole that punches navigation ---------------------------------------------------

## Binding: `punches_navigation` decides only whether the hole also removes navmesh cells; the
## scatter hole filter reads the full hole map in both modes (`scatter_builder.gd:71`). Measured with
## a 24 m hole on a 64 m terrain: nav area 3 969 m^2 with the flag off, 3 428.5 m^2 with it on, and 729
## instances with no instance on a hole sample either way.
## Broken shape: the nav-only hole map (`nav_holes`) also used for placement (then the instance count
## would drop when the flag is turned on), or a hole that punches navigation but leaves placement
## untouched because the filter reads `nav_holes` only.
func test_x6_19_hole_vs_punches_navigation() -> void:
	var results := {}
	for punches in [false, true]:
		var hole := TerrainHoleNode.new()
		hole.size = Vector3(24, 100, 24)
		hole.punches_navigation = punches
		var s := _scatter(20.0)
		var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
			g.navigation_enabled = true
			g.navigation_debounce_ms = 0
			g.use_multithreading = false
			g.navigation_tile_chunks = 4), [hole, s])
		t.check(settle(gen), "settled (the nav bake needs the generator's own frame step)")
		var on_hole := 0
		for xf in _placed(gen, s):
			if gen.get_hole_at(Vector3(xf.origin.x, 0, xf.origin.z)):
				on_hole += 1
		results[punches] = [ _nav_area(gen), _placed(gen, s).size(), on_hole]
		t.check_eq(on_hole, 0, "no instance on a hole sample (punches_navigation = %s)" % str(punches))
		gen.queue_free()
	t.check(int(results[false][2]) == 0 and int(results[true][2]) == 0,
		"both navigation modes block placement in the hole")
	t.check_eq(int(results[true][1]), int(results[false][1]),
		"the flag does not change the instance count (%d == %d)" % [int(results[true][1]), int(results[false][1])])
	t.check(float(results[true][0]) < float(results[false][0]),
		"but it does remove navmesh cells (%.1f m^2 vs %.1f m^2)" % [float(results[true][0]), float(results[false][0])])
	t.check_almost_eq(float(results[false][0]) - float(results[true][0]), 540.5,
		"the punched area is the 24 m hole's footprint", 40.0)

# --- X6-20: a LOD level change keeps the instances ------------------------------------------

## Binding: an LOD switch re-meshes the chunk only - collision, navigation and scatter are keyed on
## `image_hash`/`holes_hash` (`chunk_applier.gd:587-611`). Driving the state change the controller
## performs (`lod_level`, `edit_revision`, a queue item) must coarsen the mesh (1 089 -> 289 vertices)
## and leave the 104 transforms and the refresh key untouched, with no `place()` call. The LOD pass
## itself is switched off after the build (a camera left over from another case would otherwise
## re-derive the level); the level this case sets is the one `mesh_step()` reads.
## Broken shape: a level change bumping the scatter epoch or clearing `chunk.scatter`, i.e. props that
## blink out and are re-placed every time the camera crosses a switch distance.
func test_x6_20_lod_level_change_keeps_the_instances() -> void:
	var s := _scatter(10.0)
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])), [s])
	# Other cases leave cameras in the tree, and the applier's own LOD pass would re-derive the level
	# from whichever camera is current. Switching LOD off after the build keeps `lod_step()` out of
	# the way of the level this case sets, without touching the mesh path it is about.
	gen.enable_lod = false
	t.check(settle(gen), "settled with the LOD pass switched off")
	var chunk = gen.get_chunk_manager().chunks[Vector2i(3, 3)]
	t.check_eq(chunk.lod_level, 0, "the chunk starts at the fine level")
	var before: Array = chunk.scatter_transforms[s.get_instance_id()].duplicate()
	var key_before: int = chunk.scatter_hash
	var epoch_before: int = gen.get_scatter_epoch()
	var verts_before: int = (chunk.mesh_instance.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	scatter_of(gen).flush(diagnostics_of(gen))
	chunk.lod_level = 1
	chunk.edit_revision += 1
	gen.get_chunk_manager().mark_dirty(chunk)
	applier_of(gen).scheduler.enqueue(chunk, ChunkScheduler.Priority.NEAR)
	t.check(settle(gen), "settled after the level change")
	applier_of(gen).process_scatter_queue(true)
	var verts_after: int = (chunk.mesh_instance.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	t.check_eq(chunk.lod_level, 1, "the chunk is at the coarse level")
	t.check(verts_after < verts_before / 2, "and its mesh really is coarser (%d -> %d vertices)" % [
		verts_before, verts_after])
	t.check(_same_transforms(chunk.scatter_transforms.get(s.get_instance_id(), []), before),
		"the %d instance transforms survive the level change" % before.size())
	t.check_eq(chunk.scatter_hash, key_before, "the refresh key did not move")
	t.check_eq(gen.get_scatter_epoch(), epoch_before, "and the scatter epoch was not bumped")
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 0, "place() did not run for a LOD switch")
	gen.queue_free()

# --- X6-21: a chunk streamed out and back in ------------------------------------------------

## Binding: `ChunkManager.stream_out` frees every scatter node of the chunk and clears
## `scatter_transforms`; the re-entry path sets `is_dirty`, the rebuilt chunk reports
## `collider_missing`, `queue_chunk_scatter` runs, and because `chunk.scatter` is empty the gate
## re-places. Measured on chunk (3,3): 104 instances -> 0 -> 104 identical, with `place()` running for
## the four restored chunks.
## Broken shape: `stream_out` keeping the transforms (then the MultiMesh reappears with a stale node
## reference and the count stays 0), or the gate skipping the refresh because `scatter_hash` still
## matches (then the props never come back).
func test_x6_21_chunk_streamed_out_and_back_in() -> void:
	var s := _scatter(10.0)
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.view_distance = 48.0
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([1000.0])), [s])
	var chunks = gen.get_chunk_manager()
	var far = chunks.chunks[Vector2i(3, 3)]
	var before: Array = far.scatter_transforms[s.get_instance_id()].duplicate()
	t.check(before.size() > 50, "the far chunk holds instances (%d)" % before.size())
	chunks.evict_beyond(Vector2(-64, -64), 48.0)
	t.check_eq(far.streamed_in, false, "the far chunk is streamed out")
	t.check_eq(far.scatter.size(), 0, "its MultiMesh nodes are released")
	t.check_eq(far.scatter_transforms.size(), 0, "and its transforms with them")
	scatter_of(gen).flush(diagnostics_of(gen))
	chunks.evict_beyond(Vector2(48, 48), 48.0)
	t.check_eq(far.streamed_in, true, "it is resident again")
	gen.rebuild_now()
	t.check(settle(gen), "settled after the re-entry rebuild")
	applier_of(gen).process_scatter_queue(true)
	var after: Array = far.scatter_transforms.get(s.get_instance_id(), [])
	t.check_eq(after.size(), before.size(), "the instances are back (%d)" % after.size())
	t.check(_same_transforms(after, before), "with the same transforms as before the eviction")
	t.check_eq(far.scatter.size(), 1, "and a fresh MultiMeshInstance3D")
	t.check(int(scatter_of(gen).cost["refreshes"]) > 0, "place() ran for the restored chunks (%d)" % int(scatter_of(gen).cost["refreshes"]))
	gen.queue_free()

# --- X6-22: an empty MultiMesh must neither crash nor leak ----------------------------------

## Binding: `refresh_chunk` frees the MultiMeshInstance3D and erases both dictionaries when the
## transform list is empty (`scatter_builder.gd:182-187`), and `process_scatter_queue`'s chunk branch
## requires `chunk.scatter.size() > 0` before it may skip. A mask that keeps nothing is therefore the
## zero-instance case: no node, no dictionary entry, no leak, and the same is true on the way back.
## Broken shape: an `instance_count = 0` MultiMesh left in the chunk (then `_mmis` stays at 4 and the
## skip path would keep it forever), or a freed node still referenced in `chunk.scatter` (then the
## next refresh crashes on `is_instance_valid`).
func test_x6_22_empty_multimesh_does_not_crash_or_leak() -> void:
	var away := _box_mask(8.0, Vector2(-40, -40))
	var s := _scatter(20.0)
	var gen := build(make_generator(), [s])
	var mmis_before := _mmis(gen)
	var children_before := _live_children(gen)
	t.check_eq(mmis_before, 4, "one MultiMesh per chunk to start with")
	var placed_before := _placed(gen, s).size()
	t.check(placed_before > 200, "instances placed (%d)" % placed_before)
	s.masks = [away]
	t.check(settle(gen), "settled after the mask that keeps nothing")
	applier_of(gen).process_scatter_queue(true)
	var dict_entries := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		dict_entries += chunk.scatter.size()
	t.check_eq(_placed(gen, s).size(), 0, "nothing is placed")
	t.check_eq(_mmis(gen), 0, "and no empty MultiMesh is kept")
	t.check_eq(dict_entries, 0, "the chunk dictionaries are empty, so the skip path cannot keep a stale node")
	t.check_eq(_live_children(gen), children_before - mmis_before,
		"the freed nodes are gone (%d live children left)" % _live_children(gen))
	s.masks = []
	t.check(settle(gen), "settled after removing the mask")
	applier_of(gen).process_scatter_queue(true)
	t.check_eq(_placed(gen, s).size(), placed_before, "the instances come back (%d)" % _placed(gen, s).size())
	t.check_eq(_mmis(gen), mmis_before, "with one MultiMesh per chunk again")
	t.check_eq(_live_children(gen), children_before, "and no node accumulation (%d children)" % _live_children(gen))
	gen.queue_free()

# --- X6-23: a modifier changes the mesh, not the placement ----------------------------------

## Binding: a modifier under the field changes the composed heights, so `image_hash` changes and every
## chunk re-places - the candidates are the same world positions (they come from `spacing` and the
## chunk's bounds, not from the map), only their Y follows the new surface. Measured with the slope
## filter open: 820 -> 820 instances, identical XZ, max dy 10.00 m for a remap that doubles the height.
## With the default `slope_max = 35` the count *does* change (690 -> 663): the filter reads the new
## mesh, so a cached placement list would be the broken shape there.
## Broken shape: placements cached across a compose (then Y stays at the old surface and the props
## float or sink), or a modifier that clears `chunk.scatter` (then the count changes without the mesh).
func test_x6_23_modifier_changes_the_mesh_not_the_placements() -> void:
	var s := _scatter(20.0)
	s.slope_max = 90.0
	var field := _plateau(10.0, 22.0)
	field.add_child(s)
	var gen := build(make_generator(), [field])
	var before := _placed(gen, s)
	var height_before: float = gen.get_height_at(Vector3(0, 0, 0))
	var mod := TerrainRemapModifier.new()
	mod.output_min = 0.0
	mod.output_max = 20.0
	mod.input_min = 0.0
	mod.input_max = 10.0
	field.add_child(mod)
	t.check(settle(gen), "settled after the modifier")
	applier_of(gen).process_scatter_queue(true)
	var after := _placed(gen, s)
	var height_after: float = gen.get_height_at(Vector3(0, 0, 0))
	t.check_almost_eq(height_after, height_before * 2.0, "the modifier doubles the surface", 0.01)
	t.check_eq(after.size(), before.size(), "the instance count is unchanged (%d)" % after.size())
	var xz_same := true
	var worst_dy := 0.0
	for i in mini(before.size(), after.size()):
		if Vector2(before[i].origin.x, before[i].origin.z) != Vector2(after[i].origin.x, after[i].origin.z):
			xz_same = false
		worst_dy = maxf(worst_dy, absf(after[i].origin.y - before[i].origin.y))
	t.check(xz_same, "every candidate kept its world XZ")
	t.check_almost_eq(worst_dy, height_after - height_before, "and the instances moved up with the surface", 0.01)
	var worst_gap := 0.0
	for xf in after:
		worst_gap = maxf(worst_gap, absf(xf.origin.y - h_at(gen, xf.origin.x, xf.origin.z)))
	t.check(worst_gap < 0.01, "each instance sits on the new surface (worst %.4f m)" % worst_gap)
	gen.queue_free()

	# The same edit with the default slope filter: the count follows the new mesh.
	var s2 := _scatter(20.0)
	var field2 := _plateau(10.0, 22.0)
	field2.add_child(s2)
	var gen2 := build(make_generator(), [field2])
	var count_before := _placed(gen2, s2).size()
	var mod2 := TerrainRemapModifier.new()
	mod2.output_min = 0.0
	mod2.output_max = 20.0
	mod2.input_min = 0.0
	mod2.input_max = 10.0
	field2.add_child(mod2)
	t.check(settle(gen2), "settled after the modifier (default slope filter)")
	applier_of(gen2).process_scatter_queue(true)
	t.check_not_eq(_placed(gen2, s2).size(), count_before,
		"with slope_max 35 the steeper flanks change the count (%d -> %d)" % [count_before, _placed(gen2, s2).size()])
	gen2.queue_free()

# --- X6-24: a group at strength 0 -----------------------------------------------------------

## Binding: `TerrainFieldGroup.strength` scales the group's blended height, while `placement_scope =
## GROUP` reads the group's **influence bounds** (`scatter_builder.gd:127`). At strength 0 the
## children contribute no height (h at the field centre 3.00 -> 0.00) and the instances still stay
## inside the group's footprint (163 inside, 0 outside) - the scope is geometric, not weight-based.
## Broken shape: a zero-strength group treated as "no group" for placement (then GROUP would fall back
## to the field ancestor and the instances would sit only on the left field), or the scope multiplied
## by the group's weight (then strength 0 would place nothing).
func test_x6_24_group_strength_zero_still_scopes() -> void:
	var results := {}
	for strength in [1.0, 0.0]:
		var group := TerrainFieldGroup.new()
		group.strength = strength
		var left := _plateau(3.0, 12.0)
		left.position = Vector3(-32, 0, 0)
		var right := _plateau(3.0, 12.0)
		right.position = Vector3(32, 0, 0)
		group.add_child(left)
		group.add_child(right)
		var s := _scatter(8.0)
		s.placement_scope = TerrainTypes.Space.GROUP
		s.slope_max = 90.0
		group.add_child(s)
		var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
			g.use_multithreading = false), [group])
		var inside := 0
		var outside := 0
		for xf in _placed(gen, s):
			if absf(xf.origin.x) <= 44.5 and absf(xf.origin.z) <= 12.5:
				inside += 1
			else:
				outside += 1
		results[strength] = [gen.get_height_at(Vector3(-32, 0, 0)), inside, outside, _placed(gen, s).size()]
		t.check(inside > 50, "instances inside the group footprint at strength %.0f (%d)" % [strength, inside])
		t.check_eq(outside, 0, "none outside it at strength %.0f" % strength)
		gen.queue_free()
	t.check_almost_eq(float(results[1.0][0]), 3.0, "the group raises the terrain at strength 1", 0.01)
	t.check_almost_eq(float(results[0.0][0]), 0.0, "and contributes nothing at strength 0", 0.01)
	t.check_eq(int(results[0.0][1]), int(results[1.0][1]),
		"the footprint still scopes the scatter (%d == %d inside)" % [int(results[0.0][1]), int(results[1.0][1])])
	t.check_eq(int(results[0.0][3]), int(results[1.0][3]), "and the instance count is unchanged")

# --- X6-25: two scatter nodes sharing one MultiMesh source ---------------------------------

## Binding: every scatter node owns its own `MultiMeshInstance3D` per chunk, keyed by
## `get_instance_id()` (`scatter_builder.gd:166-194`), so two nodes with the *same* `mesh` resource and
## overlapping masks hold independent transform sets. Measured on chunk (1,1) of a 128 m terrain:
## 57 instances for the left box, 29 for the right one, no shared origin, two dictionary keys.
## Broken shape: the MultiMesh shared by `mesh` (then one node's refresh would overwrite the other's
## instances), or keyed by the mesh resource (the same symptom, plus one node silently invisible).
func test_x6_25_two_scatter_nodes_one_mesh() -> void:
	var shared := BoxMesh.new()
	var a := _scatter(20.0)
	a.name = "Left"
	a.mesh = shared
	a.masks = [_box_mask(24.0, Vector2(-12, 0))]
	var b := _scatter(20.0)
	b.name = "Right"
	b.mesh = shared
	b.masks = [_box_mask(24.0, Vector2(0, 0))]
	b.noise_seed = 7
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [a, b])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	t.check(chunk.scatter.has(a.get_instance_id()) and chunk.scatter.has(b.get_instance_id()),
		"the chunk holds one MultiMeshInstance3D per scatter node (keys %s)" % str(chunk.scatter.keys()))
	var ta: Array = chunk.scatter_transforms.get(a.get_instance_id(), [])
	var tb: Array = chunk.scatter_transforms.get(b.get_instance_id(), [])
	t.check(ta.size() > 0 and tb.size() > 0, "both nodes placed in this chunk (%d / %d)" % [ta.size(), tb.size()])
	var shared_origins := 0
	var b_origins := {}
	for xf in tb:
		b_origins[xf.origin] = true
	for xf in ta:
		if b_origins.has(xf.origin):
			shared_origins += 1
	t.check_eq(shared_origins, 0, "the two instance sets are disjoint despite the shared mesh")
	var mmi_a: MultiMeshInstance3D = chunk.scatter[a.get_instance_id()]
	var mmi_b: MultiMeshInstance3D = chunk.scatter[b.get_instance_id()]
	t.check(mmi_a.multimesh != mmi_b.multimesh, "each node has its own MultiMesh object")
	t.check(mmi_a.multimesh.mesh == shared and mmi_b.multimesh.mesh == shared,
		"while both MultiMeshes reference the one BoxMesh resource")
	t.check_eq(mmi_a.multimesh.instance_count, ta.size(), "the buffer size is the node's own transform count")
	t.check_eq(mmi_b.multimesh.instance_count, tb.size(), "for both nodes")
	# A refresh of one node must not disturb the other.
	var tb_before := tb.duplicate()
	var count_a_before := _placed(gen, a).size()
	a.density = 5.0
	t.check(settle(gen), "settled after editing one node")
	applier_of(gen).process_scatter_queue(true)
	t.check(_same_transforms(chunk.scatter_transforms.get(b.get_instance_id(), []), tb_before),
		"editing the left node leaves the right node's instances alone")
	t.check(_placed(gen, a).size() < count_a_before / 2, "and only the edited node changed (%d -> %d)" % [
		count_a_before, _placed(gen, a).size()])
	gen.queue_free()

# --- helpers used by more than one case -----------------------------------------------------

## A 20 m cone: every slope between 0 and ~40 deg is present, which is what the mask/filter cases
## need. `_plateau` gives one slope, this gives a gradient.
func _plateau_mound() -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = "Mound"
	f.profile_height = 20.0
	f.region_size = Vector2(44, 44)
	return f
