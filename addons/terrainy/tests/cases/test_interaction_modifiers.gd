extends "res://addons/terrainy/tests/framework/test_case.gd"

## X3 — interaction sweep: modifiers x space x mask x bands.
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x3.md (rows X3-01..X3-15) plus the rows the card
## body names on top of it (each of the five classes in each of the three spaces, two modifiers on
## one owner in both orders, the thread-count parity at a cell of 0.3, the chunk border, the flatten
## target modes and the cap members).
##
## Every case puts BOTH members in the same scene and asserts an OBSERVABLE effect: a composed
## height read from the final map at a grid SAMPLE (`get_final_map().get_at()`, never
## `get_height_at()`, which is bilinear and would smear a one-sample footprint over three), a
## whole-map sample comparison (`PackedFloat32Array` element by element, counted, never a hash of
## bytes), the plan's unit count, or the identity of the map object a rebuild produced.
##
## The map a modifier touches is picked by `space` (composer.gd:154-169):
##   LOCAL  -> the OWNER unit's own map (a field's own map is a DELTA over the enclosing composite)
##   GROUP  -> the nearest group composite (the terrain composite at the root), after the owner
##             landed, i.e. the map already carries the owner's height
##   GLOBAL -> plan.post, on the whole-terrain composite after the entire tree
## and the weight it applies is `clamp(strength) * mask.weights` (modifier_snapshot.gd:86-103).
##
## The fixture is always `make_generator()` (64 cells over 64 m = 1 m cells, origin -32,-32, 65
## samples per side) unless a case says otherwise, so no case ever exceeds the 256-cell budget.
## Cell 0.3 comes from `make_generator(128, 38.4)`.

const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const HeightRange = preload("res://addons/terrainy/gen/eval/height_range.gd")

# =================================================================================================
# fixtures
# =================================================================================================

## Linear falloff, 0 at the domain edge -> 1 at the centre: the weight is `e` exactly, so a
## composed height can be written down as a function of the distance from the centre.
func _linear_falloff() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1.0, 1.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

## RECTANGLE region field with a HARD domain edge: weight is exactly `strength` inside and 0
## outside, so the composed height is `height` inside and the base height outside.
func _hard_field(height: float, size: float, pos: Vector3 = Vector3.ZERO,
		mode: int = TerrainTypes.BlendMode.ADD) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.REGION
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(size, size)
	f.domain_falloff = null
	f.profile_height = height
	f.blend_mode = mode
	f.position = pos
	return f

## The same box with the linear falloff: composed = height * (1 - max(|x|,|z|) / (size/2)).
func _soft_field(height: float, size: float, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := _hard_field(height, size, pos)
	f.domain_falloff = _linear_falloff()
	return f

## A WHOLE_TERRAIN field: exact constant height over the entire grid.
func _whole(height: float, mode: int = TerrainTypes.BlendMode.ADD) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	f.blend_mode = mode
	return f

## Hard-edged RECTANGLE mask (no falloff), centred on [param offset] in the owner's frame.
func _rect_mask(size: Vector2, offset: Vector2 = Vector2.ZERO) -> TerrainMaskRegion:
	var m := TerrainMaskRegion.new()
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	m.size = size
	m.offset = offset
	m.falloff = null
	return m

## Hard elevation gate (`softness = 0`: no smoothing, so a sample is in or out).
func _elev_mask(low: float, high: float) -> TerrainMaskElevation:
	var m := TerrainMaskElevation.new()
	m.min_height = low
	m.max_height = high
	m.softness = 0.0
	return m

func _clamp_max(maximum: float) -> TerrainClampModifier:
	var c := TerrainClampModifier.new()
	c.use_min = false
	c.use_max = true
	c.max_height = maximum
	return c

func _clamp_range(low: float, high: float) -> TerrainClampModifier:
	var c := TerrainClampModifier.new()
	c.use_min = true
	c.use_max = true
	c.min_height = low
	c.max_height = high
	return c

func _terra_mod(step: float, smoothness: float = 0.0, offset: float = 0.0) -> TerrainTerraceModifier:
	var m := TerrainTerraceModifier.new()
	m.step_height = step
	m.smoothness = smoothness
	m.step_offset = offset
	return m

func _smooth_mod(radius: float, iterations: int = 1) -> TerrainSmoothModifier:
	var m := TerrainSmoothModifier.new()
	m.radius = radius
	m.iterations = iterations
	return m

func _remap_mod(in_min: float, in_max: float, out_min: float, out_max: float) -> TerrainRemapModifier:
	var m := TerrainRemapModifier.new()
	m.input_min = in_min
	m.input_max = in_max
	m.output_min = out_min
	m.output_max = out_max
	return m

## ABSOLUTE-target flatten: pulls the map to [param height] inside a hard-edged footprint.
func _flatten_mod(height: float, size: Vector2 = Vector2(20, 20),
		shape: int = TerrainTypes.RegionShape.RECTANGLE, pos: Vector3 = Vector3.ZERO) -> TerrainFlattenModifier:
	var f := TerrainFlattenModifier.new()
	f.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	f.target_height = height
	f.footprint_shape = shape
	f.footprint_size = size
	f.falloff = null
	f.position = pos
	return f

# =================================================================================================
# observation
# =================================================================================================

func _sample_of(gen: TerrainGenerator, x: float, z: float) -> Vector2i:
	var grid = gen.get_grid()
	return Vector2i(int(round((x - grid.origin.x) / grid.cell)), int(round((z - grid.origin.y) / grid.cell)))

## Composed (generator-local) height at the grid sample nearest a world XZ.
func _h(gen: TerrainGenerator, x: float, z: float) -> float:
	var p := _sample_of(gen, x, z)
	return gen.get_final_map().get_at(p.x, p.y)

## Plan + composer for the generator's CURRENT subtree, composed with [param threads] passes.
## Deterministic; the plan scan is what the rebuild would use.
func _compose(gen: TerrainGenerator, threads: int = 1) -> Dictionary:
	var grid = gen.get_grid()
	var plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var composer = Composer.new()
	composer.worker_threads = threads
	var out = composer.compose(plan, grid, gen.base_height, gen.min_height, gen.max_height)
	return {"plan": plan, "composer": composer, "map": out, "grid": grid}

## How many samples of two equal-length buffers differ, plus the worst difference.
## Bit exactness is judged here, element by element: a hash cannot tell "one sample moved" from
## "the whole map is a permutation", and this file needs the count for its failure messages.
func _diff(a: PackedFloat32Array, b: PackedFloat32Array) -> Dictionary:
	var count := mini(a.size(), b.size())
	var differing := 0
	var worst := 0.0
	var first := -1
	for i in count:
		if a[i] != b[i]:
			differing += 1
			if first < 0:
				first = i
			worst = maxf(worst, absf(a[i] - b[i]))
	return {"differing": differing + absi(a.size() - b.size()), "worst": worst,
		"first": first, "size": count}

## Number of distinct values in a buffer, grouped with a tolerance.
func _distinct(data: PackedFloat32Array, tolerance: float = 0.001) -> int:
	var buckets := PackedFloat32Array()
	for v in data:
		var found := false
		for bucket in buckets:
			if absf(bucket - v) <= tolerance:
				found = true
				break
		if not found:
			buckets.append(v)
	return buckets.size()

## True when [param data] only holds values of the form `offset + k * step` (within tolerance).
func _on_lattice(data: PackedFloat32Array, step: float, offset: float, tolerance: float = 0.002) -> int:
	var off := 0
	for v in data:
		var k: float = (v - offset) / step
		if absf(k - roundf(k)) > tolerance:
			off += 1
	return off

# =================================================================================================
# X3-01 — mask.invert x the pass-bounds clip
# =================================================================================================

## X3-01 — `TerrainModifier.mask` x `TerrainMaskResource.invert` x the mask-bounds clip.
##
## Binding: `ModifierSnapshot.apply` narrows the pass to `mask.bounds` ONLY when `not mask.invert`
## (modifier_snapshot.gd:80-83) — but a modifier with its own footprint (`has_bounds`, i.e. a
## flatten) is clipped by the FOOTPRINT first and the mask branch is the `elif`, so an inverted
## mask cannot widen a flatten's pass at all.
## Broken shape: if the clip were applied to an inverted mask, the modifier would silently stop
## outside the mask rect (the effect would be 1 everywhere except where the author masked it out);
## if the footprint did not win, an inverted mask would drag a flatten over the whole terrain.
func test_x3_01_inverted_mask_clips_a_clamp_but_cannot_widen_a_flatten() -> void:
	# A 10 m whole-terrain field and a 6 m rect mask centred on the origin. Inverted, the mask is
	# 0 inside those 6 m and 1 everywhere else.
	var mask := _rect_mask(Vector2(6, 6))
	mask.invert = true
	var clamp_mod := _clamp_max(2.0)
	clamp_mod.mask = mask
	var gen := build(make_generator(), [_whole(10.0), clamp_mod])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "inside the inverted mask the weight is 0: untouched", 0.01)
	t.check_almost_eq(_h(gen, 20, 0), 2.0, "outside the mask bounds the pass still runs (clip skipped)", 0.01)
	t.check_almost_eq(_h(gen, 20, 20), 2.0, "and in the far corner", 0.01)
	t.check_almost_eq(_h(gen, -31, 31), 2.0, "and at the last sample", 0.01)

	# The non-inverted mask keeps the fast path: the pass is confined to its bounds, everything
	# outside the 6 m rect is untouched.
	mask.invert = false
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "non-inverted: clamped inside the mask", 0.01)
	t.check_almost_eq(_h(gen, 20, 0), 10.0, "non-inverted: untouched outside", 0.01)

	# Same inverted mask on a flatten: `has_bounds` wins, so the pass is the 6 m footprint and the
	# inverted mask zeroes it inside -> the flatten cannot reach outside its own footprint.
	mask.invert = true
	var flat := _flatten_mod(0.0, Vector2(6, 6))
	flat.mask = mask
	var gen2 := build(make_generator(), [_whole(10.0), flat])
	t.check_almost_eq(_h(gen2, 0, 0), 10.0, "flatten: the inverted mask zeroes the footprint centre", 0.01)
	t.check_almost_eq(_h(gen2, 20, 0), 10.0, "flatten: the footprint clip blocks the spill the clamp showed", 0.01)
	# And the pass really is footprint-sized: un-invert it and the footprint (only) is pulled down.
	mask.invert = false
	gen2.rebuild_now()
	t.check_almost_eq(_h(gen2, 0, 0), 0.0, "flatten: the footprint centre reaches the target", 0.01)
	t.check_almost_eq(_h(gen2, 20, 0), 10.0, "flatten: one cell outside the footprint is untouched", 0.01)

