extends "res://addons/terrainy/tests/framework/test_case.gd"

## X1 — interaction sweep: fields x masks x domain.
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x1.md (rows X1-01..X1-15) plus the rows the
## card body names on top of it (mask kinds x domain kind, claim weight vs height blend weight,
## corridor signature, heightmap value_mode, overlapping masks, group space).
##
## Every case puts BOTH members in the same scene and asserts an OBSERVABLE effect: a composed
## height read from the final map at a grid SAMPLE (never `get_height_at()`, which is bilinear and
## would smear a one-sample footprint over three), the weight array the composer actually blended
## with (`Composer.unit_weights`), a claim-plane texel, or a plan signature. Assign-and-read-back
## assertions are worthless here because every one of these pairs fails SILENTLY.
##
## Heights are read as `gen.get_final_map().get_at(px, py)` — generator-local, sample-exact.
## The fixture is always `make_generator()` (64 cells over 64 m = 1 m cells, origin -32,-32) unless
## a case says otherwise, so the numbers below are derived from the geometry, not snapshotted.

const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")

# --- helpers -----------------------------------------------------------------------------------

## Region field with a HARD domain edge (`domain_falloff = null`), so its weight is exactly
## `strength` inside the footprint and 0 outside — no 0.3-edge smoothstep to argue about.
func _hard_field(height: float, size: Vector2, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := make_field(height, size, pos)
	f.domain_falloff = null
	return f

## Corridor field along +X at [param z], hard edge, flat cross-section.
func _corridor(width: float, height: float, z: float = 0.0) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	f.domain_width = width
	f.domain_falloff = null
	f.profile_height = height
	var path := Path3D.new()
	path.name = "Route"
	var curve := Curve3D.new()
	curve.add_point(Vector3(-20, 0, z))
	curve.add_point(Vector3(20, 0, z))
	path.curve = curve
	f.add_child(path)
	return f

## Grid sample nearest to a world XZ position.
func _sample_of(gen: TerrainGenerator, x: float, z: float) -> Vector2i:
	var grid = gen.get_grid()
	return Vector2i(int(round((x - grid.origin.x) / grid.cell)), int(round((z - grid.origin.y) / grid.cell)))

## Composed (generator-local) height at the grid sample nearest a world XZ.
func _h(gen: TerrainGenerator, x: float, z: float) -> float:
	var p := _sample_of(gen, x, z)
	return gen.get_final_map().get_at(p.x, p.y)

## Plan + composer for the generator's CURRENT subtree, so a case can read the weight each unit
## blended with next to what the generator published. Deterministic: same signatures, same maps.
func _recompose(gen: TerrainGenerator) -> Dictionary:
	var grid = gen.get_grid()
	var plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var composer = Composer.new()
	composer.worker_threads = 1
	var out = composer.compose(plan, grid, gen.base_height)
	return {"plan": plan, "composer": composer, "map": out, "grid": grid}

## Weight the composer blended [param node] with at a world XZ, or -1 when it recorded none.
func _blend_weight(recomposed: Dictionary, node: Node, x: float, z: float) -> float:
	var wmap = recomposed["composer"].unit_weights.get(node.get_instance_id())
	if wmap == null:
		return -1.0
	var grid = recomposed["grid"]
	var p := Vector2i(int(round((x - grid.origin.x) / grid.cell)), int(round((z - grid.origin.y) / grid.cell)))
	return wmap.get_at(p.x, p.y, -1.0)

## Number of samples in a unit's own weight map with a weight above 0, or -1 when it has none.
func _live_samples(recomposed: Dictionary, node: Node) -> int:
	var wmap = recomposed["composer"].unit_weights.get(node.get_instance_id())
	if wmap == null:
		return -1
	var live := 0
	for v in wmap.data:
		if v > 0.0:
			live += 1
	return live

## Claim of palette layer [param index] at a grid sample, straight out of stage 6's R8 plane.
## These fixtures sit on a 65-sample grid and build no TEXTURE paint layer, so the plane is
## `grid.samples` and plane pixel == grid sample (control_maps._grid_coord's identity branch).
func _claim(gen: TerrainGenerator, index: int, gx: int, gy: int) -> float:
	var planes := gen.get_weight_planes()
	var images: Array = planes.get("claims", [])
	if index >= images.size():
		return -1.0
	var img: Image = images[index]
	return img.get_pixel(clampi(gx, 0, img.get_width() - 1), clampi(gy, 0, img.get_height() - 1)).r

func _layer(label: String = "x1") -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = label
	return l

func _contrib(layer: TerrainyTextureLayer, strength: float = 1.0) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = TerrainySurfaceContribution.Mode.REPLACE
	c.strength = strength
	return c

## One relief layer on a field.
func _relief(weight: float, offset: float = 0.0, blend: int = TerrainReliefSource.Blend.ADD,
		follow: bool = false) -> TerrainReliefSource:
	var r := TerrainReliefSource.new()
	r.weight = weight
	r.offset = offset
	r.blend = blend
	r.follow_profile = follow
	return r

## The relief sample the snapshot documents, replayed from the layer itself:
## n = noise(local/scale) * weight + offset (noise sampled in the field's local XZ).
func _noise_at(r: TerrainReliefSource, gen: TerrainGenerator, lx: float, lz: float) -> float:
	var n: FastNoiseLite = (r.noise as FastNoiseLite).duplicate()
	n.seed = r.effective_seed(gen.noise_seed)
	var c := cos(r.rotation)
	var s := sin(r.rotation)
	var u: float = (lx * c - lz * s) / r.scale.x
	var v: float = (lx * s + lz * c) / r.scale.y
	return n.get_noise_2d(u, v) * r.weight + r.offset

## Linear profile 1 -> 0 (edge 1, centre 0). TANGENT_LINEAR: a two-point curve with free tangents
## is a smoothstep, which would make every expected number below wrong.
func _falling_profile() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0.0, 1.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

## Rising profile 0 -> 1 (edge 0, centre 1).
func _rising_profile() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1.0, 1.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

## Normalized domain coordinate of a world XZ for a RECTANGLE field of [param size] at the origin.
func _e_rect(x: float, z: float, size: Vector2) -> float:
	var d: float = maxf(absf(x) / (size.x * 0.5), absf(z) / (size.y * 0.5))
	return maxf(1.0 - d, 0.0)

func _profile_value(curve: Curve, e: float) -> float:
	return CurveLut.sample(CurveLut.bake(curve, 1.0), e)

func _flat_texture(size: int, color: Color) -> ImageTexture:
	var image := Image.create(size, size, false, Image.FORMAT_RGBA8)
	image.fill(color)
	return ImageTexture.create_from_image(image)

## A hard-edged RECTANGLE region mask.
func _region_mask(size: Vector2, offset: Vector2 = Vector2.ZERO) -> TerrainMaskRegion:
	var m := TerrainMaskRegion.new()
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	m.size = size
	m.offset = offset
	m.falloff = null
	return m

func _mask_context(gen: TerrainGenerator, owner: Node) -> Dictionary:
	return {
		"grid": gen.get_grid(), "generator": gen, "generator_xform": gen.global_transform,
		"owner_xform": owner.global_transform, "owner_node": owner,
	}

# =============================================================================================
# X1-01 .. X1-15 — the scope checklist
# =============================================================================================

## X1-01 — CORRIDOR x an unresolved domain_path (empty AND no Path3D child).
##
## Binding: the route comes from `domain_path` or the field's first Path3D child; with neither,
## `polyline` is empty, `polyline_bounds()` is empty and the field must simply not act anywhere.
## Broken shape: the corridor falls through to the REGION branch and fills a 20 m disc, or the
## empty bounds map to a real 3x3 patch that a claim contribution would then read as "field here".
func test_x1_01_corridor_without_a_route_is_counted_but_composes_nothing() -> void:
	var f := TerrainFieldNode.new()
	f.name = "NoRoute"
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	f.domain_width = 12.0
	f.domain_falloff = null
	f.profile_height = 10.0
	var gen := build(make_generator(), [f])
	for x in [-20.0, -8.0, 0.0, 8.0, 20.0]:
		t.check_almost_eq(_h(gen, x, 0.0), 0.0, "an unresolved corridor composes nothing at x=%d" % int(x))
	t.check_eq(f.get_influence_bounds(), Rect2(), "and reports an EMPTY influence footprint")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 1, "the plan still counts the unit — it is not dropped")
	t.check_eq(_live_samples(r, f), 0, "no sample of its weight map carries weight")
	# The wart, recorded rather than promised: an empty Rect2() at the origin is not "no samples"
	# for TerrainGrid.rect_for_world. The weights are 0, so no height is written.
	var wmap = r["composer"].unit_weights.get(f.get_instance_id())
	t.check_eq(wmap.rect, Rect2i(31, 31, 3, 3),
		"the empty bounds still resolve to a 3x3 rect at the world origin instead of an empty one")

