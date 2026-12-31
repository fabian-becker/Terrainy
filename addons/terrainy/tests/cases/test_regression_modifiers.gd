extends "res://addons/terrainy/tests/framework/test_case.gd"

## R3 — deep regression for the modifier stack.
##
## Every exported property of the five modifiers (strength/mask, clamp, flatten, remap, smooth,
## terrace), plus the behavioural claims that the properties only make sense through: strict scene
## order, strength as a lerp against the pre-modifier height, per-sample mask gating with a soft
## falloff and invert, the inverted-mask bounds trap, LOCAL/GROUP vs GLOBAL pass selection, the
## legacy flat modifier properties, and the op details (terrace lattice/smoothness, remap LUT and
## clamp_input, smooth radius x iterations, flatten target modes and footprint shapes).
##
## Test only: nothing in the addon is modified here. A behaviour that disagrees with its contract is
## recorded as a KNOWN GAP skip next to the assertion, never as a red test.

## Linear ramp: 30 m at the region centre, 0 at its rim (rectangle, hard edge), so the height at
## (x, 0) for |x| < 30 is 30 - |x| and a sample's expected value is arithmetic.
##
## The profile curve must be built with TANGENT_LINEAR: a 2-point Curve with zero handles and the
## default TANGENT_FREE evaluates to smoothstep(x), not x (measured with benchmarks/probe_r3_curve).
func _ramp_field() -> TerrainFieldNode:
	var f := make_field(30.0, Vector2(60, 60))
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.domain_falloff = null
	f.profile = _linear_curve(0.0, 1.0)
	return f

## Straight-line curve from y = [param y0] at x = 0 to y = [param y1] at x = 1.
func _linear_curve(y0: float, y1: float) -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0, y0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1, y1), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

## Flat 10 m plateau over a 20 x 20 m rectangle: a hard step at |x| = 10 for the smoothing tests.
func _step_field() -> TerrainFieldNode:
	var f := make_field(10.0, Vector2(20, 20))
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.domain_falloff = null
	return f

func _flat_curve(value: float) -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0, value), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1, value), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

# --- the stack: order, strength, mask ---------------------------------------------------------

## Scene order is application order. A clamp (min 7) and a terrace (5 m steps, hard) do not commute
## on the part of the ramp below the clamp floor: terrace-then-clamp lands on 7, clamp-then-terrace
## on 5. Asserting only "the heights differ" would pass on noise, so both orders are pinned.
func test_stack_order_is_strict_scene_order() -> void:
	var clamp_first: Array = []
	var terrace_first: Array = []
	for order in ["clamp_first", "terrace_first"]:
		var f := _ramp_field()
		var clamp_mod := TerrainClampModifier.new()
		clamp_mod.min_height = 7.0
		clamp_mod.use_max = false
		clamp_mod.space = TerrainTypes.Space.LOCAL
		var terrace := TerrainTerraceModifier.new()
		terrace.step_height = 5.0
		terrace.smoothness = 0.0
		terrace.space = TerrainTypes.Space.LOCAL
		if order == "clamp_first":
			f.add_child(clamp_mod)
			f.add_child(terrace)
		else:
			f.add_child(terrace)
			f.add_child(clamp_mod)
		var gen := build(make_generator(), [f])
		# baseline heights 6 m (x = 24) and 3 m (x = 27), i.e. below the clamp floor
		var heights := [h_at(gen, 24.0, 0.0), h_at(gen, 27.0, 0.0)]
		if order == "clamp_first":
			clamp_first = heights
		else:
			terrace_first = heights
	t.check_almost_eq(clamp_first[0], 5.0, "clamp then terrace: 6 -> clamp 7 -> step 5", 0.01)
	t.check_almost_eq(clamp_first[1], 5.0, "clamp then terrace: 3 -> clamp 7 -> step 5", 0.01)
	t.check_almost_eq(terrace_first[0], 7.0, "terrace then clamp: 6 -> step 5 -> raise to the floor 7", 0.01)
	t.check_almost_eq(terrace_first[1], 7.0, "terrace then clamp: 3 -> step 0 -> raise to the floor 7", 0.01)
	t.check_not_eq(clamp_first[0], terrace_first[0], "the two orders do not commute")