# =================================================================================================
# X3-02 — which map a modifier's mask reads
# =================================================================================================

## X3-02 — `TerrainModifier.mask` (`TerrainMaskElevation`) x `TerrainModifier.space`.
##
## Binding: a LOCAL modifier is applied to the owner's OWN map — for an ADD field that map holds
## the profile as a DELTA over the composite (`_apply_field` passes `h` as the mask's `dest`,
## composer.gd:233) — while a GROUP modifier is applied to the composite, which already carries
## the field's height (`_apply_unit(child, group, ...)`, composer.gd:253). The same elevation band
## therefore matches in one space and not in the other.
## Broken shape: the LOCAL mask reading the composite (then the 10 m band would match and the
## local modifier would fire), or the GROUP mask reading the field's delta (then it would fire
## where the author see the *terrain* height instead).
func test_x3_02_a_local_modifier_mask_reads_the_delta_a_group_modifier_mask_the_composite() -> void:
	# base 3 m, one ADD field contributing 10 m: the composite is 13 m, the field's own map is 10 m.
	# The band [9,11] contains the DELTA and not the composite; [12,14] contains the composite only.
	var mk := func(space: int, band_low: float, band_high: float) -> TerrainGenerator:
		var field := _hard_field(10.0, 60.0)
		var mod := _clamp_max(6.0)
		mod.space = space
		mod.mask = _elev_mask(band_low, band_high)
		field.add_child(mod)
		var g := make_generator(64, 64.0, func(gen: TerrainGenerator): gen.base_height = 3.0)
		return build(g, [field])

	var local_delta_band := mk.call(TerrainTypes.Space.LOCAL, 9.0, 11.0)
	t.check_almost_eq(_h(local_delta_band, 0, 0), 9.0,
		"LOCAL + band [9,11]: the mask sees the 10 m delta, clamps it to 6 -> 3 + 6", 0.01)
	var group_delta_band := mk.call(TerrainTypes.Space.GROUP, 9.0, 11.0)
	t.check_almost_eq(_h(group_delta_band, 0, 0), 13.0,
		"GROUP + the same band: the mask sees the 13 m composite, does not match -> untouched", 0.01)

	var local_abs_band := mk.call(TerrainTypes.Space.LOCAL, 12.0, 14.0)
	t.check_almost_eq(_h(local_abs_band, 0, 0), 13.0,
		"LOCAL + band [12,14]: the delta is 10, not in the band -> untouched", 0.01)
	var group_abs_band := mk.call(TerrainTypes.Space.GROUP, 12.0, 14.0)
	t.check_almost_eq(_h(group_abs_band, 0, 0), 6.0,
		"GROUP + band [12,14]: the composite is 13, matches -> the pass clamps the composite itself to 6", 0.01)

# =================================================================================================
# X3-03 — LOCAL x flatten ABSOLUTE and the datum rebase
# =================================================================================================

## X3-03 — `TerrainModifier.space = LOCAL` x `TerrainFlattenModifier.target_mode = ABSOLUTE`.
##
## Binding: the target height is a WORLD height, while a LOCAL modifier under an ADD field writes
## into a map that holds a DELTA over the enclosing composite. `_apply_modifier` rebases with
## `offset = -level` sampled from the datum at the modifier's centre (composer.gd:171-182), so the
## plane the gizmo draws is the plane the terrain lands on.
## Broken shape: no rebase -> the delta is set to the absolute target, and the composed height
## becomes `composite_before + target` (10 m too high under a 10 m field), which is exactly the
## "flatten sits a field-height above the handle" bug.
func test_x3_03_a_local_flatten_targets_the_world_height_under_a_field_and_at_the_root() -> void:
	# Root: the flatten writes into the composite itself (no datum), the footprint centre is exact.
	var root := build(make_generator(), [_whole(10.0), _flatten_mod(4.0, Vector2(12, 12))])
	t.check_almost_eq(_h(root, 0, 0), 4.0, "at the root the footprint centre sits on the target", 0.01)
	t.check_almost_eq(_h(root, 20, 20), 10.0, "and the rest of the terrain is untouched", 0.01)

	# Under an ADD field of 10 m, space LOCAL: same target, same world Y at the footprint centre.
	var field := _hard_field(10.0, 60.0)
	var inside := _flatten_mod(4.0, Vector2(12, 12))
	inside.space = TerrainTypes.Space.LOCAL
	field.add_child(inside)
	var under := build(make_generator(), [field])
	t.check_almost_eq(_h(under, 20, 20), 10.0, "the field itself composes 10 m away from the footprint", 0.01)
	t.check_almost_eq(_h(under, 0, 0), 4.0,
		"LOCAL flatten under a 10 m field: still 4 m, not 10 + 4 (datum rebased)", 0.02)
	# And without the rebase it would have been 14: assert that the two are genuinely different
	# numbers, i.e. the check above is not satisfied by the unbaked value.
	t.check_not_eq(_h(under, 0, 0), 14.0, "the un-rebased shape (composite + target) is excluded")

# =================================================================================================
# X3-04 — strength x mask.strength
# =================================================================================================

## X3-04 — `TerrainModifier.strength` (clamped 0..1) x `TerrainMaskResource.strength` (0..1).
##
## Binding: the applied weight is `clampf(modifier.strength, 0, 1)` (modifier_snapshot.gd:88) times
## `mask.weights`, and the mask already has its own `strength` folded in and clamped
## (mask_snapshot.gd:88-96). Two 0.5s therefore compose to 0.25, and `strength = 2` is clamped to 1
## even though a FIELD's `strength` export goes to 2.
## Broken shape: a product that is not clamped per member (0.5 * 0.5 = 0.25 vs 0.5), or a modifier
## strength that reaches the field's 0..2 range (2.0 would double the applied delta).
func test_x3_04_modifier_strength_and_mask_strength_multiply_and_clamp_separately() -> void:
	# 10 m field, a clamp that would take it to 0: the applied delta is 10 * weight.
	var mk := func(mod_strength: float, mask_strength: float) -> float:
		var mod := _clamp_max(0.0)
		mod.strength = mod_strength
		var mask := _rect_mask(Vector2(60, 60))
		mask.strength = mask_strength
		mod.mask = mask
		var g := build(make_generator(), [_whole(10.0), mod])
		return _h(g, 0, 0)
	t.check_almost_eq(mk.call(1.0, 1.0), 0.0, "full weights: the clamp reaches 0", 0.01)
	t.check_almost_eq(mk.call(1.0, 0.5), 5.0, "modifier 1 x mask 0.5 -> half the delta", 0.01)
	t.check_almost_eq(mk.call(0.5, 1.0), 5.0, "modifier 0.5 x mask 1 -> half the delta", 0.01)
	t.check_almost_eq(mk.call(0.5, 0.5), 7.5, "0.5 x 0.5 -> a quarter of the delta", 0.01)
	# The export ranges: both members clamp at 1. The mask clamps in its setter, the modifier in
	# its setter AND again in the snapshot.
	var mod_two := _clamp_max(0.0)
	mod_two.strength = 2.0
	t.check_almost_eq(mod_two.strength, 1.0, "TerrainModifier.strength clamps to 1", 0.0001)
	var mask_two := _rect_mask(Vector2(60, 60))
	mask_two.strength = 2.0
	t.check_almost_eq(mask_two.strength, 1.0, "TerrainMaskResource.strength clamps to 1", 0.0001)
	var field := _whole(10.0)
	field.strength = 2.0
	t.check_almost_eq(field.strength, 2.0, "a FIELD's strength keeps the 0..2 export range", 0.0001)

# =================================================================================================
# X3-05 — smooth radius vs cell: the one-sample kernel
# =================================================================================================