## X1-02 — region_size x grid.cell.
##
## Binding: a footprint smaller than 2*cell leaves one or two weighted samples per axis; the
## "hill" is a single vertex and `get_height_at()` would smear it over three samples.
## Broken shape: the field reads its size as a RADIUS (a 1.5 m footprint acting over 3 m), or it
## quantises the size to whole cells so the same metres cover a different world area per grid.
func test_x1_02_region_size_below_two_cells_is_one_weighted_sample() -> void:
	var f := _hard_field(10.0, Vector2(1.5, 1.5))
	var coarse := build(make_generator(), [f])  # 1 m cells
	var r := _recompose(coarse)
	t.check_eq(_live_samples(r, f), 1, "a 1.5 m footprint on a 1 m grid is ONE weighted sample")
	t.check_almost_eq(_h(coarse, 0, 0), 10.0, "that one sample carries the whole landform")
	t.check_almost_eq(_h(coarse, 1, 0), 0.0, "one cell off the centre is already outside")
	t.check_almost_eq(_h(coarse, 0, -1), 0.0, "and so is one cell up")
	# The other member of the pair: the same metres on a finer grid cover more samples.
	var f2 := _hard_field(10.0, Vector2(1.5, 1.5))
	var fine := build(make_generator(128, 64.0), [f2])  # 0.5 m cells
	var r2 := _recompose(fine)
	t.check_eq(_live_samples(r2, f2), 9, "the SAME 1.5 m footprint on a 0.5 m grid is 9 samples (3x3)")
	t.check_almost_eq(_h(fine, 0, 0), 10.0, "the fine grid gets the same centre height")
	t.check_almost_eq(_h(fine, 0.5, 0), 10.0, "half a cell off the centre is still inside (d = 0.67)")
	t.check_almost_eq(_h(fine, 1, 0), 0.0, "one metre off is outside (d = 1.33)")

## X1-03 — corridor domain_width x grid.cell.
##
## Binding: `Raster.rasterize_polyline` only visits samples within `half_width`, so a river
## narrower than the cell is a line that falls between sample rows and disappears.
## Broken shape: the rasterizer splats to the nearest sample row and paints a full-height ridge
## wherever the route passes, whatever the width says.
func test_x1_03_corridor_narrower_than_a_cell_falls_between_samples() -> void:
	var f := _corridor(0.5, 10.0, 0.5)  # 0.5 m wide, route through z = 0.5 (between two sample rows)
	var gen := build(make_generator(), [f])
	var r := _recompose(gen)
	t.check_eq(_live_samples(r, f), 0, "a 0.5 m corridor on a 1 m grid hits NO sample at all")
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "row z=0 (0.5 m away) is outside half_width 0.25")
	t.check_almost_eq(_h(gen, 0, 1), 0.0, "row z=1 (0.5 m away) is outside too")
	# Widen past 2*cell and the same route does reach the lattice, with a partial weight.
	f.domain_width = 2.0
	gen.rebuild_now()
	# A hard domain edge is binary (fw = 1 wherever e > 0), so reaching the lattice means FULL weight.
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "2 m wide: the route now reaches the rows at z = 0 and z = 1")
	t.check_almost_eq(_h(gen, 0, 1), 10.0, "...on both sides of it, at full weight (hard edge)")
	t.check_almost_eq(_h(gen, 0, 2), 0.0, "and the next row is outside")

## X1-04 — domain_falloff = null (hard edge) x strength (0..2) x ADD.
##
## Binding: with a hard edge the weight is exactly `strength` right up to the rim, and ADD adds
## `h * w`. strength 2 therefore doubles the height, and the rim is a one-sample cliff from 2h to 0.
## Broken shape: the weight is clamped to 1 before the blend (strength does nothing), or the hard
## edge turns into a smoothstep, which makes the rim a two-cell ramp.
func test_x1_04_hard_edge_times_strength_above_one_doubles_the_add_height() -> void:
	var f := _hard_field(10.0, Vector2(20, 20))
	f.strength = 1.0
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "strength 1, hard edge, ADD: the field adds its profile")
	f.strength = 2.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 20.0, "strength 2: td += h*w with w = 2, so the height doubles")
	t.check_almost_eq(_h(gen, 9, 0), 20.0, "the doubled weight holds up to the rim (hard edge: fw = 1)")
	t.check_almost_eq(_h(gen, 10, 0), 0.0, "and the rim drops 20 -> 0 across ONE cell")