## strength is a lerp of the op's result against the height that entered the modifier:
## h' = h + (op(h) - h) * strength. 0 must be bit-identical to "no modifier at all".
func test_strength_is_a_lerp_against_the_pre_modifier_height() -> void:
	var f := _ramp_field()
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 10.0
	f.add_child(clamp_mod)
	var gen := build(make_generator(), [f])
	clamp_mod.strength = 0.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 30.0, "strength 0: the 30 m centre keeps its pre-modifier height", 0.001)
	t.check_almost_eq(h_at(gen, 15, 0), 15.0, "strength 0: the 15 m sample is untouched", 0.001)
	# strength 0 must equal a disabled modifier exactly, not merely approximately
	var zero_heights: Array = []
	for p in [Vector2(0, 0), Vector2(9, 0), Vector2(21, 4), Vector2(-27, 3)]:
		zero_heights.append(h_at(gen, p.x, p.y))
	clamp_mod.enabled = false
	gen.rebuild_now()
	for i in zero_heights.size():
		var p: Vector2 = [Vector2(0, 0), Vector2(9, 0), Vector2(21, 4), Vector2(-27, 3)][i]
		t.check_almost_eq(zero_heights[i], h_at(gen, p.x, p.y),
			"strength 0 is bit-identical to enabled = false at %s" % str(p), 0.0)
	clamp_mod.enabled = true
	clamp_mod.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "strength 0.5 is the midpoint between 30 and 10", 0.01)
	t.check_almost_eq(h_at(gen, 15, 0), 12.5, "strength 0.5 between 15 and 10", 0.01)
	clamp_mod.strength = 1.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "strength 1 applies the clamp fully", 0.01)
	clamp_mod.strength = 2.0
	gen.rebuild_now()
	t.check_almost_eq(clamp_mod.strength, 1.0, "the setter clamps strength into 0..1", 0.0001)
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "strength 2 behaves as 1", 0.01)

## The mask gates the modifier per sample, and its falloff curve makes the gate soft: full weight
## well inside, a partial band between 70 % and 100 % of the radius, nothing outside.
func test_mask_gates_per_sample_with_a_soft_falloff() -> void:
	var f := _ramp_field()
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 0.0
	var m := TerrainMaskRegion.new()
	m.size = Vector2(20, 20)  # half extents 10 m, default (soft) falloff curve
	clamp_mod.mask = m
	var gen := build(make_generator(), [f, clamp_mod])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "centre: weight 1, fully clamped", 0.01)
	t.check_almost_eq(h_at(gen, 6, 0), 0.0, "70 % of the radius is still full weight", 0.01)
	var band := h_at(gen, 8, 0)
	t.check(band > 0.01 and band < 21.99, "soft band at 80 %% of the radius is partial (%.3f of 22)" % band)
	var rim := h_at(gen, 9.5, 0)
	t.check(rim > band, "the weight falls further toward the rim (%.3f > %.3f)" % [rim, band])
	t.check_almost_eq(h_at(gen, 12, 0), 18.0, "outside the mask the surface is untouched", 0.01)
	m.invert = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 30.0, "inverted: the centre is gated off", 0.01)
	t.check_almost_eq(h_at(gen, 12, 0), 0.0, "inverted: outside the mask the clamp applies fully", 0.01)
	var inverted_band := h_at(gen, 8, 0)
	t.check(inverted_band > 0.01 and inverted_band < 21.99, "inverted: the soft band is partial too")

## The documented trap: the mask-bounds clip that keeps an unbounded modifier off the whole grid is
## only valid for a NON-inverted mask. Under an inverted 6 x 6 mask the weights are 1 everywhere
## outside that rect, so a clipped pass would silently drop the modifier's whole effect.
func test_inverted_mask_never_clips_a_modifier_to_its_bounds() -> void:
	var f := _ramp_field()
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 0.0
	var m := TerrainMaskRegion.new()
	m.size = Vector2(6, 6)
	m.falloff = null
	m.invert = true
	clamp_mod.mask = m
	var gen := build(make_generator(), [f, clamp_mod])
	for p in [Vector2(-29, -29), Vector2(29, 29), Vector2(29, -29), Vector2(-20, 20)]:
		t.check_almost_eq(h_at(gen, p.x, p.y), 0.0,
			"inverted mask: the far sample %s is fully clamped (not clipped away)" % str(p), 0.01)
	t.check_almost_eq(h_at(gen, 0, 0), 30.0, "inverted mask: inside its rect the weight is 0", 0.01)
	m.invert = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -29, -29), 1.0, "non-inverted mask leaves the far corner alone", 0.01)
	t.check_almost_eq(h_at(gen, -20, 20), 10.0, "non-inverted mask leaves the far sample alone", 0.01)
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "non-inverted mask clamps inside its rect", 0.01)