## X3-05 — `TerrainSmoothModifier.radius` x `cell_size`.
##
## Binding: `HMap.blurred` uses `r = maxi(int(round(radius / cell)), 1)` (hmap.gd:115), so every
## radius below half a cell collapses onto the SAME one-sample kernel: 0.1 m and 0.4 m on 1 m cells
## are the identical operator, and the 0.1 m export minimum cannot be expressed.
## Broken shape: a radius that scales the result below half a cell (0.1 != 0.4), or a radius that
## rounds to 0 and leaves the map untouched. A LOCAL modifier also shapes the field's OWN map,
## which holds the PROFILE — the domain falloff lives in the weight map — so a smooth on a field
## with a flat profile and a curved domain blurs a constant and changes nothing; the fixture
## carries a relief layer for exactly that reason.
func test_x3_05_any_radius_below_half_a_cell_is_the_same_one_sample_kernel() -> void:
	var scene := func(radius: float, smooth: bool) -> TerrainGenerator:
		var f := _soft_field(10.0, 60.0)
		var rel := TerrainReliefSource.new()
		rel.weight = 4.0
		rel.noise_seed = 5
		f.relief_layers = [rel]
		if smooth:
			var mod := _smooth_mod(radius, 1)
			mod.space = TerrainTypes.Space.LOCAL
			f.add_child(mod)
		return build(make_generator(), [f])
	var plain := scene.call(0.0, false)
	var tiny := scene.call(0.1, true)
	var near := scene.call(0.4, true)
	var wide := scene.call(2.0, true)
	var a: PackedFloat32Array = tiny.get_final_map().data
	var b: PackedFloat32Array = near.get_final_map().data
	var c: PackedFloat32Array = wide.get_final_map().data
	var unmodified: PackedFloat32Array = plain.get_final_map().data
	t.check_eq(_diff(a, b).differing, 0, "radius 0.1 and 0.4 m produce the identical map (one sample)")
	t.check(_diff(a, c).differing > 0, "radius 2.0 m is a different kernel")
	# It is not a no-op either: the one-sample kernel has to move samples, or the parity above
	# would be the parity of two nothing-happened runs.
	t.check(_diff(unmodified, a).differing > 0,
		"the one-sample kernel changes the map (%d samples)" % _diff(unmodified, a).differing)
	# The cap binds at the other end too: the export range is 0.1..64, so 100 m is not expressible.
	var huge := _smooth_mod(100.0, 1)
	t.check_almost_eq(huge.radius, 64.0, "radius clamps to the export maximum of 64 m", 0.0001)

# =================================================================================================
# X3-06 — smooth iterations x worker threads (bit exact)
# =================================================================================================

## X3-06 — `TerrainSmoothModifier.iterations` x `compose_worker_threads()`.
##
## Binding: the blur bands the horizontal pass over ROWS of its buffer and the vertical pass over
## COLUMNS, and with `iterations >= 2` the second pass reads what the first wrote — so the banding
## only stays neutral if the vertical pass owns whole columns of the row buffer.
## Broken shape: a column band reading a row another band is still writing -> a few samples differ,
## and which ones depends on OS.get_processor_count().
func test_x3_06_the_blur_is_bit_identical_across_worker_thread_counts() -> void:
	var f := _soft_field(10.0, 60.0)
	var rel := TerrainReliefSource.new()
	rel.weight = 3.0
	rel.noise_seed = 7
	f.relief_layers = [rel]
	var mod := _smooth_mod(3.0, 4)
	mod.space = TerrainTypes.Space.LOCAL
	f.add_child(mod)
	var gen := build(make_generator(), [f])
	var serial: PackedFloat32Array = _compose(gen, 1)["map"].data
	# The modifier must actually move samples, or every parity below is the parity of two no-ops.
	var ref_f := _soft_field(10.0, 60.0)
	var ref_rel := TerrainReliefSource.new()
	ref_rel.weight = 3.0
	ref_rel.noise_seed = 7
	ref_f.relief_layers = [ref_rel]
	var ref_gen := build(make_generator(), [ref_f])
	var unblurred: PackedFloat32Array = _compose(ref_gen, 1)["map"].data
	t.check(_diff(unblurred, serial).differing > 0,
		"the blur changed %d samples" % _diff(unblurred, serial).differing)
	for threads in [2, 8]:
		var banded: PackedFloat32Array = _compose(gen, threads)["map"].data
		var d := _diff(serial, banded)
		t.check_eq(d.differing, 0, "4 iterations, %d threads: %d of %d samples differ (worst %.9f)"
			% [threads, d.differing, serial.size(), d.worst])
	# And the same for a single iteration, so the parity is not an artefact of the band running
	# only once (rows / 8 > 1 on a 65-sample grid either way).
	mod.iterations = 1
	var serial1: PackedFloat32Array = _compose(gen, 1)["map"].data
	for threads in [2, 8]:
		var d := _diff(serial1, _compose(gen, threads)["map"].data)
		t.check_eq(d.differing, 0, "1 iteration, %d threads: %d samples differ" % [threads, d.differing])

# =================================================================================================
# X3-07 — terrace lattice and the bilinear read
# =================================================================================================

## X3-07 — `TerrainTerraceModifier.step_height` x `step_offset`.
##
## Binding: risers land on `offset + k * step` (`_terrace`: `n = (h - offset) / step`, modifier_
## snapshot.gd:264-273), and `get_height_at()` is BILINEAR over the composed map, so a riser
## between two samples reads as a slope there while the map itself holds the step.
## Broken shape: an offset applied to the output instead of the input (`q * step` with the offset
## added outside would be right, but `q * step + offset` with a level computed from an un-offset h
## puts the risers half a step off), or a terrace that quantizes the normalized height like the
## old chunk-local 0.7 op did (risers would move when the map maximum moves).
func test_x3_07_the_terrace_lattice_follows_step_offset_and_the_map_holds_the_riser() -> void:
	# A 10 m pyramid over the whole terrain: h = 10 - 10 * max(|x|,|z|) / 32 at cell 1 m.
	var scene := func(step: float, offset: float) -> TerrainGenerator:
		var f := _soft_field(10.0, 64.0)
		# Quantize the blended pyramid, not the flat profile before falloff.
		var terrace := _terra_mod(step, 0.0, offset)
		terrace.space = TerrainTypes.Space.GROUP
		f.add_child(terrace)
		return build(make_generator(), [f])
	var plain := build(make_generator(), [_soft_field(10.0, 64.0)])
	t.check_almost_eq(_h(plain, 0, 0), 10.0, "the pyramid apex is 10 m", 0.01)
	t.check_almost_eq(_h(plain, -8, 0), 7.5, "and 7.5 m at x = -8 (10 - 10*8/32)", 0.01)

	var t0 := scene.call(2.0, 0.0)
	var data0: PackedFloat32Array = t0.get_final_map().data
	t.check_eq(_distinct(data0, 0.002), 6, "step 2 m over 0..10 m gives six levels")
	t.check_eq(_on_lattice(data0, 2.0, 0.0), 0, "every sample sits on 0 + k*2")
	t.check_almost_eq(_h(t0, -8, 0), 6.0, "7.5 m falls back to the 6 m level", 0.01)
	t.check_almost_eq(_h(t0, 0, 0), 10.0, "a value exactly on the lattice is unchanged", 0.01)

	# offset 1: the lattice is 1 + k*2, so 7.5 m -> 7 m and the apex 10 m -> 9 m.
	var t1 := scene.call(2.0, 1.0)
	t.check_almost_eq(_h(t1, -8, 0), 7.0, "offset 1 shifts the lattice: 7.5 -> 7", 0.01)
	t.check_almost_eq(_h(t1, 0, 0), 9.0, "and the 10 m apex -> 9", 0.01)
	t.check_eq(_on_lattice(t1.get_final_map().data, 2.0, 1.0), 0, "every sample sits on 1 + k*2")

	# offset 2: (7.5 - 2) / 2 = 2.75 -> level 2 -> 6 m; (10 - 2)/2 = 4 -> 10 m (on the lattice).
	var t2 := scene.call(2.0, 2.0)
	t.check_almost_eq(_h(t2, -8, 0), 6.0, "offset 2: 7.5 -> 2*2 + 2 = 6", 0.01)
	t.check_almost_eq(_h(t2, 0, 0), 10.0, "offset 2: 10 m is on the lattice again", 0.01)

	# The riser is a step in the MAP and a slope through get_height_at(): the two samples either
	# side of the 10 m / 8 m riser are exact, and the bilinear read between them is not a level.
	var d0: PackedFloat32Array = t0.get_final_map().data
	var grid0 = t0.get_grid()
	var apex_i: int = 32 * grid0.samples + 32
	t.check_almost_eq(d0[apex_i], 10.0, "the map holds the 10 m level at the apex", 0.01)
	t.check_almost_eq(d0[apex_i + 1], 8.0, "and the 8 m level one sample out", 0.01)
	var mid: float = t0.get_height_at(Vector3(0.5, 0, 0))
	t.check_almost_eq(mid, 9.0, "get_height_at halfway across the riser reads 9 m, a value no sample holds", 0.01)
	t.check_eq(_distinct(d0, 0.002), 6, "the map itself has no in-between values")

# =================================================================================================
# X3-08 — terrace smoothness
# =================================================================================================