## X1-05 — strength = 2 x blend_mode MAX / MIN / AVERAGE / REPLACE.
##
## Binding: every target mode applies `minf(ws, 1)` because its weight is a lerp FACTOR, so a
## strength above 1 is inert exactly for the modes that set absolute levels — and the composer
## records the weight it ACTUALLY blended with (the clamped one), so a claim mirrored from
## `unit_weights` agrees with the height, and a plan that asks for the impossible says so once.
## Broken shape: the height moves with strength under MAX (a weight leaked into an absolute level),
## or `unit_weights` records the raw 2.0 while the compose used 1.0 — the claim then paints twice
## the weight the surface got — and nothing warns that the exported 0..2 range cannot be expressed.
func test_x1_05_strength_above_one_is_ignored_by_target_blends() -> void:
	var f := _hard_field(10.0, Vector2(20, 20))
	f.blend_mode = TerrainTypes.BlendMode.MAX
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "MAX at strength 1: the field sets the level to 10")
	f.strength = 2.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "MAX at strength 2: identical — minf(ws, 1) holds it at one level")
	# The absolute level each target mode lands on is mode-specific (MIN 0, AVERAGE 5); what the
	# pair promises is that strength above 1 does not MOVE it. Capture strength 1 per mode first.
	for mode in [TerrainTypes.BlendMode.MIN, TerrainTypes.BlendMode.AVERAGE, TerrainTypes.BlendMode.REPLACE]:
		f.blend_mode = mode
		f.strength = 1.0
		gen.rebuild_now()
		var at_one := _h(gen, 0, 0)
		f.strength = 2.0
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), at_one,
			"mode %d: strength 2 composes the same level (%.3f) as strength 1" % [int(mode), at_one])
	var r := _recompose(gen)
	t.check_almost_eq(_blend_weight(r, f, 0, 0), 1.0,
		"and the composer records the EFFECTIVE weight 1.0 (the clamp the height pass applied), not the raw 2.0")
	f.blend_mode = TerrainTypes.BlendMode.ADD
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 20.0, "ADD at strength 2 does honour it (td += h*w)")
	var r_add := _recompose(gen)
	t.check_almost_eq(_blend_weight(r_add, f, 0, 0), 2.0,
		"and ADD records the unclamped 2.0, because that is the weight it blended with")

## X1-06 — TerrainMaskElevation x elevation_origin LOCAL / CURVE / WORLD.
##
## Binding (`composer._apply_field` passes `target`, the composite BEFORE this field): the mask
## reads the ground the field is about to change, never the field's own surface. The band and the
## surface are separated by the node's own Y, so a band chosen around the field's height misses.
## Broken shape: the band matches the field's own surface (mask reads post-blend), which turns
## "carve only above 10 m" into a mask that always matches wherever the field rises.
func test_x1_06_elevation_mask_reads_the_pre_field_composite_under_every_origin() -> void:
	var band := TerrainMaskElevation.new()
	band.softness = 0.0
	band.min_height = 0.0
	band.max_height = 2.0
	var f := _hard_field(10.0, Vector2(20, 20), Vector3(0, 20, 0))
	f.mask = band
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 0, 0), 30.0, "LOCAL: surface = node y 20 + profile 10; band [0,2] on the base 0 lets it through")
	band.min_height = 10.0
	band.max_height = 22.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "band [10,22] holds the field's own surface (30) and still blocks it: the mask read the base 0")
	f.elevation_origin = TerrainTypes.ElevationOrigin.WORLD
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "WORLD: the surface moved to 10 — inside the band — and the mask STILL blocks")
	band.min_height = 0.0
	band.max_height = 2.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "WORLD with band [0,2]: the base 0 passes, the field lands at 10")
	f.elevation_origin = TerrainTypes.ElevationOrigin.CURVE
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 30.0, "CURVE without a corridor falls back to the node height (20 + 10)")

## X1-07 — TerrainMaskElevation band x the generator's own Y (`reference_y`).
##
## Binding: the band tests `dest + reference_y` (WORLD Y) while the composed map is
## generator-local, so lifting the generator 100 m moves every sample out of the band without
## moving a single height.
## Broken shape: the mask compares the local height only, or the composed heights shift with the
## generator because the field read the world Y instead of the generator-local one.
func test_x1_07_elevation_band_is_world_y_not_generator_local() -> void:
	var plateau := _hard_field(20.0, Vector2(40, 40))
	plateau.blend_mode = TerrainTypes.BlendMode.REPLACE
	var band := TerrainMaskElevation.new()
	band.softness = 0.0
	band.min_height = 10.0
	band.max_height = 30.0
	var carved := _hard_field(5.0, Vector2(40, 40))
	carved.mask = band
	var gen := build(make_generator(), [plateau, carved])
	t.check_almost_eq(_h(gen, 0, 0), 25.0, "generator at y=0: the 20 m plateau is inside [10,30], the field adds 5")
	gen.position = Vector3(0, 100, 0)
	gen.force_update_transform()
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 20.0, "generator 100 m up: reference_y is 100, the sample reads 120 -> weight 0")
	gen.position = Vector3(0, -100, 0)
	gen.force_update_transform()
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 20.0, "generator 100 m down: 20 - 100 = -80 -> outside the band as well")

## X1-08 — TerrainMaskSlope.min/max_degrees x cell_size.
##
## Binding: the slope is a central difference over +-1 sample = 2*cell metres, so ONE geometric
## step reads steeper as the cell shrinks: a 2 m step is 14 deg at 4 m cells and 63 deg at 0.5 m.
## A 30 deg threshold therefore flips between cell sizes on identical geometry.
## Broken shape: the slope is computed in cell units (step / 1 sample), which makes it
## cell-independent and lets the same threshold match everywhere.
func test_x1_08_slope_threshold_flips_with_cell_size_on_one_geometric_step() -> void:
	# cell 4 / 1 / 0.5 over the same 64 m terrain; the plateau edge stays at x = -20.
	for setup in [[16, 64.0, -16.0], [64, 64.0, -19.0], [128, 64.0, -19.5]]:
		var plateau := _hard_field(2.0, Vector2(40, 40))
		plateau.blend_mode = TerrainTypes.BlendMode.REPLACE
		var slope_mask := TerrainMaskSlope.new()
		slope_mask.min_degrees = 30.0
		slope_mask.max_degrees = 90.0
		slope_mask.softness_degrees = 0.0
		var steep := TerrainFieldNode.new()
		steep.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
		steep.profile_height = 5.0
		steep.mask = slope_mask
		var gen := build(make_generator(int(setup[0]), float(setup[1])), [plateau, steep])
		var cell: float = gen.get_grid().cell
		var angle: float = rad_to_deg(atan(2.0 / (2.0 * cell)))
		var h := _h(gen, setup[2], 0.0)
		if cell > 3.0:
			t.check_almost_eq(h, 2.0, "cell %.1f m: a 2 m step reads %.1f deg, under the 30 deg band -> no add" % [cell, angle])
		else:
			t.check_almost_eq(h, 7.0, "cell %.1f m: the same step reads %.1f deg, inside the band -> +5" % [cell, angle])

## X1-09 — TerrainMaskSlope x the masked field's blend mode.
##
## Binding: the mask reads the RUNNING composite, so a slope mask cannot bootstrap its own slope —
## an ADD field that would build the wall is masked out where the ground is flat (0 deg).
## Broken shape: the field sees its own would-be slope and applies itself everywhere it is steep,
## which reads as "the mask matched everywhere".
func test_x1_09_slope_mask_cannot_bootstrap_its_own_slope() -> void:
	var lone_mask := TerrainMaskSlope.new()
	lone_mask.min_degrees = 20.0
	lone_mask.max_degrees = 90.0
	lone_mask.softness_degrees = 0.0
	var lone := TerrainFieldNode.new()
	lone.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	lone.profile_height = 10.0
	lone.mask = lone_mask
	var gen := build(make_generator(), [lone])
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "flat base: a slope-masked field adds nothing anywhere")
	t.check_almost_eq(_h(gen, 20, 20), 0.0, "...not even away from the centre")
	lone.mask = null
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "the same field without the mask applies everywhere")
	# A real step underneath: the mask matches on the one-sample ring, nowhere else.
	var plateau := _hard_field(2.0, Vector2(40, 40))
	plateau.blend_mode = TerrainTypes.BlendMode.REPLACE
	var ring_mask := TerrainMaskSlope.new()
	ring_mask.min_degrees = 30.0
	ring_mask.max_degrees = 90.0
	ring_mask.softness_degrees = 0.0
	var ring := TerrainFieldNode.new()
	ring.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	ring.profile_height = 5.0
	ring.mask = ring_mask
	var gen2 := build(make_generator(), [plateau, ring])
	t.check_almost_eq(_h(gen2, -19, 0), 7.0, "on the step (45 deg) the masked field applies: 2 + 5")
	t.check_almost_eq(_h(gen2, 0, 0), 2.0, "inside the plateau (0 deg) it does not: the plateau alone")
	t.check_almost_eq(_h(gen2, 25, 0), 0.0, "outside everything: base height")
	ring.mask = null
	gen2.rebuild_now()
	t.check_almost_eq(_h(gen2, 0, 0), 7.0, "mask = null: the field adds 5 over the plateau too")
	t.check_almost_eq(_h(gen2, 25, 0), 5.0, "...and over the flat base outside the plateau")