# --- clamp ------------------------------------------------------------------------------------

func test_use_min_and_use_max_toggle_each_bound() -> void:
	var f := _ramp_field()
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.min_height = 10.0
	clamp_mod.max_height = 20.0
	f.add_child(clamp_mod)
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "both bounds: the 30 m centre is pulled to max_height", 0.01)
	t.check_almost_eq(h_at(gen, 25, 0), 10.0, "both bounds: the 5 m sample is raised to min_height", 0.01)
	clamp_mod.use_max = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 30.0, "use_max = false: heights above max_height survive", 0.01)
	t.check_almost_eq(h_at(gen, 25, 0), 10.0, "use_max = false keeps the lower bound working", 0.01)
	clamp_mod.use_max = true
	clamp_mod.use_min = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "use_min = false keeps the upper bound working", 0.01)
	t.check_almost_eq(h_at(gen, 25, 0), 5.0, "use_min = false: heights below min_height survive", 0.01)
	clamp_mod.use_min = false
	clamp_mod.use_max = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 30.0, "both bounds off: the map is untouched (30 m)", 0.01)
	t.check_almost_eq(h_at(gen, 25, 0), 5.0, "both bounds off: the map is untouched (5 m)", 0.01)
	# A swapped pair (min above max) is read as the interval the author meant — the LARGER number is
	# the ceiling, by the same helper the generator's own clamp uses (HeightRange); the modifier no
	# longer collapses everything onto `max_height`. 30 m is pulled to 25 (the normalised ceiling),
	# 5 m is raised to 12 (the normalised floor).
	clamp_mod.use_min = true
	clamp_mod.use_max = true
	clamp_mod.min_height = 25.0
	clamp_mod.max_height = 12.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 25.0, "min_height > max_height reads as [12, 25]: 30 m lands on 25", 0.01)
	t.check_almost_eq(h_at(gen, 25, 0), 12.0, "and 5 m lands on 12, not on the smaller bound everywhere", 0.01)

## The documented defaults: min 0, max 32, both active.
func test_clamp_defaults_are_min_0_and_max_32() -> void:
	var high := make_field(40.0, Vector2(20, 20))
	high.domain_falloff = null
	var clamp_high := TerrainClampModifier.new()
	high.add_child(clamp_high)
	var gen_high := build(make_generator(), [high])
	t.check_almost_eq(h_at(gen_high, 0, 0), 32.0, "a 40 m field is capped at the default max_height 32", 0.01)
	var low := make_field(-8.0, Vector2(20, 20))
	low.domain_falloff = null
	var clamp_low := TerrainClampModifier.new()
	low.add_child(clamp_low)
	var gen_low := build(make_generator(), [low])
	t.check_almost_eq(h_at(gen_low, 0, 0), 0.0, "an -8 m field is raised to the default min_height 0", 0.01)

# --- remap ------------------------------------------------------------------------------------