## X3-08 — `TerrainTerraceModifier.smoothness` x `step_height`.
##
## Binding: `q += smoothstep01(1 - smoothness, 1, frac)` (modifier_snapshot.gd:271-272): the riser
## is the last `smoothness` fraction of each step, ramped by a smoothstep.
## Broken shape: `smoothness = 1` treated as an identity. It is NOT one — `smoothstep01(0, 1, f)`
## is `f*f*(3-2f)`, not `f`, so `smoothness = 1` warps every step into an S-curve that is up to
## 0.096 * step away from the input. There is no way to switch the terrace off except
## `step_height <= 0.0001`.
func test_x3_08_terrace_smoothness_warps_each_step_and_never_becomes_an_identity() -> void:
	var scene := func(smoothness: float) -> TerrainGenerator:
		var f := _soft_field(10.0, 64.0)
		var terrace := _terra_mod(2.0, smoothness, 0.0)
		terrace.space = TerrainTypes.Space.GROUP
		f.add_child(terrace)
		return build(make_generator(), [f])
	var hard := scene.call(0.0)
	var half := scene.call(0.5)
	var full := scene.call(1.0)
	t.check_eq(_distinct(hard.get_final_map().data, 0.002), 6, "smoothness 0: exactly the six levels")
	t.check(_distinct(half.get_final_map().data, 0.002) > 6, "smoothness 0.5: risers carry extra values")
	var ref: PackedFloat32Array = build(make_generator(), [_soft_field(10.0, 64.0)]).get_final_map().data
	var d_full := _diff(full.get_final_map().data, ref)
	t.check(d_full.differing > 0,
		"smoothness 1 is NOT an identity: %d of %d samples differ from the unmodified ramp"
			% [d_full.differing, d_full.size])
	# The warp is bounded by the step: the S-curve moves a fraction f by at most 1/6 of a step.
	t.check(d_full.worst <= 2.0 / 6.0 + 0.001,
		"and the deviation stays inside one step (worst %.4f m for a 2 m step)" % d_full.worst)
	t.check(d_full.worst > 0.1, "but it is a real warp, not a rounding difference (%.4f m)" % d_full.worst)
	# smoothness does not move the riser LATTICE: at 7.5 m (frac = 0.25) the hard step gives the
	# 2 m level, the full ramp keeps 0.25 of the step (2 + 2*smoothstep(0.25) = 2.3125).
	t.check_almost_eq(_h(hard, -8, 0), 6.0, "hard step at 7.5 m -> the 6 m level (frac 0.75, not ramped)", 0.01)
	t.check_almost_eq(_h(full, -8, 0), 6.0 + 2.0 * 0.75 * 0.75 * (3.0 - 2.0 * 0.75),
		"full ramp at 7.5 m: 6 + 2 * smoothstep(0.75) = 6.84375", 0.01)
	t.check_almost_eq(_h(hard, -24, 0), 2.0, "hard step at 2.5 m -> the 2 m level", 0.01)
	t.check_almost_eq(_h(full, -24, 0), 2.3125, "full ramp at 2.5 m: 2 + 2 * smoothstep(0.25)", 0.01)

# =================================================================================================
# X3-09 / X3-10 — clamp: inverted range and an unused bound
# =================================================================================================

## X3-09 — `TerrainClampModifier.use_min/use_max` x an inverted `min_height > max_height` pair.
##
## Binding: the modifier's row pass and the GENERATOR's own clamp read one author range. Both call
## `HeightRange.normalised(min, max)`, which normalises a swapped pair, so `use_max` caps at the
## LARGER of the two numbers and `use_min` floors at the smaller one — never the other way round.
## Broken shape: two readings of one typo (the modifier flattening the region to 0 m, i.e. the
## author's `max_height` field, while the generator's clamp leaves 5 m alone), or a
## `clampf(t, lo, hi)` call, which is non-monotonic and would leave samples outside both bounds.
func test_x3_09_an_inverted_clamp_range_flattens_to_max_height_not_min_height() -> void:
	# base 5, the field adds 0: the composite is 5 m flat inside the clamp's whole-grid pass, and
	# the normalised band [0, 10] leaves it at 5 whichever of the two flags is on.
	var mk := func(use_max: bool, use_min: bool, base: float) -> TerrainGenerator:
		var mod := _clamp_range(10.0, 0.0)
		mod.use_max = use_max
		mod.use_min = use_min
		var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.base_height = base)
		return build(gen, [_whole(0.0, TerrainTypes.BlendMode.ADD), mod])
	for flags in [[true, true], [true, false], [false, true], [false, false]]:
		var mid: TerrainGenerator = mk.call(flags[0], flags[1], 5.0)
		t.check_almost_eq(_h(mid, 0, 0), 5.0,
			"min 10 / max 0 read once as [0, 10]: use_min %s / use_max %s leaves 5 m at 5" % [str(flags[1]), str(flags[0])], 0.01)
	# What the label promises: a pass that DOES have to clamp lands on the normalised ceiling — the
	# larger of the two numbers (10) — not on the 0 the author typed as `max_height`.
	var tall: TerrainGenerator = mk.call(true, true, 15.0)
	t.check_almost_eq(_h(tall, 0, 0), 10.0, "base 15 with the same pair flattens to 10 m: the normalised max, not 0", 0.01)
	t.check_almost_eq(_h(tall, 20, -20), 10.0, "everywhere, not only at one sample", 0.01)
	var low: TerrainGenerator = mk.call(true, true, -5.0)
	t.check_almost_eq(_h(low, 0, 0), 0.0, "and base -5 is floored to 0 m: the normalised min", 0.01)
	# The generator's own clamp reads the same pair the same way, at both ends of the band.
	var swapped := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.base_height = 5.0
		g.min_height = 10.0
		g.max_height = 0.0)
	build(swapped, [_whole(0.0)])
	t.check_almost_eq(_h(swapped, 0, 0), 5.0, "the generator clamp reads 10/0 as swapped, so 5 stays 5", 0.01)
	var swapped_tall := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.base_height = 15.0
		g.min_height = 10.0
		g.max_height = 0.0)
	build(swapped_tall, [_whole(0.0)])
	t.check_almost_eq(_h(swapped_tall, 0, 0), 10.0,
		"and it lands on the same 10 m the modifier now lands on: ONE reading of the pair")
	# The typo is named in one sentence, by the helper both clamps use. `push_warning` cannot be read
	# back from inside a case, so the sentence is pinned at its source instead.
	var text := HeightRange.warning_text("clamp modifier", 10.0, 0.0)
	t.check(str(10.0) in text and str(0.0) in text, "the warning names the pair the author typed (\"%s\")" % text)
	t.check("swap" in text.to_lower(), "and says the bounds are read as swapped")
	t.check(not HeightRange.is_inverted(0.0, 10.0), "an ordered pair is not inverted")

## X3-10 — `TerrainClampModifier.use_min = false` x the `min_height` VALUE.
##
## Binding: the value stays in the snapshot and joins the signature, but `_merge_rows` never reads
## it when the flag is off — so a case that varies `min_height` without the flag asserts nothing
## about the op, yet the plan signature still changes and a full compose still runs.
## Broken shape: a rebuild that changes nothing observable (this is the honest shape: it is churn,
## not a defect) — or, the bug this row guards, a clamp that applies the value anyway.
func test_x3_10_an_unused_clamp_bound_changes_the_signature_but_not_a_sample() -> void:
	var mod := _clamp_max(6.0)
	var gen := build(make_generator(), [_whole(10.0), mod])
	t.check_almost_eq(_h(gen, 0, 0), 6.0, "max only: clamped to 6", 0.01)
	var before: PackedFloat32Array = gen.get_final_map().data
	var map_before = gen.get_procedural_map()
	var sig_before: String = gen.get_compose_signature()
	var id_before: int = gen.get_rebuild_id()
	mod.min_height = 3.0
	gen.rebuild_now()
	var after: PackedFloat32Array = gen.get_final_map().data
	t.check_eq(_diff(before, after).differing, 0, "min_height without use_min moves no sample")
	t.check_not_eq(gen.get_compose_signature(), sig_before,
		"but the plan signature changed (the value is in _params_signature) -> a compose ran")
	t.check(gen.get_procedural_map() != map_before, "and it produced a new map object")
	t.check(gen.get_rebuild_id() > id_before, "rebuild id advanced")
	# The same value WITH the flag on does move the samples, which is what makes the row above
	# meaningful rather than a tautology: maxf(10, 15) = 15 and no max bound to pull it back. The
	# max bound is raised to 20 first — [15, 20] is an ORDERED pair, because a swapped one is now
	# read as the interval the author meant (X3-09) and would floor this terrain at 6 instead.
	mod.use_max = false
	mod.use_min = true
	mod.max_height = 20.0
	mod.min_height = 15.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "use_min on with min 15: the floor lifts the terrain to 15", 0.01)

# =================================================================================================
# X3-11 / X3-12 — remap: a degenerate band and a collapsing curve
# =================================================================================================

## X3-11 — `TerrainRemapModifier.input_min == input_max` x `clamp_input`.
##
## Binding: `span = in_max - in_min` with `absf(span) > 1e-6` as the guard (modifier_snapshot.gd:244
## and :277): a zero span makes `n = 0` for EVERY sample, so the output is `out_min` (or
## `curve(0)`) with or without the input clamp.
## Broken shape: a divide by the span (infinite/NaN heights) or a fallback that passes the input
## through (the map would keep its heights instead of collapsing to `out_min`).
func test_x3_11_a_degenerate_remap_band_collapses_every_sample_to_out_min() -> void:
	var mk := func(clamp_input: bool) -> TerrainGenerator:
		var mod := _remap_mod(5.0, 5.0, 2.0, 40.0)
		mod.clamp_input = clamp_input
		return build(make_generator(), [_whole(10.0), mod])
	for flag in [true, false]:
		var gen: TerrainGenerator = mk.call(flag)
		var data: PackedFloat32Array = gen.get_final_map().data
		t.check_eq(_distinct(data, 0.0001), 1, "clamp_input %s: one value everywhere" % str(flag))
		t.check_almost_eq(data[0], 2.0, "clamp_input %s: it is out_min" % str(flag), 0.0001)
		t.check(is_finite(data[0]), "clamp_input %s: and it is finite" % str(flag))