## X1-10 — TerrainMaskResource.invert x the bounds clipping used to narrow a pass.
##
## Binding: an inverted mask is non-zero OUTSIDE its own bounds, so `mask.bounds` may only clip a
## pass when `not invert` (modifier_snapshot.gd:82). A field's effective area is therefore
## `field domain - mask rect`, not `field domain ∩ mask`.
## Broken shape (the classic silent drop): the pass is clipped to mask.bounds, which under an
## inverted mask throws away the whole effect outside the rect — observed as "the modifier did
## nothing at all" while the mask reads 1 everywhere outside.
func test_x1_10_inverted_mask_acts_outside_its_bounds_and_is_not_clipped() -> void:
	var inverted := _region_mask(Vector2(20, 20))
	inverted.invert = true
	var f := _hard_field(10.0, Vector2(60, 60))
	f.mask = inverted
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "inside the 20 m mask rect the inverted mask is 0: no height")
	t.check_almost_eq(_h(gen, 15, 0), 10.0, "outside it (but inside the field) the mask is 1: full height")
	t.check_almost_eq(_h(gen, -20, 15), 10.0, "...in every direction")
	# The same mask on a modifier: the pass must NOT be clipped to the (inverted) mask bounds.
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.use_max = true
	clamp_mod.max_height = 0.0
	var inverted_mod := _region_mask(Vector2(20, 20))
	inverted_mod.invert = true
	clamp_mod.mask = inverted_mod
	var base := TerrainFieldNode.new()
	base.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	base.profile_height = 4.0
	var gen2 := build(make_generator(), [base, clamp_mod])
	t.check_almost_eq(_h(gen2, 0, 0), 4.0, "inverted mask on a clamp: inside the rect the mask is 0, nothing is clamped")
	t.check_almost_eq(_h(gen2, 24, 0), 0.0, "outside the rect the mask is 1 and the clamp does apply — it was NOT dropped")
	t.check_almost_eq(_h(gen2, -24, -24), 0.0, "...in the far corner of the terrain too")

## X1-11 — TerrainMaskResource.relative_to_owner x the owning field's transform.
##
## Binding: `relative_to_owner` picks the mask's reference frame — the owner's `global_transform`
## or the generator's. A mask authored around the field's own origin lands at the generator origin
## when the flag is off.
## Broken shape: the flag is read but the transform is taken from the owner anyway (or the mask's
## own offset is applied twice), so the mask silently covers a different footprint.
func test_x1_11_relative_to_owner_switches_the_masks_reference_frame() -> void:
	var m := _region_mask(Vector2(16, 16))
	m.relative_to_owner = true
	var f := _hard_field(10.0, Vector2(60, 60), Vector3(20, 0, 0))
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 20, 0), 10.0, "relative_to_owner: the mask is centred on the field (x = 20)")
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "the generator origin is 20 m away — outside the 8 m half extent, so no height there")
	m.relative_to_owner = false
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 20, 0), 0.0, "generator space: the same mask now sits at the origin, so the field at x=20 misses it")
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "and the field — whose own 60 m domain still reaches the origin — now acts there")
	m.offset = Vector2(20, 0)
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 20, 0), 10.0, "the mask's own offset is in the generator frame when relative_to_owner is off")
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "...and moves the footprint away from the origin")

## X1-12 — TerrainReliefSource.follow_profile x the field's profile curve.
##
## Binding: `n *= p` where `p` is the PROFILE CURVE value at e (0 at the edge, curve value at the
## centre) — not `profile_height`. A profile that reaches 0 in the middle kills the noise exactly
## where the landform is highest; a profile that is 0.5 everywhere halves it.
## Broken shape: the noise is scaled by the profile in metres (p * profile_height) or not at all,
## so the relief keeps its amplitude at the edges where the shape has none.
func test_x1_12_follow_profile_scales_the_noise_by_the_curve_value() -> void:
	var profile := _falling_profile()
	var layer := _relief(4.0, 0.0, TerrainReliefSource.Blend.ADD, true)
	var f := _hard_field(10.0, Vector2(60, 60))
	f.profile = profile
	f.relief_layers = [layer]
	var gen := build(make_generator(), [f])
	var size := Vector2(60, 60)
	for p in [Vector2(0, 0), Vector2(15, 0), Vector2(-27, 0), Vector2(0, 21)]:
		var e := _e_rect(p.x, p.y, size)
		var pv := _profile_value(profile, e)
		var expected := pv * 10.0 + _noise_at(layer, gen, p.x, p.y) * pv
		t.check_almost_eq(_h(gen, p.x, p.y), expected,
			"follow_profile at (%d,%d): profile %.3f * 10 + noise scaled by %.3f" % [int(p.x), int(p.y), pv, pv], 0.002)
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "at the centre the curve is 0, so the landform AND the noise are gone")
	var followed := _h(gen, 15, 0)
	layer.follow_profile = false
	gen.rebuild_now()
	var unfollowed := _h(gen, 15, 0)
	t.check_almost_eq(unfollowed, 5.0 + _noise_at(layer, gen, 15, 0),
		"follow off: the same probe keeps the FULL noise amplitude at e = 0.5", 0.002)
	t.check_not_eq(unfollowed, followed, "and the two modes really do compose different heights")

## X1-13 — profile = null x profile_height.
##
## Binding: a null profile bakes a constant 1.0 LUT, so a hard-edged field is a flat plateau at
## exactly `profile_height` — the height does not taper with the domain falloff.
## Broken shape: a null profile is treated as an empty LUT (p = 0) and the field contributes
## nothing, or the height follows the falloff because the falloff is mistaken for the profile.
func test_x1_13_null_profile_turns_profile_height_into_a_plateau() -> void:
	var f := _hard_field(10.0, Vector2(40, 40))
	f.profile = null
	var gen := build(make_generator(), [f])
	for probe in [Vector2(0, 0), Vector2(19, 0), Vector2(0, 19), Vector2(-14, 14)]:
		t.check_almost_eq(_h(gen, probe.x, probe.y), 10.0, "null profile: the height is 10 at (%d,%d) too" % [int(probe.x), int(probe.y)])
	t.check_almost_eq(_h(gen, 21, 0), 0.0, "the domain edge is still a hard cut at 20 m")
	f.profile = _rising_profile()
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "a rising profile keeps the centre at 10")
	t.check_in_range(_h(gen, 19, 0), 0.001, 2.0, "and the edge drops to the curve value there")