## curve is baked into a 256-entry LUT and sampled linearly over the normalized input.
func test_remap_curve_lut_sampling() -> void:
	var f := _ramp_field()
	var remap := TerrainRemapModifier.new()
	remap.input_min = 0.0
	remap.input_max = 30.0
	remap.output_min = 0.0
	remap.output_max = 30.0
	f.add_child(remap)
	var gen := build(make_generator(), [f])
	for p in [Vector2(0, 0), Vector2(15, 0), Vector2(24, 0)]:
		t.check_almost_eq(h_at(gen, p.x, p.y), 30.0 - absf(p.x),
			"no curve + equal ranges is the identity at %s" % str(p), 0.02)
	var inverted := _linear_curve(1.0, 0.0)
	remap.curve = inverted
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "curve (0,1): input 30 -> output 0", 0.05)
	t.check_almost_eq(h_at(gen, 24, 0), 24.0, "curve (1,0): input 6 -> output 24", 0.05)
	t.check_almost_eq(h_at(gen, 15, 0), 15.0, "the curve's midpoint is the identity", 0.05)
	remap.curve = _flat_curve(0.5)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 15.0, "a constant 0.5 curve halves every height", 0.05)
	remap.curve = _linear_curve(0.0, 0.5)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 15.0, "a linear y = 0.5x curve halves every height", 0.05)
	t.check_almost_eq(h_at(gen, 15, 0), 7.5, "y = 0.5x at half input", 0.05)
	# A fresh modifier keeps the default input_max: with a 16 m output range a 30 m input lands on
	# 30/32 of it (15 m), not on the 16 m that input_max = 30 would produce.
	var ramped := _ramp_field()
	var fresh := TerrainRemapModifier.new()
	fresh.output_max = 16.0
	ramped.add_child(fresh)
	var gen_fresh := build(make_generator(), [ramped])
	t.check_almost_eq(fresh.input_max, 32.0, "the remap default input_max is 32", 0.0001)
	t.check_almost_eq(h_at(gen_fresh, 0, 0), 15.0, "the default input_max 32 maps 30 m to 15 m of a 16 m output", 0.02)

## clamp_input saturates the normalized input at 0/1; off, it extrapolates linearly and the curve
## is ignored (the documented consequence of the two branches in ModifierSnapshot._remap).
func test_remap_clamp_input_boundaries() -> void:
	var f := _ramp_field()
	var remap := TerrainRemapModifier.new()
	remap.input_min = 10.0
	remap.input_max = 20.0
	remap.output_min = 0.0
	remap.output_max = 10.0
	f.add_child(remap)
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "clamp_input: the 30 m centre saturates at output_max", 0.02)
	t.check_almost_eq(h_at(gen, 15, 0), 5.0, "clamp_input: input 15 maps to 5", 0.02)
	t.check_almost_eq(h_at(gen, 25, 0), 0.0, "clamp_input: the 5 m sample saturates at output_min", 0.02)
	remap.clamp_input = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "no clamp: input 30 (n = 2) extrapolates to 20", 0.02)
	t.check_almost_eq(h_at(gen, 25, 0), -5.0, "no clamp: input 5 (n = -0.5) extrapolates to -5", 0.02)
	t.check_almost_eq(h_at(gen, 15, 0), 5.0, "no clamp: the in-range midpoint is unchanged", 0.02)
	remap.curve = _flat_curve(0.0)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "no clamp ignores the curve (linear, not 0)", 0.02)
	remap.clamp_input = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "clamp_input on applies the curve again (0)", 0.02)
	# degenerate range: in_min == in_max must not divide by zero
	remap.curve = null
	remap.input_min = 12.0
	remap.input_max = 12.0
	gen.rebuild_now()
	var degenerate := h_at(gen, 0, 0)
	t.check(is_finite(degenerate), "a zero-width input range stays finite (%.3f)" % degenerate)
	t.check_almost_eq(degenerate, 0.0, "a zero-width input range maps everything to output_min", 0.02)

# --- smooth -----------------------------------------------------------------------------------

## radius is in metres (cells = radius / cell) and iterations repeats the same blur; at a fixed
## radius more iterations smooth further, and at one iteration a wider radius smooths further.
func test_smooth_radius_and_iterations_interaction() -> void:
	var f := _step_field()
	var smooth := TerrainSmoothModifier.new()
	# The step crosses the field boundary: blur the composite on both sides.
	smooth.space = TerrainTypes.Space.GROUP
	f.add_child(smooth)
	var gen := build(make_generator(), [f])
	smooth.enabled = false
	gen.rebuild_now()
	var raw := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	t.check_almost_eq(raw, 10.0, "the unsmoothed field is a 10 m step", 0.01)
	smooth.enabled = true
	gen.rebuild_now()  # defaults: radius 3, iterations 2
	var default_step := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	t.check(default_step < raw * 0.6, "the default smooth softens the step (%.2f -> %.2f)" % [raw, default_step])
	smooth.iterations = 1
	gen.rebuild_now()
	var one := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	smooth.iterations = 8
	gen.rebuild_now()
	var eight := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	t.check(eight < one * 0.9, "8 iterations smooth the same radius further (%.3f < %.3f)" % [eight, one])
	smooth.iterations = 1
	smooth.radius = 10.0
	gen.rebuild_now()
	var wide := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	t.check(wide < one * 0.9, "a 10 m radius smooths more than 3 m at one iteration (%.3f < %.3f)" % [wide, one])
	# the setters clamp at both ends; the clamped value must behave like the minimum/maximum
	smooth.radius = 0.0
	gen.rebuild_now()
	var at_zero := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	smooth.radius = 0.1
	gen.rebuild_now()
	t.check_almost_eq(at_zero, absf(h_at(gen, 9, 0) - h_at(gen, 10, 0)),
		"radius is clamped to its 0.1 m minimum", 0.0)
	smooth.radius = 3.0
	smooth.iterations = 99
	gen.rebuild_now()
	var at_99 := absf(h_at(gen, 9, 0) - h_at(gen, 10, 0))
	smooth.iterations = 8
	gen.rebuild_now()
	t.check_almost_eq(at_99, absf(h_at(gen, 9, 0) - h_at(gen, 10, 0)),
		"iterations is clamped to 8", 0.0)
	# The declared range is 0.1 .. 64 and the setter clamps both ends, so the API cannot leave it.
	smooth.radius = 100.0
	t.check_almost_eq(smooth.radius, 64.0,
		"the upper range bound 64 is enforced by the setter, not only an editor hint", 0.0001)