## X3-12 — `TerrainRemapModifier.curve` x `output_min/output_max`.
##
## Binding: the LUT is sampled at `n` BEFORE the output mapping (modifier_snapshot.gd:247-252):
## `t = out_min + lut(n) * (out_max - out_min)`. A curve that is zero everywhere therefore
## collapses the map to `out_min` while `output_max` still reads as effective in the inspector.
## Broken shape: an output mapping applied before/independently of the curve (`out_max` shows as
## the result) or a curve ignored when `clamp_input` is off.
func test_x3_12_a_zero_curve_collapses_the_map_although_output_max_looks_effective() -> void:
	var flat_curve := Curve.new()
	flat_curve.add_point(Vector2(0.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	flat_curve.add_point(Vector2(1.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	var mod := _remap_mod(0.0, 20.0, 3.0, 60.0)
	mod.curve = flat_curve
	var gen := build(make_generator(), [_whole(10.0), mod])
	var data: PackedFloat32Array = gen.get_final_map().data
	t.check_eq(_distinct(data, 0.0001), 1, "a zero curve collapses the whole map")
	t.check_almost_eq(data[0], 3.0, "to out_min (3), although out_max is 60", 0.0001)
	# Without the curve the same band maps 10 m to the middle of 3..60 -> 31.5.
	mod.curve = null
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 31.5, "no curve: 3 + 0.5 * 57", 0.01)

# =================================================================================================
# X3-13 — two half passes vs one full pass
# =================================================================================================

## X3-13 — two modifiers with `strength = 0.5` x one modifier with `strength = 1.0`.
##
## Binding: every op is `h = lerp(h, op(h), w)` (modifier_snapshot.gd:261) and the op is NOT
## idempotent (terrace), so two half passes are not one full pass: 0.5 then 0.5 moves a sample
## half way to the level twice, i.e. to 0.75 of the way, not to the level.
## Broken shape: a stack that is applied as `op` at the composed weight (two 0.5s == one 1.0),
## which would make the scene order of a modifier pair irrelevant.
func test_x3_13_two_half_strength_terrace_passes_are_not_one_full_pass() -> void:
	var one := _whole(5.0)
	one.add_child(_terra_mod(4.0, 0.0, 0.0))
	var gen_one := build(make_generator(), [one])
	t.check_almost_eq(_h(gen_one, 0, 0), 4.0, "one full pass: 5 m -> the 4 m level", 0.01)

	var two := _whole(5.0)
	var a := _terra_mod(4.0, 0.0, 0.0)
	a.strength = 0.5
	var b := _terra_mod(4.0, 0.0, 0.0)
	b.strength = 0.5
	two.add_child(a)
	two.add_child(b)
	var gen_two := build(make_generator(), [two])
	t.check_almost_eq(_h(gen_two, 0, 0), 4.25,
		"two half passes: 5 -> 4.5 (lerp to 4) -> 4.25 (lerp 4.5 toward 4 again), not 4", 0.01)
	t.check_not_eq(_h(gen_two, 0, 0), _h(gen_one, 0, 0), "the pair is genuinely not the single full pass")

# =================================================================================================
# X3-14 — a disabled modifier
# =================================================================================================

## X3-14 — `TerrainModifier.enabled = false` x the field it is parented to.
##
## Binding: `PlanBuilder._make_unit` drops a disabled node before it becomes a plan unit (plan_
## builder.gd:58), so it is absent from `plan.structure` and from the compose signature. Editing
## its parameters still calls `_commit()` (every setter does) and requests a rebuild, but the plan
## scan produces the same signature, so `RebuildController.start` takes the `compose_reused` path:
## a plan scan per edit, no compose.
## Broken shape: a disabled modifier that still composes (its signature never reaches the plan, so
## this can only happen if `enabled` is checked after `make_snapshot`), or one whose parameter edit
## forces a full recompose (map object replaced) for nothing.
func test_x3_14_a_disabled_modifier_leaves_the_plan_and_its_edits_never_recompose() -> void:
	var field := _whole(10.0)
	var mod := _clamp_max(2.0)
	mod.enabled = false
	field.add_child(mod)
	var gen := build(make_generator(), [field])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "disabled: the field keeps its full height", 0.01)
	var r := _compose(gen)
	t.check_eq(r["plan"].unit_count, 1, "one unit in the plan: the field, not the modifier")
	t.check_eq(r["plan"].structure.size(), 1, "and one entry in the structure list")
	t.check_eq(r["plan"].all_units().size(), 1, "all_units agrees")

	var map_before = gen.get_procedural_map()
	var sig_before: String = gen.get_compose_signature()
	mod.max_height = 7.0
	gen.rebuild_now()
	t.check_eq(gen.get_compose_signature(), sig_before,
		"editing a disabled modifier does not change the compose signature")
	t.check(gen.get_procedural_map() == map_before,
		"so the rebuild reuses the map instead of composing a new one")

	mod.enabled = true
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 7.0, "enabled again: the clamp composes", 0.01)
	t.check(gen.get_procedural_map() != map_before, "and this time a new map was composed")

# =================================================================================================
# X3-15 / X3-16 / X3-17 — flatten: edge, target mode, footprint shape
# =================================================================================================

## X3-15 — `TerrainFlattenModifier.footprint_size` x `falloff = null` (hard edge).
##
## Binding: `_flatten_rows` zeroes the weight at `d >= 1.0` and multiplies by the falloff LUT
## otherwise (modifier_snapshot.gd:304-309); with no LUT the weight is a step function, so the
## footprint boundary is a vertical wall between two adjacent samples.
## Broken shape: a smooth edge where the author asked for a hard one (the LUT index inverted, or a
## default curve substituted for the explicit null), or a footprint that is off by half a cell.
func test_x3_15_a_hard_flatten_footprint_is_a_wall_between_two_samples() -> void:
	var gen := build(make_generator(), [_whole(10.0), _flatten_mod(0.0, Vector2(20, 20))])
	# Footprint 20 m centred on the origin: |x| < 10 and |z| < 10 -> samples -9..9 are inside.
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "inside the footprint the map is the target", 0.01)
	t.check_almost_eq(_h(gen, 9, 0), 0.0, "one sample inside the edge (x = 9)", 0.01)
	t.check_almost_eq(_h(gen, -9, 9), 0.0, "the inside corner", 0.01)
	t.check_almost_eq(_h(gen, 10, 0), 10.0, "the first sample outside (x = 10) is untouched", 0.01)
	t.check_almost_eq(_h(gen, 11, 0), 10.0, "and beyond it too", 0.01)
	# The wall is exactly one cell wide: 10 m between two adjacent samples.
	t.check_almost_eq(absf(_h(gen, 10, 0) - _h(gen, 9, 0)), 10.0, "a 10 m step between x = 9 and x = 10", 0.01)
	# footprint_size 12: the wall moves to |x| = 6.
	var small := build(make_generator(), [_whole(10.0), _flatten_mod(0.0, Vector2(12, 12))])
	t.check_almost_eq(_h(small, 5, 0), 0.0, "12 m footprint: x = 5 is inside", 0.01)
	t.check_almost_eq(_h(small, 6, 0), 10.0, "and x = 6 is outside", 0.01)

## X3-16 — `TerrainFlattenModifier.target_mode` x `target_height` x the owner's elevation.
##
## Binding: `resolve_target_height` converts the mode to a generator-local height (flatten_
## modifier.gd:63-81): ABSOLUTE = `target_height`, OWNER_LEVEL = owner.y + `target_height`,
## NODE_HEIGHT = the modifier's own y. All three then go through the same LOCAL datum rebase.
## Broken shape: NODE_HEIGHT and ABSOLUTE reading the same value (the node's transform ignored, or
## the mode dropped in the snapshot), or OWNER_LEVEL forgetting the owner and using the generator.
func test_x3_16_the_three_flatten_target_modes_resolve_to_three_different_world_heights() -> void:
	var mk := func(mode: int, mod_y: float) -> TerrainGenerator:
		var field := _hard_field(10.0, 60.0, Vector3(0, 2, 0))
		var flat := _flatten_mod(4.0, Vector2(12, 12), TerrainTypes.RegionShape.RECTANGLE, Vector3(0, mod_y, 0))
		flat.target_mode = mode
		flat.space = TerrainTypes.Space.LOCAL
		field.add_child(flat)
		return build(make_generator(), [field])
	# The field sits at y = 2 (its profile is generator-local, so the composed height is unchanged).
	var absolute := mk.call(TerrainFlattenModifier.TargetMode.ABSOLUTE, 7.0)
	t.check_almost_eq(_h(absolute, 0, 0), 4.0, "ABSOLUTE: the number in target_height", 0.02)
	var owner_level := mk.call(TerrainFlattenModifier.TargetMode.OWNER_LEVEL, 7.0)
	t.check_almost_eq(_h(owner_level, 0, 0), 6.0, "OWNER_LEVEL: owner 2 m + 4 m", 0.02)
	var node_height := mk.call(TerrainFlattenModifier.TargetMode.NODE_HEIGHT, 7.0)
	t.check_almost_eq(_h(node_height, 0, 0), 9.0,
		"NODE_HEIGHT: the modifier's own GLOBAL y (field 2 m + node 7 m), target_height ignored", 0.02)
	# target_height still moves ABSOLUTE (and not NODE_HEIGHT).
	var moved := _flatten_mod(1.5, Vector2(12, 12), TerrainTypes.RegionShape.RECTANGLE, Vector3(0, 7, 0))
	moved.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	var field := _hard_field(10.0, 60.0)
	field.add_child(moved)
	moved.space = TerrainTypes.Space.LOCAL
	var gen3 := build(make_generator(), [field])
	t.check_almost_eq(_h(gen3, 0, 0), 1.5, "ABSOLUTE follows target_height (1.5)", 0.02)