## X1-14 — TerrainReliefSource.scale (per axis) x the noise sample.
##
## Binding: the sample point is `((mx*x)*cos - (mz*z)*sin)/|sx|`, where `mx`/`mz` are the signs of
## the two axes; a zero axis would divide by zero, so the setter floors the magnitude at 1e-4.
## Broken shape: a zero scale leaks inf/NaN into the height (the NaN then spreads through the
## blend), or a negative axis is folded to its magnitude — then (-1,1) composes bit-identically to
## (1,1) and a mirrored lookup cannot be expressed.
func test_x1_14_zero_and_negative_scale_stay_finite_and_are_sign_folded() -> void:
	var layer := _relief(4.0)
	var f := _hard_field(10.0, Vector2(60, 60))
	f.relief_layers = [layer]
	layer.scale = Vector2(0, 0)
	var gen := build(make_generator(), [f])
	t.check_almost_eq(layer.scale.x, 0.0001, "a zero axis is floored to 1e-4, not left to divide by zero")
	t.check_almost_eq(layer.scale.y, 0.0001, "and so is the other one")
	var bad := 0
	var span := 0.0
	for v in gen.get_final_map().data:
		if not is_finite(v):
			bad += 1
		else:
			span = maxf(span, absf(v))
	t.check_eq(bad, 0, "every composed sample stays finite at scale (0,0)")
	t.check_in_range(span, 0.0, 14.1, "the floored axis yields bounded samples, not a NaN wash")
	layer.scale = Vector2(1, 1)
	gen.rebuild_now()
	var plain: PackedFloat32Array = gen.get_final_map().data.duplicate()
	layer.scale = Vector2(-1, 1)
	gen.rebuild_now()
	var flipped: PackedFloat32Array = gen.get_final_map().data.duplicate()
	t.check(_map_diff(gen, plain) > 0,
		"scale (-1,1) is NOT bit-identical to (1,1): the sign is honoured, so the lookup mirrors")
	# The acceptance the row names: sample x equals sample -x about the field centre. The field sits
	# on the grid centre, so the mirror of sample gx is `samples - 1 - gx`.
	var grid = gen.get_grid()
	var side: int = grid.samples
	t.check_eq(plain.size(), side * side, "the map is one sample per grid vertex")
	var off := 0
	var worst := 0.0
	for gy in side:
		for gx in side:
			var a: float = flipped[gy * side + gx]
			var b: float = plain[gy * side + (side - 1 - gx)]
			if a != b:
				off += 1
			worst = maxf(worst, absf(a - b))
	t.check_eq(off, 0, "(-1,1) is the exact mirror of (1,1): %d of %d samples agree with the mirrored one" % [side * side - off, side * side])
	t.check(worst < 1e-6, "worst mirrored difference %.6f m" % worst)
	# Both axes negative: the same statement about the diagonal.
	layer.scale = Vector2(-1, -1)
	gen.rebuild_now()
	var both: PackedFloat32Array = gen.get_final_map().data
	var off_diag := 0
	for gy in side:
		for gx in side:
			if both[gy * side + gx] != plain[(side - 1 - gy) * side + (side - 1 - gx)]:
				off_diag += 1
	t.check_eq(off_diag, 0, "(-1,-1) is the point reflection: sample (x,z) equals (1,1)'s sample at (-x,-z)")
	layer.scale = Vector2(2, 1)
	gen.rebuild_now()
	t.check(_map_diff(gen, plain) > 0, "scale (2,1) does change the samples: the magnitude is honoured")
	# The mirror is a per-axis reading, so the sign of one axis never leaks into the other.
	layer.scale = Vector2(1, -1)
	gen.rebuild_now()
	var z_flip: PackedFloat32Array = gen.get_final_map().data
	var off_z := 0
	for gy in side:
		for gx in side:
			if z_flip[gy * side + gx] != plain[(side - 1 - gy) * side + gx]:
				off_z += 1
	t.check_eq(off_z, 0, "(1,-1) mirrors Z only: the X axis keeps its orientation")

## Number of samples that differ bitwise between the current map and [param before].
func _map_diff(gen: TerrainGenerator, before: PackedFloat32Array) -> int:
	var now: PackedFloat32Array = gen.get_final_map().data
	if now.size() != before.size():
		return -1
	var diff := 0
	for i in now.size():
		if now[i] != before[i]:
			diff += 1
	return diff

## Composed min/max over the samples INSIDE a centred square of [param half] metres — the grid is
## 64 m wide, so a whole-map min/max would also return the base height outside the footprint.
func _min_max_inside(gen: TerrainGenerator, half: float) -> Vector2:
	var grid = gen.get_grid()
	var m = gen.get_final_map()
	var lo := INF
	var hi := -INF
	for gy in grid.samples:
		var z: float = grid.world_z(gy)
		if absf(z) > half:
			continue
		for gx in grid.samples:
			var x: float = grid.world_x(gx)
			if absf(x) > half:
				continue
			var v: float = m.get_at(gx, gy)
			lo = minf(lo, v)
			hi = maxf(hi, v)
	return Vector2(lo, hi)

## X1-15 — TerrainReliefSource.offset with blend = Multiply x profile_height.
##
## Binding: a multiply layer computes `s *= 1 + (noise*weight + offset)`. offset = -1 with
## weight = 1 drives the factor through 0, so the field collapses at the samples where the noise
## is 0 and INVERTS (negative height) where it is negative — over its whole domain.
## Broken shape: a multiply layer's offset is clamped to keep the factor positive, or the multiply
## branch adds instead of scaling (offset -1 would then read as -1 m, not as a collapse).
func test_x1_15_multiply_offset_minus_one_collapses_the_field_through_zero() -> void:
	var mul := _relief(1.0, -1.0, TerrainReliefSource.Blend.MULTIPLY)
	var f := _hard_field(10.0, Vector2(60, 60))
	f.relief_layers = [mul]
	var gen := build(make_generator(), [f])
	# The multiply layer: s = 10 * (1 + n) with n = noise - 1, i.e. exactly 10 * noise.
	for probe in [Vector2(0, 0), Vector2(11, 0), Vector2(-23, 7), Vector2(9, -9)]:
		var k := _noise_at(mul, gen, probe.x, probe.y)
		t.check_almost_eq(_h(gen, probe.x, probe.y), 10.0 * (1.0 + k),
			"multiply at (%d,%d): 10 * (1 + %.3f)" % [int(probe.x), int(probe.y), k], 0.002)
	var mm := _min_max_inside(gen, 20.0)
	t.check(mm.x < 0.0 and mm.y > 0.0, "the multiply layer crosses zero: heights %.2f .. %.2f (the field collapses and inverts)" % [mm.x, mm.y])
	mul.blend = TerrainReliefSource.Blend.ADD
	gen.rebuild_now()
	# The same offset on an additive layer: s = 10 + (noise - 1), i.e. exactly 9 + noise.
	for probe in [Vector2(0, 0), Vector2(11, 0), Vector2(-23, 7), Vector2(9, -9)]:
		var k := _noise_at(mul, gen, probe.x, probe.y)
		t.check_almost_eq(_h(gen, probe.x, probe.y), 10.0 + k,
			"add at (%d,%d): 10 + (%.3f)" % [int(probe.x), int(probe.y), k], 0.002)
	mm = _min_max_inside(gen, 20.0)
	t.check(mm.x > 0.0, "the additive layer never crosses zero (%.2f .. %.2f): the same offset means something else" % [mm.x, mm.y])