# --- terrace ----------------------------------------------------------------------------------

## step_offset is the phase of the lattice: heights land on offset + k * step_height.
## Samples sit on grid lines: h_at interpolates between cells, and a terrace riser that falls
## between two cells would otherwise read as a blend of two steps.
func test_terrace_step_offset_shifts_the_lattice() -> void:
	var f := _ramp_field()
	var terrace := TerrainTerraceModifier.new()
	terrace.step_height = 5.0
	terrace.smoothness = 0.0
	terrace.space = TerrainTypes.Space.LOCAL
	f.add_child(terrace)
	var gen := build(make_generator(), [f])
	# baseline heights: 12 m at x = 18, 9 m at 21, 7 m at 23
	for x in [18, 21, 23]:
		var h := h_at(gen, x, 0)
		t.check_almost_eq(h, floorf((30.0 - x) / 5.0) * 5.0, "offset 0: %s m snaps down to the lattice" % str(x), 0.01)
	terrace.step_offset = 2.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 21, 0), 7.0, "offset 2: 9 m lands on the 7 m step", 0.01)
	t.check_almost_eq(h_at(gen, 18, 0), 12.0, "offset 2: 12 m lands on the 12 m step", 0.01)
	t.check_almost_eq(h_at(gen, 23, 0), 7.0, "offset 2: 7 m lands on the 7 m step", 0.01)
	for x in [18, 21, 23]:
		t.check_almost_eq(fmod(h_at(gen, x, 0) - 2.0 + 100.0, 5.0), 0.0,
			"offset lattice at %s: h - 2 is a multiple of the step" % str(x), 0.02)

## smoothness rounds the riser: 0 = a hard step, 1 = a full smoothstep across the riser, so the
## middle of a riser reaches the halfway height instead of snapping down.
func test_terrace_smoothness_rounds_the_risers() -> void:
	var f := _ramp_field()
	var terrace := TerrainTerraceModifier.new()
	terrace.step_height = 4.0
	terrace.smoothness = 0.0
	terrace.space = TerrainTypes.Space.LOCAL
	f.add_child(terrace)
	var gen := build(make_generator(), [f])
	# x = 20 -> 10 m (frac 0.5 of a 4 m step), x = 23 -> 7 m (frac 0.75)
	t.check_almost_eq(h_at(gen, 20, 0), 8.0, "smoothness 0: 10 m snaps to the 8 m step", 0.01)
	t.check_almost_eq(h_at(gen, 23, 0), 4.0, "smoothness 0: 7 m snaps to the 4 m step", 0.01)
	terrace.smoothness = 1.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 20, 0), 10.0, "smoothness 1: the riser midpoint keeps the 10 m height", 0.02)
	t.check_almost_eq(h_at(gen, 23, 0), 7.375, "smoothness 1 lifts a 75 %% riser to the smoothstep height", 0.02)
	terrace.smoothness = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 23, 0), 6.0, "smoothness 0.5 reaches half way up a 75 % riser", 0.02)
	terrace.smoothness = 0.25
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 20, 0), 8.0, "the default smoothness 0.25 leaves the riser midpoint on the step", 0.01)
	t.check_almost_eq(h_at(gen, 23, 0), 4.0, "the default smoothness does not reach a 75 % riser", 0.01)