## X3-17 — `TerrainFlattenModifier.footprint_shape` x `falloff`.
##
## Binding: the weight is `shape_distance(shape, x, z, half) >= 1 -> 0` (modifier_snapshot.gd:304),
## with `half = shape_half_extents(shape, footprint_size)` (raster.gd:20-24): a circle's radius is
## `max(size.x, size.y) / 2`, an ellipse uses `size / 2` per axis, a rectangle uses the box.
## Broken shape: a circle using the box half extents (the corners would be flattened), or an
## ellipse treated as a circle (the diagonal would fall outside).
func test_x3_17_the_three_footprint_shapes_cover_three_different_areas() -> void:
	var mk := func(shape: int) -> TerrainGenerator:
		return build(make_generator(), [_whole(10.0), _flatten_mod(0.0, Vector2(20, 20), shape)])
	# A 20 m square footprint: the sample at (9, 9) has d = 0.9 in a rectangle, sqrt(1.62) = 1.27 in
	# a circle -> outside, and sqrt(0.81 + 0.81) = 1.27 in a 20x20 ellipse too.
	var rect := mk.call(TerrainTypes.RegionShape.RECTANGLE)
	t.check_almost_eq(_h(rect, 9, 9), 0.0, "rectangle: the corner sample is inside", 0.01)
	var circle := mk.call(TerrainTypes.RegionShape.CIRCLE)
	t.check_almost_eq(_h(circle, 9, 9), 10.0, "circle: the same corner sample is outside", 0.01)
	t.check_almost_eq(_h(circle, 0, 9), 0.0, "circle: the axis sample is inside (d = 0.9)", 0.01)
	var ellipse := mk.call(TerrainTypes.RegionShape.ELLIPSE)
	t.check_almost_eq(_h(ellipse, 9, 9), 10.0, "ellipse: the diagonal corner is outside", 0.01)
	t.check_almost_eq(_h(ellipse, 9, 0), 0.0, "ellipse: the long-axis sample is inside", 0.01)
	# A non-square ellipse: 20 x 10 -> half (10, 5), so (0, 5) is the edge and (0, 4) is inside.
	var wide := build(make_generator(), [_whole(10.0), _flatten_mod(0.0, Vector2(20, 10), TerrainTypes.RegionShape.ELLIPSE)])
	t.check_almost_eq(_h(wide, 0, 4), 0.0, "20x10 ellipse: z = 4 is inside (d = 0.8)", 0.01)
	t.check_almost_eq(_h(wide, 0, 5), 10.0, "20x10 ellipse: z = 5 is the edge (d = 1.0) -> outside", 0.01)
	t.check_almost_eq(_h(wide, 8, 0), 0.0, "20x10 ellipse: x = 8 is inside (d = 0.8)", 0.01)

# =================================================================================================
# X3-18 — the five classes x the three spaces
# =================================================================================================

## X3-18 — every modifier class x `space` LOCAL / GROUP / GLOBAL, all in one scene per build.
##
## Binding: `space` picks the MAP, not the op (`_compose_children`, composer.gd:154-157): LOCAL is
## the owner's own map, GROUP the composite as it stands right after the owner landed, GLOBAL the
## plan's post pass over the whole-terrain composite. A sibling that composes AFTER the owner can
## therefore only be reached by GLOBAL; a probe where the owner's weight is below 1 separates LOCAL
## from GROUP, because LOCAL sees the profile while GROUP sees `profile * weight`.
##
## One consequence measured here and worth knowing: a GROUP-space modifier under a field rewrites
## the composite BEFORE the later siblings land, so it also changes the pixels a later sibling adds
## to whenever the op is not the identity at the composite's current value there — clamp and
## terrace are (`clamp(0) = 0`, `terrace(0) = 0`), while remap (out_min 6), flatten (target 2) and
## smooth (which smears the field's edge outwards) are not. "space = GROUP touches only my own
## subtree" is therefore true only for the ops that leave 0 alone.
## Broken shape: a space that is ignored (all three identical), or GLOBAL applied in tree order
## (it would then miss the siblings that come after it and hit the ones before it).
func test_x3_18_all_five_classes_select_their_map_by_space() -> void:
	# -1 = no modifier (the reference), 0..4 = clamp, terrace, smooth, remap, flatten.
	var mk := func(cls: int, space: int) -> TerrainGenerator:
		var main := _soft_field(10.0, 48.0, Vector3(-4, 0, -4))
		var rel := TerrainReliefSource.new()
		rel.weight = 3.0
		rel.noise_seed = 11
		main.relief_layers = [rel]
		var sibling := _soft_field(7.0, 24.0, Vector3(20, 0, 20))
		if cls >= 0:
			var mod = null
			match cls:
				0: mod = _clamp_max(4.0)
				1: mod = _terra_mod(3.0, 0.0, 0.0)
				2: mod = _smooth_mod(2.0, 1)
				3: mod = _remap_mod(0.0, 20.0, 6.0, 36.0)
				_: mod = _flatten_mod(2.0, Vector2(60, 60), TerrainTypes.RegionShape.RECTANGLE)
			mod.space = space
			main.add_child(mod)
		return build(make_generator(), [main, sibling])
	var plain: TerrainGenerator = mk.call(-1, 0)
	var plain_a := _h(plain, -12, 0)
	var plain_b := _h(plain, 20, 20)
	var names := ["clamp(max 4)", "terrace(3)", "smooth(2)", "remap(0..20 -> 6..36)", "flatten(2, 60 m)"]
	for cls in 5:
		var local: TerrainGenerator = mk.call(cls, TerrainTypes.Space.LOCAL)
		var group: TerrainGenerator = mk.call(cls, TerrainTypes.Space.GROUP)
		var global_: TerrainGenerator = mk.call(cls, TerrainTypes.Space.GLOBAL)
		var la := _h(local, -12, 0)
		var ga := _h(group, -12, 0)
		var wa := _h(global_, -12, 0)
		var lb := _h(local, 20, 20)
		var gb := _h(group, 20, 20)
		var wb := _h(global_, 20, 20)
		var label: String = names[cls]
		t.check_not_eq(la, plain_a, "%s LOCAL acts on the owner's own map" % label)
		t.check_not_eq(ga, plain_a, "%s GROUP acts on the composite" % label)
		t.check_not_eq(wa, plain_a, "%s GLOBAL acts on the whole terrain" % label)
		t.check_not_eq(la, ga,
			"%s: LOCAL (%.4f) and GROUP (%.4f) read different maps at the same probe" % [label, la, ga])
		t.check_almost_eq(lb, plain_b, "%s LOCAL does not reach the sibling (%.4f)" % [label, lb], 0.0001)
		if cls <= 1:
			t.check_almost_eq(gb, plain_b,
				"%s GROUP is the identity at 0, so the later sibling lands unchanged (%.4f)" % [label, gb], 0.0001)
		else:
			t.check_not_eq(gb, plain_b,
				"%s GROUP rewrites the composite BEFORE the sibling lands (%.4f vs %.4f)"
					% [label, gb, plain_b])
		t.check_not_eq(wb, plain_b, "%s GLOBAL does reach the sibling (%.4f vs %.4f)" % [label, wb, plain_b])

# =================================================================================================
# X3-19 — two modifiers on one owner: order
# =================================================================================================

## X3-19 — two modifiers on the same owner, both orders.
##
## Binding: modifiers are units in one plan, applied in TREE order, each as
## `h = lerp(h, op(h), w)` (composer.gd:164-165 -> modifier_snapshot.gd:261). For non-idempotent
## ops the pair does not commute: clamp-then-terrace and terrace-then-clamp land on different
## levels, and a pair of commutable ops (two clamps) must NOT differ — which is what separates
## "order matters" from "the second modifier is being dropped".
## Broken shape: a stack that composes as a SET (both modifiers folded into one pass, so order
## cannot matter), or one that runs in reverse tree order.
func test_x3_19_two_modifiers_on_one_owner_compose_in_scene_order() -> void:
	var clamp_first := _whole(10.0)
	clamp_first.add_child(_clamp_max(6.0))
	clamp_first.add_child(_terra_mod(4.0, 0.0, 0.0))
	var gen_cf := build(make_generator(), [clamp_first])
	t.check_almost_eq(_h(gen_cf, 0, 0), 4.0,
		"clamp(6) then terrace(4): 10 -> 6 -> the 4 m level", 0.01)

	var terra_first := _whole(10.0)
	terra_first.add_child(_terra_mod(4.0, 0.0, 0.0))
	terra_first.add_child(_clamp_max(6.0))
	var gen_tf := build(make_generator(), [terra_first])
	t.check_almost_eq(_h(gen_tf, 0, 0), 6.0,
		"terrace(4) then clamp(6): 10 -> 8 -> 6", 0.01)
	t.check_not_eq(_h(gen_cf, 0, 0), _h(gen_tf, 0, 0), "the two orders really differ (4 vs 6)")

	# A pair that must commute: two clamps, whichever way round.
	var tight_first := _whole(10.0)
	tight_first.add_child(_clamp_max(6.0))
	tight_first.add_child(_clamp_max(8.0))
	var gen_a := build(make_generator(), [tight_first])
	var loose_first := _whole(10.0)
	loose_first.add_child(_clamp_max(8.0))
	loose_first.add_child(_clamp_max(6.0))
	var gen_b := build(make_generator(), [loose_first])
	t.check_almost_eq(_h(gen_a, 0, 0), 6.0, "clamp(6) then clamp(8) -> 6", 0.01)
	t.check_almost_eq(_h(gen_b, 0, 0), 6.0, "clamp(8) then clamp(6) -> 6", 0.01)

	# And the same order through a group: the group composites its children in tree order too.
	var group := TerrainFieldGroup.new()
	group.add_child(_whole(10.0))
	group.add_child(_clamp_max(6.0))
	group.add_child(_terra_mod(4.0, 0.0, 0.0))
	var gen_g := build(make_generator(), [group])
	t.check_almost_eq(_h(gen_g, 0, 0), 4.0, "the same order inside a group gives the same 4 m", 0.01)