# =============================================================================================
# Rows the card body adds on top of the scope checklist
# =============================================================================================

## X1-16 (card body) — mask + domain_falloff + strength: does the surface CLAIM weight equal the
## height blend weight at the same sample?
##
## Binding: the contribution's control value is documented as "the exact weight the height pass
## blended the owning field with (domain falloff x strength x mask)". Stage 6 used to recompute that
## weight from the unit's own map as `v * strength` and clamp it (control_maps.gd:88-103), while the
## height pass used what the COMPOSER blended with — and every enclosing group's strength lands on
## the composite afterwards, so a group could not appear in the claim at all.
## The claim plane is R8 and a palette weight is a 0..1 blend factor (`terrainy_weight_planes[i]`,
## sum over layers <= 1), so a weight ABOVE 1 saturates in the plane; the field half of the row is
## that ceiling, the group half is where a weight below it was wrong.
## Broken shape: the claim follows the field's own map while the height follows `w * group strength`;
## at group strength 0 the surface textures ground the group never raised.
func test_x1_16_claim_plane_weight_equals_the_height_blend_weight() -> void:
	var layer := _layer("claim")
	var f := make_field(10.0, Vector2(48, 48))  # default 0.3-edge falloff curve
	f.surface_contributions = [_contrib(layer, 1.0)]
	var gen := build(make_generator(), [f])
	t.check(gen.get_weight_planes().get("has_claims", false), "the contribution produced claim planes")
	var r := _recompose(gen)
	for probe in [Vector2(0, 0), Vector2(9, 0), Vector2(16, 0), Vector2(22, 0)]:
		var g := _sample_of(gen, probe.x, probe.y)
		var w: float = _blend_weight(r, f, probe.x, probe.y)
		var claim: float = _claim(gen, 0, g.x, g.y)
		var height: float = _h(gen, probe.x, probe.y)
		# Measured, not chosen: the claim is the weight the height pass actually spent.
		t.check_almost_eq(claim, minf(height / 10.0, 1.0),
			"claim texel (%.3f) == the weight the height pass used (height %.3f / 10) at (%d,%d)" % [claim, height, int(probe.x), int(probe.y)], 0.01)
		t.check_almost_eq(claim, w,
			"and that is the weight the composer blended the field with (%.3f) at (%d,%d)" % [w, int(probe.x), int(probe.y)], 0.01)
		t.check_almost_eq(height, 10.0 * w,
			"the composed height is profile * that weight at (%d,%d)" % [int(probe.x), int(probe.y)], 0.05)
	# Binding cap, field side: strength 1.5 pushes the weight past 1 in the core. The height pass
	# spends 1.5; the R8 plane carries the weight it can express (1.0), so the claim saturates.
	f.strength = 1.5
	gen.rebuild_now()
	var r2 := _recompose(gen)
	var core := _sample_of(gen, 0, 0)
	var w_core: float = _blend_weight(r2, f, 0, 0)
	var claim_core: float = _claim(gen, 0, core.x, core.y)
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "strength 1.5: the height pass used w = 1.5 (10 * 1.5)")
	t.check_almost_eq(w_core, 1.5, "the composer recorded w = 1.5")
	t.check_almost_eq(claim_core, 1.0,
		"the claim carries the weight the height pass used, saturated to the plane's 0..1 blend range (1.5 -> 1.0)")

	# Binding cap, group side: the group's strength lands on the composite AFTER the field's own
	# weight was recorded, so 1.5 * 0.5 = 0.75 is the weight the height pass really used — below the
	# plane's ceiling, where a claim built from the field's own map reads 1.0 instead of 0.75.
	var layer_b := _layer("claimb")
	var f_b := _hard_field(10.0, Vector2(20, 20))
	f_b.strength = 1.5
	f_b.surface_contributions = [_contrib(layer_b, 1.0)]
	var group := TerrainFieldGroup.new()
	group.strength = 0.5
	group.add_child(f_b)
	var gen_b := build(make_generator(), [group])
	var g_b := _sample_of(gen_b, 0, 0)
	t.check_almost_eq(_h(gen_b, 0, 0), 7.5, "field 1.5 under a group at 0.5: the height pass spent 10 * 0.75")
	t.check_almost_eq(_claim(gen_b, 0, g_b.x, g_b.y), minf(_h(gen_b, 0, 0) / 10.0, 1.0),
		"and the claim is that same 0.75, not the field's own weight clamped to 1", 0.01)

	# The claim planes are `min(texture_array_size, grid.samples)`: 64 texels over a 129-sample grid
	# (and 64 != paint_layer_grid 128, so the plane is built in composition-grid space with a scale).
	# A fixture where those are equal tests nothing about the mapping, so this one makes the cap bind.
	var rock := _layer("rock")
	var gen_c := make_generator(128, 64.0, func(g: TerrainGenerator):
		g.texture_layers = [rock]
		g.paint_layer_grid = 128
		g.texture_array_size = 64)
	var tex := TerrainPaintLayer.new()
	tex.name = "Tex"
	tex.kind = TerrainPaintLayer.PaintKind.TEXTURE
	tex.texture_layer_index = 0
	gen_c.add_child(tex)
	var f_c := _hard_field(10.0, Vector2(20, 20))
	f_c.strength = 1.5
	f_c.surface_contributions = [_contrib(rock, 1.0)]
	var group_c := TerrainFieldGroup.new()
	group_c.strength = 0.5
	group_c.add_child(f_c)
	build(gen_c, [group_c])
	# A stroke far from the probe so the plane exists at the capped size without claiming here.
	gen_c.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(-26, 0, 26), 2.0, 1.0)])
	var img: Image = gen_c.get_weight_planes()["claims"][0]
	t.check_eq(img.get_width(), 64, "the 64 texel array caps the 129-sample grid")
	t.check(img.get_width() < gen_c.get_grid().samples, "the plane is smaller than the composition grid")
	var world_rect: Rect2 = gen_c.get_terrain_world_rect()
	var texel_world: float = world_rect.size.x / float(img.get_width())
	for probe_x in [0.0, 8.0, 22.0]:
		var tx := int(floor((probe_x - world_rect.position.x) / texel_world))
		var ty := int(floor((0.0 - world_rect.position.y) / texel_world))
		var centre := Vector2(world_rect.position.x + (tx + 0.5) * texel_world, world_rect.position.y + (ty + 0.5) * texel_world)
		var height_c: float = _h(gen_c, centre.x, centre.y)
		t.check_almost_eq(_claim(gen_c, 0, tx, ty), minf(height_c / 10.0, 1.0),
			"at x = %.0f the capped plane (%d texels, %d samples) carries the weight the height pass used (%.3f m / 10)" % [probe_x, img.get_width(), gen_c.get_grid().samples, height_c], 0.02)
	t.check_almost_eq(_claim(gen_c, 0, int(floor((22.0 - world_rect.position.x) / texel_world)), int(floor((0.0 - world_rect.position.y) / texel_world))), 0.0,
		"and 0 outside the field: no claim where no height", 0.02)