## The documented default lattice: 4 m steps, phase 0.
func test_terrace_defaults_are_4_m_steps_without_offset() -> void:
	var f := _ramp_field()
	var terrace := TerrainTerraceModifier.new()
	terrace.space = TerrainTypes.Space.LOCAL
	f.add_child(terrace)
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 20, 0), 8.0, "10 m snaps to the default 4 m lattice (8 m)", 0.01)
	t.check_almost_eq(h_at(gen, 23, 0), 4.0, "7 m snaps to the default 4 m lattice (4 m)", 0.01)

# --- flatten ----------------------------------------------------------------------------------

## A flatten target is a WORLD height, while the composed map is generator-local: with the
## generator at y = 5 the same node lands 7 m up in the map. ABSOLUTE and OWNER_LEVEL are the
## other two target spaces.
func test_flatten_target_modes_are_world_heights() -> void:
	var f := _ramp_field()
	f.position.y = 2.0
	var flatten := TerrainFlattenModifier.new()
	flatten.footprint_size = Vector2(10, 10)
	flatten.falloff = null
	flatten.position = Vector3(0, 7, 0)  # local: the generator sits at y = 5, so this is world 12
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.position = Vector3(0, 5, 0))
	build(gen, [f, flatten])
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "NODE_HEIGHT: 12 m world is 7 m above the generator", 0.02)
	t.check_almost_eq(flatten.resolve_target_world_y(), 12.0, "NODE_HEIGHT resolves to the node's world y", 0.02)
	flatten.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	flatten.target_height = 3.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), -2.0, "ABSOLUTE: 3 m world is -2 m generator-local", 0.02)
	# A root-level flatten has no field/group owner, so OWNER_LEVEL falls back to the generator.
	flatten.target_mode = TerrainFlattenModifier.TargetMode.OWNER_LEVEL
	flatten.target_height = 4.0
	gen.rebuild_now()
	t.check_almost_eq(flatten.resolve_target_world_y(), 9.0, "root-level OWNER_LEVEL uses the generator level (5) + 4", 0.02)
	t.check_almost_eq(h_at(gen, 0, 0), 4.0, "and lands 4 m above the generator-local zero", 0.02)
	# A field-owned flatten resolves the field's level instead.
	var f2 := _ramp_field()
	f2.position.y = 2.0
	var owned := TerrainFlattenModifier.new()
	owned.target_mode = TerrainFlattenModifier.TargetMode.OWNER_LEVEL
	owned.target_height = 4.0
	owned.footprint_size = Vector2(10, 10)
	owned.falloff = null
	f2.add_child(owned)
	var gen2 := make_generator(64, 64.0, func(g: TerrainGenerator): g.position = Vector3(0, 5, 0))
	build(gen2, [f2])
	t.check_almost_eq(owned.resolve_target_world_y(), 11.0, "field-owned OWNER_LEVEL: field level (7 world) + 4", 0.02)
	t.check_almost_eq(h_at(gen2, 0, 0), 6.0, "field-owned target lands at 11 m world = 6 m local", 0.02)

## footprint_shape picks the distance metric: Circle uses the larger half extent as a radius,
## Ellipse the two half extents separately, Rectangle the max of the normalized axes.
func test_flatten_footprint_shapes() -> void:
	var circle := _flatten_shape_heights(TerrainTypes.RegionShape.CIRCLE)
	var ellipse := _flatten_shape_heights(TerrainTypes.RegionShape.ELLIPSE)
	var rect := _flatten_shape_heights(TerrainTypes.RegionShape.RECTANGLE)
	# (8, 0) is inside all three 20 x 10 footprints
	t.check_almost_eq(circle[0], 12.0, "circle flattens (8, 0)", 0.02)
	t.check_almost_eq(ellipse[0], 12.0, "ellipse flattens (8, 0)", 0.02)
	t.check_almost_eq(rect[0], 12.0, "rectangle flattens (8, 0)", 0.02)
	# (8, 4): inside the 20 x 10 rectangle and the r = 10 circle, outside the 10 x 5 ellipse
	t.check_almost_eq(rect[1], 12.0, "rectangle covers (8, 4)", 0.02)
	t.check_almost_eq(circle[1], 12.0, "circle (radius = max half extent 10) covers (8, 4)", 0.02)
	t.check_almost_eq(ellipse[1], 22.0, "ellipse stops at its 5 m half depth: (8, 4) untouched", 0.02)
	# (0, 9): inside the circle only
	t.check_almost_eq(circle[2], 12.0, "circle covers (0, 9)", 0.02)
	t.check_almost_eq(ellipse[2], 21.0, "ellipse does not cover (0, 9)", 0.02)
	t.check_almost_eq(rect[2], 21.0, "rectangle does not cover (0, 9)", 0.02)