# =================================================================================================
# X3-20 / X3-21 — bit exactness at a cell of 0.3
# =================================================================================================

## A scene whose composed map depends on every banded pass a modifier owns, on a grid whose cell is
## 0.3 m (128 cells over 38.4 m): the world coordinate of a sample is not representable, so a band
## that seeded one value and accumulated `cell` down its rows would produce different heights than
## a band that starts one row lower.
func _band_scene(cell_06: bool = true) -> TerrainGenerator:
	var gen := make_generator(128, 38.4) if cell_06 else make_generator(64, 64.0)
	var f := _soft_field(18.0, 30.0, Vector3(-3, 0, -2))
	var rel := TerrainReliefSource.new()
	rel.weight = 5.0
	rel.noise_seed = 13
	f.relief_layers = [rel]
	var remap := _remap_mod(2.0, 16.0, 1.0, 22.0)
	remap.space = TerrainTypes.Space.LOCAL
	var terra := _terra_mod(3.0, 0.15, 0.5)
	terra.space = TerrainTypes.Space.GROUP
	var clamper := _clamp_max(14.0)
	clamper.space = TerrainTypes.Space.LOCAL
	return build(gen, [f, remap, terra, clamper])

## X3-20 — the pixel-path modifiers (remap, clamp: the inlined hot loop) x worker threads.
##
## Binding: `_merge_rows` writes a private row block per band and the caller stitches them
## (modifier_snapshot.gd:139-161), while `threads == 1` merges in place. A band that read a row
## outside its own block, or that derived a world coordinate from its band offset, would change
## samples — and at a cell of 0.3 the second is exactly what a seed-and-accumulate loop does.
## Broken shape: a differing sample count above 0 for any thread count, or a map that depends on
## `OS.get_processor_count()`.
func test_x3_20_the_pixel_path_modifiers_are_bit_identical_at_a_cell_of_0_3() -> void:
	var gen := _band_scene(true)
	var grid = gen.get_grid()
	t.check_almost_eq(grid.cell, 0.3, "the grid cell is 0.3 m", 0.000001)
	# Establish the hazard: seeding one row and adding `cell` differs from `origin + row * cell`
	# on most rows of this grid. Without this the case below would pass vacuously.
	var rows: int = grid.samples
	var seed_y: float = grid.origin.y + 0.0 * grid.cell
	var differing_rows := 0
	for y in rows:
		var accumulated := seed_y
		for _k in y:
			accumulated += grid.cell
		if accumulated != grid.world_z(y):
			differing_rows += 1
	t.check(differing_rows > rows / 2,
		"accumulating the cell is not bit-equal to the per-row product on %d of %d rows" % [differing_rows, rows])

	var serial: PackedFloat32Array = _compose(gen, 1)["map"].data
	# The modifiers must have moved the map, or every parity below is a parity of no-ops.
	var bare: PackedFloat32Array = _compose(_band_scene_bare(true), 1)["map"].data
	t.check(_diff(bare, serial).differing > 0, "the modifier chain changed %d samples" % _diff(bare, serial).differing)
	for threads in [2, 8]:
		var d := _diff(serial, _compose(gen, threads)["map"].data)
		t.check_eq(d.differing, 0, "remap + terrace + clamp at %d threads: %d of %d samples differ (worst %.9f)"
			% [threads, d.differing, serial.size(), d.worst])
	# The 16-thread split the card names is NOT executed (the headless cap is 8): it is a different
	# split on this grid, so this is a documented gap, not a covered case.
	t.check_eq(BandTask.band_count(rows, 16, BandTask.MIN_ROWS_PER_BAND), 16,
		"16 threads would split 129 rows into 16 bands on this grid")
	t.check_eq(BandTask.band_count(rows, 8, BandTask.MIN_ROWS_PER_BAND), 8,
		"...against 8 bands at 8 threads: a genuinely different split, left to the cap")

## The same scene WITHOUT the modifiers: the reference the parity above is measured against.
func _band_scene_bare(_unused: bool) -> TerrainGenerator:
	var gen := make_generator(128, 38.4)
	var f := _soft_field(18.0, 30.0, Vector3(-3, 0, -2))
	var rel := TerrainReliefSource.new()
	rel.weight = 5.0
	rel.noise_seed = 13
	f.relief_layers = [rel]
	return build(gen, [f])

## X3-21 — the buffer-backed modifier (smooth, which reads its neighbours) x worker threads, with
## a mask so the WEIGHT buffer is banded as well.
##
## Binding: `HMap.blurred` bands the horizontal pass over rows and the vertical pass over columns
## (hmap.gd:131-147), and with `iterations >= 2` the vertical pass reads what the horizontal pass
## wrote; `MaskSnapshot.weights` fills its buffer in row bands. A column band reading a row block
## another band still owns would break the parity.
## Broken shape: differing samples between thread counts, or a mask/weight row band written twice.
func test_x3_21_the_masked_blur_is_bit_identical_at_a_cell_of_0_3() -> void:
	var gen := _band_scene(true)
	var smooth := _smooth_mod(2.4, 3)
	smooth.space = TerrainTypes.Space.GROUP
	var mask := _rect_mask(Vector2(20, 20), Vector2(0, 0))
	smooth.mask = mask
	gen.add_child(smooth)
	gen.rebuild_now()
	var serial: PackedFloat32Array = _compose(gen, 1)["map"].data
	var bare: PackedFloat32Array = _compose(_band_scene_bare(true), 1)["map"].data
	t.check(_diff(bare, serial).differing > 0, "the masked blur changed %d samples" % _diff(bare, serial).differing)
	for threads in [2, 8]:
		var d := _diff(serial, _compose(gen, threads)["map"].data)
		t.check_eq(d.differing, 0, "masked blur (3 iterations) at %d threads: %d of %d samples differ (worst %.9f)"
			% [threads, d.differing, serial.size(), d.worst])
	# An INVERTED mask must survive the same parity: the pass covers the whole grid, so the mask
	# weights are banded over 129 rows instead of the mask rect's 20.
	mask.invert = true
	var serial_inv: PackedFloat32Array = _compose(gen, 1)["map"].data
	t.check(_diff(serial, serial_inv).differing > 0, "the inverted mask produces a different map")
	for threads in [2, 8]:
		var d := _diff(serial_inv, _compose(gen, threads)["map"].data)
		t.check_eq(d.differing, 0, "inverted mask at %d threads: %d samples differ" % [threads, d.differing])

# =================================================================================================
# X3-22 — modifier output x the chunk border
# =================================================================================================

## X3-22 — a clamped / smoothed surface across a chunk border.
##
## Binding: the modifier pass runs on the full-grid composite BEFORE the chunk stage slices it, so
## the composed map must be exactly the reference op applied to the reference map — including at
## the border sample itself. The fixture puts a chunk border (chunk_size 32 over 64 m) at x = 0 and
## a mask whose rect ENDS there, so the pass rect's last sample (`rect_for_world(bounds, 1)`) and
## the border coincide.
## Broken shape: a pass clipped one sample short (a one-cell seam at the border), or an op applied
## per chunk (each chunk's edge sample would clamp against a neighbour that is not there).
func test_x3_22_a_masked_clamp_and_a_smooth_show_no_seam_at_a_chunk_border() -> void:
	var grid := TerrainGrid.new(64, 64.0)
	t.check_eq(grid.samples, 65, "65 samples over 64 m")
	t.check_almost_eq(grid.cell, 1.0, "1 m cells, so every probe is on a sample", 0.000001)
	# The border the chunk grid puts at x = 0 (chunk_size 32 m, terrain -32..32).
	t.check_eq(int(round((0.0 - grid.origin.x) / grid.cell)), 32, "the border is sample column 32")

	var scene := func(with_clamp: bool, with_smooth: bool) -> TerrainGenerator:
		var f := _soft_field(20.0, 60.0)
		var rel := TerrainReliefSource.new()
		rel.weight = 6.0
		rel.noise_seed = 21
		f.relief_layers = [rel]
		var kids: Array = [f]
		if with_clamp:
			var clamp_mod := _clamp_max(5.0)
			clamp_mod.space = TerrainTypes.Space.GROUP
			# A 34 x 66 m mask at -16 m: its hard edge (d = 1) falls at x = 1, so the last sample
			# it weights is the border sample itself (x = 0) — the pass rect reaches one sample
			# further (padding 1), and the chunk border sits in between.
			clamp_mod.mask = _rect_mask(Vector2(34, 66), Vector2(-16, 0))
			kids.append(clamp_mod)
		if with_smooth:
			var smooth := _smooth_mod(2.0, 2)
			smooth.space = TerrainTypes.Space.GROUP
			kids.append(smooth)
		return build(make_generator(64, 64.0), kids)

	var ref_map = scene.call(false, false).get_procedural_map()
	var ref_data: PackedFloat32Array = ref_map.data
	t.check_eq(ref_data.size(), 65 * 65, "the reference composite is a full-grid map")

	# 1) The clamp: exactly min(ref, 5) on the -X half, exactly ref on the +X half.
	var clamped: PackedFloat32Array = scene.call(true, false).get_final_map().data
	var wrong := 0
	var border_ok := true
	for y in 65:
		for x in 65:
			var i: int = y * 65 + x
			var expected: float = minf(ref_data[i], 5.0) if x <= 32 else ref_data[i]
			if absf(clamped[i] - expected) > 0.0001:
				wrong += 1
				if absf(x - 32) <= 1:
					border_ok = false
	t.check_eq(wrong, 0, "the clamped map equals min(reference, 5) left of the border and the reference right of it")
	t.check(border_ok, "no sample within one cell of the border deviates")
	t.check(clamped[32 * 65 + 32] < ref_data[32 * 65 + 32] or ref_data[32 * 65 + 32] <= 5.0,
		"the border sample itself carries the clamp where it was above the limit")

	# 2) The smooth: exactly HMap.blurred() of the reference over the whole grid.
	var smoothed: PackedFloat32Array = scene.call(false, true).get_final_map().data
	var expected_blur: PackedFloat32Array = ref_map.blurred(Rect2i(0, 0, 65, 65), 2.0, 1.0, 2, 1)
	var d := _diff(smoothed, expected_blur)
	t.check_eq(d.differing, 0,
		"the smoothed map equals an independent full-map blur of the reference (%d of %d samples differ, worst %.9f)"
			% [d.differing, d.size, d.worst])
	# ... and the blur is what the terrain shows on both sides of the border: the two samples that
	# straddle it are as close to each other as any two interior samples of the same ramp.
	var straddle: float = absf(smoothed[32 * 65 + 32] - smoothed[32 * 65 + 33])
	var interior: float = 0.0
	for x in range(10, 60):
		interior = maxf(interior, absf(smoothed[32 * 65 + x] - smoothed[32 * 65 + x + 1]))
	t.check(straddle <= interior + 0.0001,
		"the step across the border (%.4f) is no larger than the worst interior step (%.4f)" % [straddle, interior])