## X1-17 (card body) — each mask kind x domain_kind REGION / CORRIDOR / WHOLE_TERRAIN.
##
## Binding: the mask is evaluated over the FIELD's own pixel rect whatever the domain kind is, so
## every mask kind has to work on a region footprint, on a corridor band and on the whole grid.
## Broken shape: a mask kind that assumes the field's rect starts at (0,0) — a corridor field's
## mask would then land at the terrain origin instead of along the route.
## OwnerShape is exercised through its documented no-parent fallback ("keep everything"); Paint
## through a painted MASK canvas on a whole-terrain field (its weights are domain-agnostic).
func test_x1_17_every_mask_kind_works_under_all_three_domain_kinds() -> void:
	var labels := ["REGION", "CORRIDOR", "WHOLE"]
	var kinds := [TerrainTypes.DomainKind.REGION, TerrainTypes.DomainKind.CORRIDOR, TerrainTypes.DomainKind.WHOLE_TERRAIN]
	for i in labels.size():
		var label: String = labels[i]
		var f := _domain_field(kinds[i])
		# Region mask: passes at the probe, blocks when moved away.
		f.mask = _region_mask(Vector2(60, 60))
		var gen := build(make_generator(), [f])
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x region mask (pass): full height" % label)
		f.mask = _region_mask(Vector2(4, 4), Vector2(20, 20))
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 0.0, "%s field x region mask (block): the rect moved 20 m away" % label)
		# Path mask: the route runs through the probe, then away from it.
		var path_mask := TerrainMaskPath.new()
		path_mask.width = 12.0
		path_mask.falloff = null
		var route := Curve3D.new()
		route.add_point(Vector3(-30, 0, 0))
		route.add_point(Vector3(30, 0, 0))
		path_mask.curve = route
		f.mask = path_mask
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x path mask (pass): the route runs through the probe" % label)
		var away := Curve3D.new()
		away.add_point(Vector3(-30, 0, 20))
		away.add_point(Vector3(30, 0, 20))
		path_mask.curve = away
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 0.0, "%s field x path mask (block): the route moved 20 m away" % label)
		# Texture mask: white passes, black blocks.
		var tex_mask := TerrainMaskTexture.new()
		tex_mask.size = Vector2(60, 60)
		tex_mask.texture = _flat_texture(8, Color(1, 1, 1))
		f.mask = tex_mask
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x texture mask (pass): white" % label)
		tex_mask.texture = _flat_texture(8, Color(0, 0, 0))
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 0.0, "%s field x texture mask (block): black" % label)
		# Slope mask: flat ground passes a [0,5] band and fails a [20,90] band.
		var slope_mask := TerrainMaskSlope.new()
		slope_mask.min_degrees = 0.0
		slope_mask.max_degrees = 5.0
		slope_mask.softness_degrees = 0.0
		f.mask = slope_mask
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x slope mask (pass): the base is 0 deg" % label)
		slope_mask.min_degrees = 20.0
		slope_mask.max_degrees = 90.0
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 0.0, "%s field x slope mask (block): the base is not 20 deg" % label)
		# Elevation mask: the base is height 0.
		var elev_mask := TerrainMaskElevation.new()
		elev_mask.softness = 0.0
		elev_mask.min_height = -1.0
		elev_mask.max_height = 1.0
		f.mask = elev_mask
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x elevation mask (pass): the base is at 0" % label)
		elev_mask.min_height = 10.0
		elev_mask.max_height = 20.0
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 0.0, "%s field x elevation mask (block): nowhere near 10..20" % label)
		# OwnerShape as a FIELD mask has no region-shaped parent: it keeps the owner's whole domain.
		f.mask = TerrainMaskOwnerShape.new()
		gen.rebuild_now()
		t.check_almost_eq(_h(gen, 0, 0), 10.0, "%s field x owner-shape mask: no region parent -> keeps everything" % label)
	# Paint mask (MASK canvas): one whole-terrain field, the weights are domain-agnostic.
	var gen2 := make_generator()
	var canvas := TerrainPaintLayer.new()
	canvas.name = "X1Canvas"
	canvas.kind = TerrainPaintLayer.PaintKind.MASK
	gen2.add_child(canvas)
	var paint_mask := TerrainMaskPaint.new()
	paint_mask.layer_name = "X1Canvas"
	var painted := TerrainFieldNode.new()
	painted.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	painted.profile_height = 10.0
	painted.mask = paint_mask
	build(gen2, [painted])
	t.check_almost_eq(_h(gen2, 0, 0), 0.0, "unpainted canvas: the paint mask is 0 everywhere")
	gen2.paint_stamps(canvas, [stamp(BrushStamp.StrokeOp.MASK, Vector3.ZERO, 10.0, 1.0)])
	gen2.rebuild_now()
	t.check(settle(gen2), "settled after the stroke")
	t.check_almost_eq(_h(gen2, 0, 0), 10.0, "painted canvas: the mask is 1 inside the stroke")
	t.check_almost_eq(_h(gen2, 30, 0), 0.0, "and 0 outside it")

## A field of the given domain kind that covers the probe (0,0) with a hard edge.
func _domain_field(kind: int) -> TerrainFieldNode:
	if kind == TerrainTypes.DomainKind.CORRIDOR:
		return _corridor(12.0, 10.0, 0.0)
	var f := TerrainFieldNode.new()
	f.domain_kind = kind as TerrainTypes.DomainKind
	f.profile_height = 10.0
	f.region_size = Vector2(60, 60)
	f.domain_falloff = null
	return f

## X1-18 (card body) — corridor field x a moved Path3D x mask bounds.
##
## Binding: the corridor route is baked into the snapshot (`polyline`) and therefore into the plan
## signature; a moved Path3D must change that signature or `compose_reused` keeps the old ridge.
## The path mask's bounds are baked from the same route, so they must move with it.
## Broken shape: the field's route moves but the ridge stays (the signature does not carry the
## polyline), or the mask keeps its old bounds and clips the new route away.
func test_x1_18_moved_path_invalidates_the_corridor_signature_and_its_mask_bounds() -> void:
	var f := _corridor(12.0, 10.0, 0.0)
	var path: Path3D = f.get_child(0)
	var m := TerrainMaskPath.new()
	m.width = 24.0
	m.path_node = NodePath("Route")
	m.falloff = null
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "built: the ridge lies on z = 0")
	var grid = gen.get_grid()
	var before: String = PlanBuilder.build(gen, gen.composition_context(grid, [], [])).signature
	var mask_before: Rect2 = m.make_snapshot(_mask_context(gen, f)).bounds
	path.position = Vector3(0, 0, 20)
	path.force_update_transform()
	gen.rebuild_now()
	t.check(settle(gen), "settled after the move")
	var after: String = PlanBuilder.build(gen, gen.composition_context(grid, [], [])).signature
	t.check_not_eq(after, before, "the plan signature changed with the moved route")
	var mask_after: Rect2 = m.make_snapshot(_mask_context(gen, f)).bounds
	t.check_not_eq(mask_after, mask_before, "and the mask's bounds moved with it")
	t.check(mask_after.has_point(Vector2(0, 20)) and not mask_after.has_point(Vector2(0, 0)),
		"the mask now covers the new route and not the old one")
	t.check_almost_eq(_h(gen, 0, 20), 10.0, "the ridge followed the path")
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "the old ridge is gone")