func _flatten_shape_heights(shape: int) -> Array:
	var f := _ramp_field()
	var flatten := TerrainFlattenModifier.new()
	flatten.footprint_shape = shape
	flatten.footprint_size = Vector2(20, 10)
	flatten.falloff = null
	flatten.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	flatten.target_height = 12.0
	var gen := build(make_generator(), [f, flatten])
	return [h_at(gen, 8, 0), h_at(gen, 8, 4), h_at(gen, 0, 9)]

## falloff shapes the pull from the footprint edge to its centre; null makes it a hard edge.
func test_flatten_falloff_shapes_the_pull() -> void:
	var f := _ramp_field()
	var flatten := TerrainFlattenModifier.new()
	flatten.footprint_size = Vector2(20, 20)  # half extents 10 m
	flatten.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	flatten.target_height = 12.0
	var gen := build(make_generator(), [f, flatten])
	t.check_almost_eq(h_at(gen, 0, 0), 12.0, "centre: full weight, flattened to the target", 0.02)
	var edge := h_at(gen, 8, 0)
	t.check(edge > 12.0 and edge < 22.0, "the default soft falloff partially pulls at 80 %% of the radius (%.3f)" % edge)
	t.check(edge > h_at(gen, 4, 0), "the pull weakens toward the footprint edge")
	t.check_almost_eq(h_at(gen, 12, 0), 18.0, "outside the footprint the surface is untouched", 0.02)
	flatten.falloff = null
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 8, 0), 12.0, "a null falloff is a hard edge", 0.02)

## The documented default footprint: a 32 x 32 m circle (radius 16) around the node.
func test_flatten_default_footprint_is_a_32_m_circle() -> void:
	var f := _ramp_field()
	var flatten := TerrainFlattenModifier.new()
	flatten.falloff = null
	flatten.position = Vector3(0, 12, 0)
	var gen := build(make_generator(), [f, flatten])
	t.check_almost_eq(h_at(gen, 0, 0), 12.0, "the default footprint flattens its centre", 0.02)
	t.check_almost_eq(h_at(gen, 14, 0), 12.0, "14 m is inside the default radius 16", 0.02)
	t.check_almost_eq(h_at(gen, 17, 0), 13.0, "17 m is outside the default radius 16", 0.02)
	# footprint_size clamps to 0.1 m on both axes: a degenerate size is not a whole-grid flatten.
	flatten.footprint_size = Vector2.ZERO
	gen.rebuild_now()
	t.check_almost_eq(flatten.footprint_size.x, 0.1, "footprint_size clamps to 0.1 m", 0.0001)
	t.check_almost_eq(h_at(gen, 5, 0), 25.0, "a 0.1 m footprint cannot reach 5 m: the surface is untouched there", 0.02)

## _falloff_cleared is write-only (nothing reads it): it exists so an explicit null falloff
## survives serialization, because Godot skips a null Object property that equals the default.
## The round trip is the observable effect, and it works through the setter called on load.
func test_flatten_null_falloff_survives_a_scene_round_trip() -> void:
	var node := TerrainFlattenModifier.new()
	t.check(node.falloff != null, "a fresh flatten starts with the default falloff curve")
	node.falloff = null
	t.check(node._falloff_cleared, "_falloff_cleared records the cleared state")
	var packed := PackedScene.new()
	t.check_eq(packed.pack(node), OK, "packing the modifier succeeds")
	var copy = packed.instantiate()
	t.check(copy != null, "the packed scene instantiates")
	if copy != null:
		t.check(copy.falloff == null, "the cleared falloff survives save/load (hard edge stays hard)")
		var restore := TerrainFlattenModifier.new()
		restore.falloff = _linear_curve(0.0, 1.0)
		t.check(not restore._falloff_cleared, "setting a curve clears the flag again")
		packed.pack(restore)
		var restored = packed.instantiate()
		t.check(restored != null and restored.falloff != null, "an explicit curve survives save/load")
		if restored != null:
			restored.free()
		restore.free()
		copy.free()
	node.free()