# =================================================================================================
# X3-23 — a modifier under a group with strength < 1 x under a plain field
# =================================================================================================

## X3-23 — `TerrainModifier.space = GROUP` inside a group with `strength = 0.5` x the same modifier
## as a direct child of the generator.
##
## Binding: a group composes its children into its own composite (starting at 0) and blends that
## composite with `coverage * group.strength` (composer.gd:255-276), so a GROUP-space modifier
## inside it acts BEFORE the half-strength: `0.5 * clamp(10)` = 2, while the same modifier on the
## terrain composite gives 4. A LOCAL flatten inside an ADD group is rebased against the enclosing
## composite (`datum`), not against the group's own zero-starting map.
## Broken shape: the group strength applied per child (2 would become ... 0.5 * 10 -> clamp -> 4,
## i.e. the modifier acting after the halving), or a flatten inside a group targeting
## `0.5 * target` because its datum was taken from the group map.
func test_x3_23_a_group_strength_halves_what_the_modifier_produced_inside_it() -> void:
	# Reference: the same two nodes with no group around them.
	var flat := _whole(10.0)
	flat.add_child(_clamp_max(4.0))
	var gen_plain := build(make_generator(), [flat])
	t.check_almost_eq(_h(gen_plain, 0, 0), 4.0, "no group: clamp(4) on the composite gives 4", 0.01)

	# Group with strength 0.5, the same field and clamp as its children (GROUP space is default).
	var group := TerrainFieldGroup.new()
	group.strength = 0.5
	group.add_child(_whole(10.0))
	group.add_child(_clamp_max(4.0))
	var gen_group := build(make_generator(), [group])
	t.check_almost_eq(_h(gen_group, 0, 0), 2.0,
		"grouped: the clamp reaches 4 inside the group, then the 0.5 half-strength gives 2", 0.01)
	t.check_almost_eq(_h(gen_group, 0, 0), 0.5 * _h(gen_plain, 0, 0), "exactly half of the ungrouped result", 0.01)

	# A LOCAL flatten inside the group: the datum is the ENCLOSING composite (0 m here), so the
	# delta it writes is `target - 0`, and the group halves it afterwards.
	var group2 := TerrainFieldGroup.new()
	group2.strength = 0.5
	group2.add_child(_whole(10.0))
	var inside := _flatten_mod(6.0, Vector2(40, 40))
	inside.space = TerrainTypes.Space.LOCAL
	group2.add_child(inside)
	var gen_flat := build(make_generator(), [group2])
	t.check_almost_eq(_h(gen_flat, 0, 0), 3.0,
		"a LOCAL flatten to 6 inside the ADD group writes 6 - 0 = 6, halved to 3", 0.01)
	# The same flatten at the root lands on the plane the gizmo draws.
	var root := build(make_generator(), [_whole(10.0), _flatten_mod(6.0, Vector2(40, 40))])
	t.check_almost_eq(_h(root, 0, 0), 6.0, "the ungrouped flatten lands on 6", 0.01)

# =================================================================================================
# X3-24 — the caps
# =================================================================================================

## X3-24 — the cap members of this area, each one made to bind.
##
## Binding: `compose_worker_threads()` is `clampi(cores / 2, 1, effective_worker_threads())` and
## `effective_worker_threads()` is `max_worker_threads` when that is set (terrain_generator.gd:
## 822-844); `BandTask.band_count` never drops a band below `MIN_ROWS_PER_BAND` rows; the smooth
## radius/iterations and the terrace step are clamped in their own setters.
## Broken shape: a `max_worker_threads` that does not cap the compose, a band narrower than eight
## rows (pure overhead, and the split the parity cases above rely on), or a setter that stores an
## out-of-range value and lets the worker see it.
func test_x3_24_the_caps_bind() -> void:
	# 1) worker threads: the export cap wins over the core count.
	var capped := make_generator(64, 64.0, func(g: TerrainGenerator): g.max_worker_threads = 1)
	build(capped, [_whole(10.0)])
	t.check_eq(capped.compose_worker_threads(), 1, "max_worker_threads = 1 caps the compose at one band")
	capped.max_worker_threads = 2
	t.check_eq(capped.compose_worker_threads(), 2, "max_worker_threads = 2 caps it at two")
	capped.max_worker_threads = 0
	var cores := OS.get_processor_count()
	t.check_eq(capped.compose_worker_threads(), clampi(cores / 2, 1, maxi(cores - 1, 1)),
		"without the cap: half the %d logical cores" % cores)
	capped.use_multithreading = false
	t.check_eq(capped.compose_worker_threads(), 1, "use_multithreading off: one band")
	capped.use_multithreading = true

	# 2) the band minimum: rows below MIN_ROWS_PER_BAND never get split.
	t.check_eq(BandTask.band_count(7, 16, BandTask.MIN_ROWS_PER_BAND), 1,
		"7 rows stay one band even at 16 threads")
	t.check_eq(BandTask.band_count(8, 16, BandTask.MIN_ROWS_PER_BAND), 1, "8 rows: still one band (one per 8)")
	t.check_eq(BandTask.band_count(64, 16, BandTask.MIN_ROWS_PER_BAND), 8, "64 rows: 8 bands (rows / 8)")
	t.check_eq(BandTask.band_count(64, 3, BandTask.MIN_ROWS_PER_BAND), 3, "the thread count caps the band count")
	t.check_eq(BandTask.band_count(0, 8, BandTask.MIN_ROWS_PER_BAND), 1, "an empty pass runs inline")

	# 3) the modifier setters clamp at their export bounds and the snapshot sees the clamped value.
	var smooth := _smooth_mod(0.01, 0)
	t.check_almost_eq(smooth.radius, 0.1, "radius clamps up to 0.1 m", 0.000001)
	t.check_eq(smooth.iterations, 1, "iterations clamp up to 1")
	smooth.iterations = 99
	t.check_eq(smooth.iterations, 8, "and down to 8")
	var terra := _terra_mod(-5.0, 5.0, 0.0)
	t.check_almost_eq(terra.step_height, 0.01, "a negative step clamps to 0.01 m", 0.000001)
	t.check_almost_eq(terra.smoothness, 1.0, "smoothness clamps to 1", 0.000001)
	var mod_two := _clamp_max(0.0)
	mod_two.strength = 5.0
	t.check_almost_eq(mod_two.strength, 1.0, "modifier strength clamps to 1", 0.000001)
	# Snapshot it from inside the tree (global_position needs a tree), then the worker payload.
	var host := build(make_generator(32, 32.0), [_whole(10.0), mod_two])
	var snap = mod_two.make_snapshot(host.composition_context(host.get_grid(), [], []))
	t.check_almost_eq(snap.strength, 1.0, "the snapshot carries the clamped strength", 0.000001)

	# 4) the terrain budget of this area: at the cap the modifiers still compose.
	var big := make_generator(256, 256.0)
	t.check_eq(big.terrain_resolution, 256, "256 cells is the budget ceiling used here")
	var field := _soft_field(10.0, 200.0)
	field.add_child(_clamp_max(4.0))
	build(big, [field])
	t.check_eq(big.get_grid().samples, 257, "257 samples per side")
	t.check_almost_eq(_h(big, 0, 0), 4.0, "the clamp composes on the 256-cell grid too", 0.01)
	t.check(big.get_grid().resolution <= 256, "and the fixture never exceeded the 256-cell budget")