## X1-19 (card body) — TerrainHeightmapNode x value_mode x elevation_min/max x domain_kind.
##
## Binding: Normalized maps the source's 0..1 into [elevation_min, elevation_max]; Meters passes the
## raw value through and ignores both. The domain decides how the source is projected:
## WHOLE_TERRAIN maps the full source over the full grid, REGION over the field's footprint.
## Broken shape: Meters still lerps into [min,max] (the two modes are one code path), or the REGION
## projection uses the whole-grid rectangle so the footprint shows the wrong window of the image.
func test_x1_19_heightmap_value_mode_range_and_domain_projection() -> void:
	var image := make_ramp_image(Vector2i(65, 65), 1.0)  # 0 at (0,0) .. 1 at (64,64)
	var whole := TerrainHeightmapNode.new()
	whole.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	whole.blend_mode = TerrainTypes.BlendMode.REPLACE
	whole.source_texture = ImageTexture.create_from_image(image)
	whole.elevation_min = 0.0
	whole.elevation_max = 64.0
	var gen := build(make_generator(), [whole])
	t.check_almost_eq(_h(gen, -32, -32), 0.0, "whole terrain, normalized 0..64: the source's 0 corner maps to 0")
	t.check_almost_eq(_h(gen, 0, 0), 32.0, "...its 0.5 centre to 32")
	t.check_almost_eq(_h(gen, 31, 31), 63.0, "...and the last sample to 64 * 63/64", 0.2)
	whole.elevation_min = 10.0
	whole.elevation_max = 20.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "elevation_min/max re-map the same 0..1 source: the centre is 15")
	whole.value_mode = 1  # Meters
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.5, "Meters passes the raw sample (0.5) through and ignores the range")
	# The same image as a REGION field: the source is projected over the FOOTPRINT, not the grid.
	var regional := TerrainHeightmapNode.new()
	regional.domain_kind = TerrainTypes.DomainKind.REGION
	regional.region_shape = TerrainTypes.RegionShape.RECTANGLE
	regional.region_size = Vector2(40, 40)
	regional.domain_falloff = null
	regional.blend_mode = TerrainTypes.BlendMode.REPLACE
	regional.source_texture = ImageTexture.create_from_image(image)
	regional.elevation_min = 0.0
	regional.elevation_max = 64.0
	var gen2 := build(make_generator(), [regional])
	t.check_almost_eq(_h(gen2, 0, 0), 32.0, "region: the footprint centre reads the source centre")
	t.check_almost_eq(_h(gen2, 19, 19), 62.4, "region: the footprint corner reads the source's (0.975, 0.975)", 0.3)
	t.check_almost_eq(_h(gen2, -21, 0), 0.0, "region: outside the footprint the terrain is base height")

## X1-20 (card body) — two overlapping masked fields whose mask weights sum above 1.
##
## Binding: field weights are independent — two ADD fields each with a weight-1 mask add twice, so
## the composite is the SUM, not the max. That is documented ("siblings blend in tree order"); what
## must not happen is a silent clamp to 1, which would make the second field vanish under the first.
## Broken shape: the composer clamps the accumulated weight to 1, or the second field's mask is
## evaluated against the first field's output instead of the shared pre-field composite.
func test_x1_20_two_overlapping_masked_fields_sum_above_one() -> void:
	var a := _hard_field(10.0, Vector2(40, 40))
	a.mask = _region_mask(Vector2(60, 60))
	var b := _hard_field(5.0, Vector2(40, 40))
	b.mask = _region_mask(Vector2(20, 20))
	var gen := build(make_generator(), [a, b])
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "both masks are 1 at the centre: the heights ADD (10 + 5), the weights sum to 2")
	var r := _recompose(gen)
	t.check_almost_eq(_blend_weight(r, a, 0, 0), 1.0, "field A blended with weight 1")
	t.check_almost_eq(_blend_weight(r, b, 0, 0), 1.0, "field B too — the sum is 2, and nothing clamps it")
	t.check_almost_eq(_h(gen, 15, 0), 10.0, "x = 15 is inside A's mask only (B's is ±10 m)")
	t.check_almost_eq(_h(gen, 25, 0), 0.0, "x = 25 is outside both fields (A's circle is r = 20)")

## X1-21 (card body) — a masked field inside a group: space LOCAL vs GROUP x the group's strength.
##
## Binding: inside a group every child writes into the SAME group composite (`own == group`), so
## `space` is inert there; the group's `strength` scales the heights but NOT the coverage, so the
## group's recorded weight stays what its mask let through while the geometry moved by the strength.
## The children's masks gate the geometry their own children add; a group's own `mask` (IX23) gates
## the composite AS A WHOLE, because it multiplies the group's coverage.
## Broken shape: a LOCAL child of a group bypasses the group composite (it would then not be scaled
## by the group's strength), or the group strength leaks into the children's weights.
func test_x1_21_masked_field_in_a_group_is_scaled_by_the_group_not_by_its_space() -> void:
	var group := TerrainFieldGroup.new()
	var a := _hard_field(10.0, Vector2(40, 40))
	var b := _hard_field(5.0, Vector2(40, 40))
	b.mask = _region_mask(Vector2(30, 30))
	group.add_child(a)
	group.add_child(b)
	var gen := build(make_generator(), [group])
	t.check("mask" in group, "TerrainFieldGroup carries a mask of its own (IX23)")
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "both children inside their masks: the group composite adds them")
	t.check_almost_eq(_h(gen, 17, 0), 10.0, "x = 17 is outside B's 30 m mask (±15 m) but inside A's r = 20: only A")
	group.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 7.5, "group strength 0.5 halves the composite")
	t.check_almost_eq(_h(gen, 17, 0), 5.0, "...including the single-child part")
	var r := _recompose(gen)
	t.check_almost_eq(_blend_weight(r, group, 0, 0), 1.0, "the group's recorded weight stays 1 while the height moved half")
	b.space = TerrainTypes.Space.LOCAL
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 7.5, "space LOCAL on a GROUP child composes identically (own == group inside a group)")
	t.check_almost_eq(_h(gen, 17, 0), 5.0, "...at the masked-out probe too")
	# The group's OWN mask: it multiplies the coverage, so it gates the whole composite.
	group.strength = 1.0
	var gate := _region_mask(Vector2(40, 40))
	gate.strength = 0.5
	group.mask = gate
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 7.5, "a group mask at 0.5 halves the composite (15 -> 7.5)")
	t.check_almost_eq(_h(gen, 17, 0), 5.0, "...and the single-child part (10 -> 5.0)")
	t.check_almost_eq(_blend_weight(_recompose(gen), group, 0, 0), 0.5,
		"and the group's recorded weight is the mask value, not the children's")