# --- evaluation space and the legacy stack -----------------------------------------------------

## space decides which pass applies a modifier: LOCAL the owner unit's own (delta) map, GROUP the
## nearest group composite right after the parent unit, GLOBAL the whole-terrain post pass.
func test_space_decides_which_pass_applies_the_modifier() -> void:
	var local_h := 0.0
	var group_h := 0.0
	for space in [TerrainTypes.Space.LOCAL, TerrainTypes.Space.GROUP]:
		var hill := make_field(10.0, Vector2(30, 30))
		var lift := TerrainClampModifier.new()
		lift.use_max = false
		lift.min_height = 15.0
		lift.space = space
		hill.add_child(lift)
		var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.base_height = 20.0), [hill])
		if space == TerrainTypes.Space.LOCAL:
			local_h = h_at(gen, 0, 0)
		else:
			group_h = h_at(gen, 0, 0)
	t.check_almost_eq(local_h, 35.0, "LOCAL: the field's own 10 m delta is raised to 15, then added to 20", 0.05)
	t.check_almost_eq(group_h, 30.0, "GROUP: the 30 m composite is already above the 15 m floor", 0.05)
	# A GLOBAL modifier runs after every field (post pass); a GROUP one only right after its own
	# parent unit, so a field placed *after* it still adds on top.
	var a := make_field(10.0, Vector2(20, 20))
	a.position = Vector3(-10, 0, 0)
	var b := make_field(10.0, Vector2(20, 20))
	b.position = Vector3(10, 0, 0)
	var cap := TerrainClampModifier.new()
	cap.use_min = false
	cap.max_height = 5.0
	cap.space = TerrainTypes.Space.GLOBAL
	var gen_post := build(make_generator(), [a, cap, b])
	t.check_almost_eq(h_at(gen_post, -10, 0), 5.0, "GLOBAL: the first hill is capped at 5", 0.02)
	t.check_almost_eq(h_at(gen_post, 10, 0), 5.0, "GLOBAL: the post pass also caps the second hill", 0.02)
	cap.space = TerrainTypes.Space.GROUP
	gen_post.rebuild_now()
	t.check_almost_eq(h_at(gen_post, -10, 0), 5.0, "GROUP: capped right after the first hill", 0.02)
	t.check_almost_eq(h_at(gen_post, 10, 0), 10.0,
		"GROUP: the second hill lands at its own 10 m, untouched by the earlier cap", 0.02)

## The card claims the legacy flat modifier properties still run as a virtual stack. They do not
## exist any more: TerrainFieldNode exposes domain/profile/relief/blend/mask/surface only, and no
## script under addons/terrainy has a smooth_/terrace_/remap_/flatten_/clamp_ modifier export
## (paint layers' smooth_radius is a brush property). Recorded as a GAP in the R3 report.
func test_legacy_flat_modifier_properties_are_gone() -> void:
	var f := TerrainFieldNode.new()
	var legacy: Array = []
	for p in f.get_property_list():
		var pname := String(p.get("name", ""))
		if pname.begins_with("smooth_") or pname.begins_with("terrace_") or pname.begins_with("remap_") \
				or pname.begins_with("flatten_") or pname.begins_with("clamp_"):
			legacy.append(pname)
	f.free()
	t.check(legacy.is_empty(), "TerrainFieldNode carries no flat modifier properties (found %s)" % str(legacy))
	# The equivalent node stack still produces the documented effect, which is what a legacy parity
	# test would have compared against.
	var ramp := _ramp_field()
	var terrace := TerrainTerraceModifier.new()
	terrace.step_height = 5.0
	terrace.smoothness = 0.0
	terrace.space = TerrainTypes.Space.LOCAL
	ramp.add_child(terrace)
	var gen := build(make_generator(), [ramp])
	t.check_almost_eq(h_at(gen, 21, 0), 5.0, "the node stack quantizes 9 m to the 5 m lattice", 0.01)
