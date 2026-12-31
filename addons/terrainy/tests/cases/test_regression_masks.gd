extends "res://addons/terrainy/tests/framework/test_case.gd"

## Deep regression: the mask layer.
##
## Covers the 27 exported properties of the eight mask resources plus the behavioural claims that
## are not properties: probability semantics, bounds/invert, owner vs generator space, the
## empty-array fail-closed contract of MaskSnapshot.weights, the polyline index in value_at, what
## height/slope an elevation/slope mask reads, two masks multiplying, and the three consumers
## (field, modifier, scatter).
##
## Every case asserts an OBSERVABLE effect - a composed height, a weight array value, an instance
## count, a fail-closed return - never an assign-and-read-back.

const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")
const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")
const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")

## Duck-typed stand-in for a mask snapshot whose band pass was abandoned: `weights` reports the
## failure exactly the way MaskSnapshot.weights does, with an EMPTY array instead of a half-filled
## one. Lets the consumers' fail-closed branch be exercised without provoking a real thread abort.
class EmptyMask:
	var invert: bool = false
	var bounds: Rect2 = Rect2()
	func weights(_grid, _rect, _dest, _threads: int = 1) -> PackedFloat32Array:
		return PackedFloat32Array()

# --- helpers ---------------------------------------------------------------------------------

func _global(height: float) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	return f

## Hard-edged region mask (falloff = null), so a probe is either fully in or fully out.
func _hard_region(size: Vector2, shape: int = TerrainTypes.RegionShape.RECTANGLE) -> TerrainMaskRegion:
	var m := TerrainMaskRegion.new()
	m.shape = shape
	m.size = size
	m.falloff = null
	return m

func _mask_ctx(gen: TerrainGenerator, owner: Node = null) -> Dictionary:
	var ctx := {"grid": gen.get_grid(), "generator": gen, "generator_xform": gen.global_transform}
	if owner != null:
		ctx["owner_xform"] = owner.global_transform
		ctx["owner_node"] = owner
	return ctx

func _scatter(density: float = 5.0) -> TerrainScatterNode:
	var s := TerrainScatterNode.new()
	s.mesh = BoxMesh.new()
	s.density = density
	return s

func _ramp_curve() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0, 0), 0, 0)
	c.add_point(Vector2(1, 1), 0, 0)
	return c

## Worst absolute deviation over two weight arrays, or INF when they differ in size.
func _worst_diff(a: PackedFloat32Array, b: PackedFloat32Array) -> float:
	if a.size() != b.size():
		return INF
	var worst := 0.0
	for i in a.size():
		worst = maxf(worst, absf(a[i] - b[i]))
	return worst

# --- TerrainMaskRegion: shape / size / offset / rotation -------------------------------------

## `shape` picks the normalized distance: a circle uses max(size)/2 as its radius, an ellipse
## normalizes the two half axes, a rectangle takes the larger of the two normalized axes.
func test_region_shape_selects_circle_ellipse_rectangle() -> void:
	var f := _global(5.0)
	var m := _hard_region(Vector2(20, 10), TerrainTypes.RegionShape.CIRCLE)
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "circle: centre")
	t.check_almost_eq(h_at(gen, 6, 6), 5.0, "circle: (6,6) is 8.49 m from the centre, r = 10")
	t.check_almost_eq(h_at(gen, 8, 4), 5.0, "circle: (8,4) is inside")
	m.shape = TerrainTypes.RegionShape.ELLIPSE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "ellipse: centre")
	t.check_almost_eq(h_at(gen, 6, 6), 0.0, "ellipse: (6,6) normalizes to 1.34")
	t.check_almost_eq(h_at(gen, 8, 4), 0.0, "ellipse: (8,4) normalizes to 1.13")
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "rectangle: centre")
	t.check_almost_eq(h_at(gen, 6, 6), 0.0, "rectangle: the short axis is exceeded at 6 m")
	t.check_almost_eq(h_at(gen, 8, 4), 5.0, "rectangle: (8,4) is inside 10 x 5")

## `offset` translates the footprint, `rotation` turns it (and its world bounds).
func test_region_offset_and_rotation_move_the_footprint() -> void:
	var f := _global(5.0)
	var m := _hard_region(Vector2(20, 4))
	m.offset = Vector2(16, 0)
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 16, 0), 5.0, "offset moves the footprint onto the offset")
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the origin is empty once the footprint moved")
	t.check_almost_eq(h_at(gen, 16, 3), 0.0, "outside the short axis of the moved footprint")
	var flat_bounds: Rect2 = m.make_snapshot(_mask_ctx(gen, f)).bounds
	t.check(flat_bounds.size.x > flat_bounds.size.y * 3.0, "unrotated bounds are wide (%s)" % str(flat_bounds.size))
	m.offset = Vector2.ZERO
	m.rotation = PI * 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 6), 5.0, "rotated 90 deg: 6 m along +Z is inside the long axis")
	t.check_almost_eq(h_at(gen, 6, 0), 0.0, "rotated 90 deg: 6 m along +X is outside")
	var turned: Rect2 = m.make_snapshot(_mask_ctx(gen, f)).bounds
	t.check(turned.size.y > turned.size.x * 3.0, "rotated bounds are tall (%s)" % str(turned.size))

## The default falloff curve is a ramp from the centre outward: weight 1 out to 30 % of the
## radius, then a smoothstep to 0 at the edge. A field masked that way reads as a density
## gradient, not as a boundary.
func test_region_falloff_is_a_density_ramp() -> void:
	var f := _global(5.0)
	var m := TerrainMaskRegion.new()  # circle, default falloff
	m.size = Vector2(20, 20)  # r = 10
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "centre: full weight")
	t.check_almost_eq(h_at(gen, 5, 0), 5.0, "halfway out: still full weight (e = 0.5 > 0.3)")
	# e = 1 - d = 0.1 -> smoothstep(0, 0.3, 0.1) = 0.2593
	t.check_almost_eq(h_at(gen, 9, 0), 5.0 * 0.2593, "at d = 0.9 the ramp gives 0.2593", 0.12)
	t.check_almost_eq(h_at(gen, 10.5, 0), 0.0, "outside the radius: 0")
	m.falloff = null
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 9, 0), 5.0, "falloff = null is a hard edge")

# --- TerrainMaskResource: strength / invert --------------------------------------------------

func test_strength_scales_the_field_weight() -> void:
	var f := _global(5.0)
	var m := _hard_region(Vector2(20, 20))
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "strength 1.0")
	m.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 2.5, "strength 0.5 halves the field's blend weight")
	m.strength = 0.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "strength 0 disables the mask everywhere")
	m.strength = 2.0
	t.check_almost_eq(m.strength, 1.0, "the setter clamps to 0..1")

## On a modifier the mask weight is the merge lerp factor, so strength 0.5 lands halfway
## between the pre-modifier height and the clamped one.
func test_strength_scales_a_modifier_lerp() -> void:
	var f := _global(10.0)
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.use_max = true
	clamp_mod.max_height = 0.0
	var m := _hard_region(Vector2(20, 20))
	m.strength = 0.5
	clamp_mod.mask = m
	var gen := build(make_generator(), [f, clamp_mod])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "half weight = half the way from 10 m to 0 m")
	t.check_almost_eq(h_at(gen, 20, 0), 10.0, "outside the mask the modifier does nothing")
	m.strength = 1.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "full weight = fully clamped")

## invert flips the value BEFORE strength scales it: inside the rect 1 -> 0 (stays 0),
## outside 0 -> 1 -> 0.5. Scaling first would give 5 m inside and 5 m outside.
func test_invert_flips_before_strength_scales() -> void:
	var f := _global(5.0)
	var m := _hard_region(Vector2(20, 20))
	m.invert = true
	m.strength = 0.5
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "inside: 1 inverted to 0, then scaled - still 0")
	t.check_almost_eq(h_at(gen, 20, 0), 2.5, "outside: 0 inverted to 1, then scaled to 0.5")
	var snap = m.make_snapshot(_mask_ctx(gen, f))
	t.check_almost_eq(snap.value_at(0, 0, 0, 0), 0.0, "value_at agrees inside")
	t.check_almost_eq(snap.value_at(20, 0, 0, 0), 0.5, "value_at agrees outside")

## An inverted mask is non-zero OUTSIDE its own bounds while `bounds` keeps describing the rect:
## that is exactly why the modifier's `mask.bounds` clip may only be used when `not invert`.
func test_inverted_mask_weights_are_one_outside_its_bounds() -> void:
	var gen := build(make_generator())
	var grid = gen.get_grid()
	var m := _hard_region(Vector2(6, 6))
	m.relative_to_owner = false
	var ctx := _mask_ctx(gen)
	# world x/z 20..25 - far outside the 6x6 rect around the generator origin (grid origin is -32)
	var rect := Rect2i(Vector2i(52, 52), Vector2i(6, 6))
	var plain: PackedFloat32Array = m.make_snapshot(ctx).weights(grid, rect, null, 4)
	t.check_eq(plain.size(), 36, "weights cover the whole rect")
	var worst_plain := 0.0
	for v in plain:
		worst_plain = maxf(worst_plain, absf(v))
	t.check_almost_eq(worst_plain, 0.0, "a non-inverted mask is 0 outside its rect")
	m.invert = true
	var snap_inv = m.make_snapshot(ctx)
	t.check(not snap_inv.bounds.has_point(Vector2(20, 20)), "the queried rect lies outside the bounds")
	var inverted: PackedFloat32Array = snap_inv.weights(grid, rect, null, 4)
	var lowest := 1.0
	for v in inverted:
		lowest = minf(lowest, v)
	t.check_almost_eq(lowest, 1.0, "every sample outside the bounds is 1 once inverted")

# --- relative_to_owner ----------------------------------------------------------------------

## The transform reference is the owner node (default) or the generator. Field and generator are
## moved independently, so each reference frame names a different world position.
func test_relative_to_owner_switches_the_reference_frame() -> void:
	var f := _global(5.0)
	f.position = Vector3(6, 0, 0)
	var m := _hard_region(Vector2(6, 6))
	f.mask = m
	var gen := make_generator()
	gen.position = Vector3(10, 0, 0)
	build(gen, [f])
	# owner-relative: the footprint sits on the field, i.e. world x = 10 (generator) + 6
	t.check_almost_eq(h_at(gen, 16, 0), 5.0, "owner-relative: the mask follows the field")
	t.check_almost_eq(h_at(gen, 10, 0), 0.0, "owner-relative: the generator origin is empty")
	m.relative_to_owner = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 10, 0), 5.0, "generator-relative: the mask sits on the generator")
	t.check_almost_eq(h_at(gen, 16, 0), 0.0, "generator-relative: the field position no longer matters")

# --- TerrainMaskPath: path_node / curve / width / falloff ------------------------------------

## path_node is resolved relative to the mask's OWNER and wins over `curve`; the corridor follows
## the Path3D's world transform, and `relative_to_owner` is inert in that branch (see the report:
## path_node always reads `path.global_transform`).
func test_path_node_binds_the_masked_corridor() -> void:
	var f := _global(3.0)
	var path := Path3D.new()
	path.name = "Route"
	path.curve = Curve3D.new()
	path.curve.add_point(Vector3(-30, 0, 0))
	path.curve.add_point(Vector3(0, 0, 0))
	path.curve.add_point(Vector3(30, 0, 0))
	f.add_child(path)
	var m := TerrainMaskPath.new()
	m.path_node = NodePath("Route")
	m.width = 8.0
	m.falloff = null
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "on the route")
	t.check_almost_eq(h_at(gen, 0, 5), 0.0, "outside the 8 m corridor")
	# A different standalone curve must not matter while path_node resolves - and changing it does
	# change the mask's signature, so this really is a recompose.
	var decoy := Curve3D.new()
	decoy.add_point(Vector3(-30, 0, 20))
	decoy.add_point(Vector3(30, 0, 20))
	m.curve = decoy
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "path_node takes precedence over curve")
	t.check_almost_eq(h_at(gen, 0, 20), 0.0, "the decoy curve is not used")
	m.relative_to_owner = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "relative_to_owner does not move a path_node corridor")
	# Moving the Path3D moves the corridor - once the composition is actually recomposed (see the
	# KNOWN GAP case below: the move alone does not invalidate it).
	path.position = Vector3(0, 0, 20)
	gen.force_rebuild()
	t.check(settle(gen), "settled after the forced rebuild")
	t.check_almost_eq(h_at(gen, 0, 20), 3.0, "the corridor follows the path node's transform")
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "and leaves its old place")

## A moved `Path3D` reaches the composition: `MaskSnapshot.signature` now carries the resolved
## polyline (size + 3 samples), so `plan.signature` changes and `RebuildController.start()` no longer
## takes the `compose_reused` branch with the old corridor.
func test_path_node_move_invalidates_the_composition() -> void:
	var f := _global(3.0)
	var path := Path3D.new()
	path.name = "Route"
	path.curve = Curve3D.new()
	path.curve.add_point(Vector3(-30, 0, 0))
	path.curve.add_point(Vector3(30, 0, 0))
	f.add_child(path)
	var m := TerrainMaskPath.new()
	m.path_node = NodePath("Route")
	m.width = 8.0
	m.falloff = null
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "built on the route")
	var rebuilds_before: int = gen.get_diagnostics()["rebuild_id"]
	path.position = Vector3(0, 0, 20)
	# The resolved polyline is part of the mask signature, so a plain rebuild recomposes and the
	# corridor follows the moved Path3D.
	gen.rebuild_now()
	t.check(settle(gen), "settled after the move")
	t.check(gen.get_diagnostics()["rebuild_id"] > rebuilds_before, "the rebuild did run")
	t.check_almost_eq(h_at(gen, 0, 20), 3.0, "the corridor followed the moved path")
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the old corridor is gone")

## A standalone `curve` is used when path_node is empty and is interpreted in the mask's own space.
func test_path_curve_is_relative_to_the_mask_space() -> void:
	var f := _global(2.0)
	f.position = Vector3(-20, 0, 0)  # owner sits at world x = 0, the generator at x = 20
	var m := TerrainMaskPath.new()
	# a route that runs along +Z, so a translation in X is visible
	var c := Curve3D.new()
	c.add_point(Vector3(0, 0, -30))
	c.add_point(Vector3(0, 0, 30))
	m.curve = c
	m.width = 10.0
	m.falloff = null
	f.mask = m
	var gen := make_generator()
	gen.position = Vector3(20, 0, 0)
	build(gen, [f])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "owner-relative: the curve is centred on the owner")
	t.check_almost_eq(h_at(gen, 6, 0), 0.0, "outside the 10 m corridor")
	t.check_almost_eq(h_at(gen, 20, 0), 0.0, "the generator's centre is not masked in owner space")
	m.relative_to_owner = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 20, 0), 2.0, "generator-relative: the curve moves onto the generator")
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "and is empty where it used to be")

func test_path_width_and_falloff_shape_the_corridor() -> void:
	var f := _global(3.0)
	var m := TerrainMaskPath.new()
	var c := Curve3D.new()
	c.add_point(Vector3(-30, 0, 0))
	c.add_point(Vector3(30, 0, 0))
	m.curve = c
	m.relative_to_owner = false
	m.width = 10.0
	m.falloff = null
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 4), 3.0, "inside the 10 m corridor")
	t.check_almost_eq(h_at(gen, 0, 6), 0.0, "outside it")
	m.width = 16.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 6), 3.0, "a wider corridor reaches 6 m")
	t.check_almost_eq(h_at(gen, 0, 9), 0.0, "and still stops at its half width")
	m.falloff = CurveLut.default_falloff()
	gen.rebuild_now()
	# e = 1 - d/half_width = 1 - 7/8 = 0.125 -> smoothstep(0, 0.3, 0.125) = 0.376
	t.check_almost_eq(h_at(gen, 0, 7), 3.0 * 0.376, "the falloff turns the edge into a density ramp", 0.2)
	t.check_almost_eq(h_at(gen, 0, 2), 3.0, "the corridor centre keeps full weight")

# --- TerrainMaskTexture: texture / use_luminance / size / offset / rotation -------------------

## The default reads the RED channel; `use_luminance` switches to the perceptual luminance.
## Pure green separates them completely (red 0, luminance 0.7152).
func test_texture_red_channel_versus_luminance() -> void:
	var img := Image.create(1, 1, false, Image.FORMAT_RGB8)
	img.set_pixel(0, 0, Color(0.0, 1.0, 0.0))
	var m := TerrainMaskTexture.new()
	m.texture = ImageTexture.create_from_image(img)
	m.size = Vector2(40, 40)
	var f := _global(4.0)
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the red channel of pure green is 0")
	m.use_luminance = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 4.0 * 0.7152, "the luminance of pure green is 0.7152", 0.05)
	m.use_luminance = false
	m.texture = null
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "no texture = empty mask, never weight 1")

## offset translates the image rect, rotation turns it around the owner.
func test_texture_offset_and_rotation_place_the_image() -> void:
	# 8x8 image, the -X/-Z quadrant red and everything else black, so the bilinear footprint of a
	# quadrant centre stays inside its own colour.
	var img := Image.create(8, 8, false, Image.FORMAT_RGB8)
	img.fill(Color(0, 0, 0))
	img.fill_rect(Rect2i(0, 0, 4, 4), Color(1, 0, 0))
	var m := TerrainMaskTexture.new()
	m.texture = ImageTexture.create_from_image(img)
	m.size = Vector2(40, 40)
	var f := _global(4.0)
	f.mask = m
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, -10, -10), 4.0, "the red quadrant")
	t.check_almost_eq(h_at(gen, 10, -10), 0.0, "the other quadrants are black")
	t.check_almost_eq(h_at(gen, -10, 10), 0.0, "the other quadrants are black")
	t.check_almost_eq(h_at(gen, 10, 10), 0.0, "the diagonal quadrant is black")
	m.offset = Vector2(20, 0)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -10, -10), 0.0, "the offset moved the image off that quadrant")
	t.check_almost_eq(h_at(gen, 10, -10), 4.0, "and onto the offset quadrant")
	m.offset = Vector2.ZERO
	m.rotation = PI * 0.5
	gen.rebuild_now()
	var left := h_at(gen, -10, -10)
	var up := h_at(gen, 10, -10)
	var down := h_at(gen, -10, 10)
	var right := h_at(gen, 10, 10)
	t.check_almost_eq(left, 0.0, "the red quadrant left its original corner")
	t.check((up > 3.5 and down < 0.5) or (down > 3.5 and up < 0.5),
		"the red quadrant moved to an adjacent corner (%.2f / %.2f)" % [up, down])
	t.check_almost_eq(right, 0.0, "the diagonal corner stays black")

# --- TerrainMaskElevation: min_height / max_height / softness --------------------------------

## The band is [min, max] with a symmetric smoothstep ramp of `softness` on both sides.
func test_elevation_band_and_softness() -> void:
	var gen := build(make_generator())
	var ctx := _mask_ctx(gen)
	var m := TerrainMaskElevation.new()
	m.min_height = 10.0
	m.max_height = 20.0
	m.softness = 4.0
	var snap = m.make_snapshot(ctx)
	t.check_almost_eq(snap.value_at(0, 0, 15.0, 0.0), 1.0, "inside the band")
	t.check_almost_eq(snap.value_at(0, 0, 8.0, 0.0), 0.5, "halfway down the lower ramp")
	t.check_almost_eq(snap.value_at(0, 0, 22.0, 0.0), 0.5, "halfway up the upper ramp")
	t.check_almost_eq(snap.value_at(0, 0, 5.0, 0.0), 0.0, "below min - softness")
	m.softness = 0.0
	snap = m.make_snapshot(ctx)
	t.check_almost_eq(snap.value_at(0, 0, 9.99, 0.0), 0.0, "hard band: just below min")
	t.check_almost_eq(snap.value_at(0, 0, 10.01, 0.0), 1.0, "hard band: just above min")
	t.check_almost_eq(snap.value_at(0, 0, 20.01, 0.0), 0.0, "hard band: just above max")
	m.min_height = 20.0
	m.max_height = 10.0
	snap = m.make_snapshot(ctx)
	t.check_almost_eq(snap.value_at(0, 0, 15.0, 0.0), 0.0, "an inverted band (min > max) matches nothing")

## A field's elevation mask reads the composite the field is about to blend INTO (pre-field), not
## its own post-blend height - and the mask is applied per compose, i.e. it is not frozen into the
## cached field evaluation.
func test_field_elevation_mask_reads_the_pre_field_composite() -> void:
	var a := _global(5.0)
	var b := _global(10.0)
	var band := TerrainMaskElevation.new()
	band.min_height = 4.0
	band.max_height = 6.0
	band.softness = 0.0
	b.mask = band
	var gen := build(make_generator(), [a, b])
	# a lands first -> the composite is 5 m, inside the band -> b contributes its 10 m
	t.check_almost_eq(h_at(gen, 0, 0), 15.0, "band matched the composite before b")
	a.profile_height = 20.0
	gen.rebuild_now()
	# the composite is 20 m now, outside the band -> b contributes nothing. A mask folded into the
	# cache would still report the old match (25 m).
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "the mask was re-evaluated against the new composite")

## Elevation is a WORLD height: `reference_y` is the generator's world Y, so the same local height
## leaves the band when the generator moves down.
func test_elevation_band_is_world_y() -> void:
	var f := _global(10.0)
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.use_max = true
	clamp_mod.max_height = 0.0
	var band := TerrainMaskElevation.new()
	band.min_height = 9.0
	band.max_height = 11.0
	band.softness = 0.0
	clamp_mod.mask = band
	var gen := make_generator()
	build(gen, [f, clamp_mod])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "10 m local is 10 m world at generator y = 0")
	gen.position = Vector3(0, -20, 0)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "the same 10 m local height is -10 m in world Y")

## A modifier's elevation mask reads `dest`, the map it is about to modify: everything the previous
## steps of the composition produced, nothing of its own.
func test_modifier_elevation_mask_reads_the_running_height() -> void:
	var f := _global(20.0)
	var lower := TerrainClampModifier.new()
	lower.use_min = false
	lower.use_max = true
	lower.max_height = 5.0
	var raise := TerrainClampModifier.new()
	raise.use_min = true
	raise.use_max = false
	raise.min_height = 12.0
	var band := TerrainMaskElevation.new()
	band.min_height = 15.0
	band.max_height = 100.0
	band.softness = 0.0
	raise.mask = band
	var gen := build(make_generator(), [f, lower, raise])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "the band read the running 5 m, so 15..100 m never matched")
	band.min_height = 0.0
	band.max_height = 6.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 12.0, "a band around the running 5 m lets the second clamp act")

# --- TerrainMaskSlope: min_degrees / max_degrees / softness_degrees --------------------------

func test_slope_band_and_softness_degrees() -> void:
	var gen := build(make_generator())
	var ctx := _mask_ctx(gen)
	var m := TerrainMaskSlope.new()
	m.min_degrees = 10.0
	m.max_degrees = 30.0
	m.softness_degrees = 5.0
	var snap = m.make_snapshot(ctx)
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 20.0), 1.0, "inside the band")
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 7.5), 0.5, "halfway down the lower ramp")
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 32.5), 0.5, "halfway up the upper ramp")
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 4.0), 0.0, "below min - softness")
	m.softness_degrees = 0.0
	snap = m.make_snapshot(ctx)
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 9.99), 0.0, "hard band: just below min")
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 10.01), 1.0, "hard band: just above min")
	t.check_almost_eq(snap.value_at(0, 0, 0.0, 30.01), 0.0, "hard band: just above max")

## A modifier's slope mask reads the slope of the map it is about to modify, not the original one.
func test_modifier_slope_mask_reads_the_running_slope() -> void:
	var ramp := make_field(30.0, Vector2(40, 40))
	ramp.region_shape = TerrainTypes.RegionShape.RECTANGLE
	ramp.domain_falloff = null
	ramp.profile = _ramp_curve()
	var flatten := TerrainFlattenModifier.new()
	flatten.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	flatten.target_height = 0.0
	flatten.footprint_size = Vector2(64, 64)
	flatten.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	flatten.falloff = null
	var raise := TerrainFlattenModifier.new()
	raise.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	raise.target_height = 5.0
	raise.footprint_size = Vector2(64, 64)
	raise.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	raise.falloff = null
	var steep := TerrainMaskSlope.new()
	steep.min_degrees = 20.0
	steep.max_degrees = 90.0
	steep.softness_degrees = 0.0
	raise.mask = steep
	var gen := build(make_generator(), [ramp, flatten, raise])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the flattened map has no slope, so the steep band missed")
	steep.min_degrees = 0.0
	steep.max_degrees = 2.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "a band around the running 0 deg lets the second flatten act")

# --- TerrainMaskPaint: layer_name ------------------------------------------------------------

## A missing layer, an empty name or a layer of the wrong kind all degrade to weight 0 - never to 1.
func test_paint_mask_degrades_to_zero_without_a_mask_layer() -> void:
	var gen := make_generator()
	var other := TerrainPaintLayer.new()
	other.name = "Heights"
	other.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(other)
	var f := _global(3.0)
	var m := TerrainMaskPaint.new()
	f.mask = m
	build(gen, [f])
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "an empty layer_name is an empty mask")
	m.layer_name = "Missing"
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "an unknown layer name is an empty mask")
	m.layer_name = "Heights"
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "a layer that is not a MASK layer is an empty mask")

## The painted mask is referenceable by a modifier and by a scatter node as well as by a field.
func test_paint_mask_gates_a_modifier_and_a_scatter() -> void:
	var gen := make_generator()
	var layer := TerrainPaintLayer.new()
	layer.name = "Clearing"
	layer.kind = TerrainPaintLayer.PaintKind.MASK
	gen.add_child(layer)
	var f := _global(10.0)
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.use_max = true
	clamp_mod.max_height = 0.0
	var m := TerrainMaskPaint.new()
	m.layer_name = "Clearing"
	clamp_mod.mask = m
	var s := _scatter(4.0)
	s.placement_scope = TerrainTypes.Space.GLOBAL
	s.masks = [m]
	var gen2 := build(gen, [f, clamp_mod, s])
	gen2.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3.ZERO, 8.0, 1.0)])
	gen2.rebuild_now()
	t.check(settle(gen2), "settled after the stroke")
	t.check_almost_eq(h_at(gen2, 0, 0), 0.0, "the modifier clamps inside the stroke")
	t.check_almost_eq(h_at(gen2, 24, 0), 10.0, "and leaves the rest alone")
	var placed := ScatterBuilder.collect(gen2, s)
	t.check(placed.size() > 0, "the scatter placed instances in the painted area (%d)" % placed.size())
	var worst := 0.0
	for xf in placed:
		worst = maxf(worst, Vector2(xf.origin.x, xf.origin.z).length())
	t.check(worst <= 8.5, "every instance is inside the 8 m stroke (worst %.2f m)" % worst)

# --- TerrainMaskOwnerShape: use_shape_falloff ------------------------------------------------

## The mask inherits the owner's parent shape at snapshot time: instances follow the shape, and
## `use_shape_falloff` turns the hard footprint edge into the shape's own density ramp.
func test_owner_shape_mask_confines_and_follows_the_shape() -> void:
	var shape := make_field(5.0, Vector2(30, 30))
	shape.region_shape = TerrainTypes.RegionShape.RECTANGLE
	var s := _scatter(25.0)
	s.placement_scope = TerrainTypes.Space.GLOBAL  # isolate the mask from the placement scope
	var m := TerrainMaskOwnerShape.new()
	m.use_shape_falloff = false
	s.masks = [m]
	shape.add_child(s)
	var gen := build(make_generator(), [shape])
	var hard := ScatterBuilder.collect(gen, s)
	t.check(hard.size() > 100, "instances placed inside the shape (%d)" % hard.size())
	var worst := 0.0
	for xf in hard:
		worst = maxf(worst, maxf(absf(xf.origin.x), absf(xf.origin.z)))
	t.check(worst <= 15.5, "all of them inside the 30 x 30 shape (worst %.2f m)" % worst)
	m.use_shape_falloff = true
	gen.rebuild_now()
	t.check(settle(gen), "settled after the falloff change")
	var soft := ScatterBuilder.collect(gen, s)
	t.check(soft.size() < hard.size(), "the shape's falloff thins the edge band (%d < %d)" % [soft.size(), hard.size()])
	t.check(soft.size() > hard.size() / 3, "but does not empty the shape (%d)" % soft.size())
	shape.position = Vector3(20, 0, 0)
	gen.rebuild_now()
	t.check(settle(gen), "settled after moving the shape")
	var moved := ScatterBuilder.collect(gen, s)
	t.check(moved.size() > 0, "instances follow the moved shape (%d)" % moved.size())
	var low := 1000.0
	for xf in moved:
		low = minf(low, xf.origin.x)
	t.check(low >= 4.5, "none of them stayed behind (min x %.2f)" % low)

## A scatter whose owner has no region-shaped parent has nothing to inherit: the mask must keep
## every instance instead of silently deleting them all.
func test_owner_shape_mask_without_a_region_owner_keeps_everything() -> void:
	var s := _scatter(5.0)
	var m := TerrainMaskOwnerShape.new()
	s.masks = [m]
	var gen := build(make_generator(), [s])
	var with_mask := ScatterBuilder.collect(gen, s).size()
	s.masks = []
	gen.rebuild_now()
	t.check(settle(gen), "settled after removing the mask")
	var without := ScatterBuilder.collect(gen, s).size()
	t.check(with_mask > 100, "there are instances to keep (%d)" % with_mask)
	t.check_eq(with_mask, without, "a detached owner-shape mask keeps every instance")

# --- probability semantics: masks multiply ------------------------------------------------

## Scatter multiplies every mask into ONE keep probability and compares the candidate's roll
## against it (`keep_roll >= keep`), so two masks compose as a product and a weight of 0.5 reads
## as half the density - not as a shifted boundary.
func test_two_scatter_masks_multiply_as_a_probability() -> void:
	var s := _scatter(6.0)
	s.placement_scope = TerrainTypes.Space.GLOBAL
	var gen := build(make_generator(), [s])
	var all_count := ScatterBuilder.collect(gen, s).size()
	t.check(all_count > 200, "unmasked candidates placed (%d)" % all_count)
	var left := _hard_region(Vector2(32, 64))
	left.offset = Vector2(-16, 0)
	left.relative_to_owner = false
	var right := _hard_region(Vector2(32, 64))
	right.offset = Vector2(16, 0)
	right.relative_to_owner = false
	s.masks = [left]
	gen.rebuild_now()
	t.check(settle(gen), "settled with one mask")
	var half := ScatterBuilder.collect(gen, s)
	t.check(half.size() > 20 and half.size() < all_count, "one half-mask keeps part of the terrain (%d)" % half.size())
	for xf in half:
		t.check(xf.origin.x <= 0.5, "instances stay in the masked half (x = %.2f)" % xf.origin.x)
	s.masks = [left, right]
	gen.rebuild_now()
	t.check(settle(gen), "settled with both masks")
	t.check_eq(ScatterBuilder.collect(gen, s).size(), 0, "the product of two disjoint masks is 0")
	s.masks = [left, left]
	gen.rebuild_now()
	t.check(settle(gen), "settled with the same mask twice")
	t.check_eq(ScatterBuilder.collect(gen, s).size(), half.size(), "multiplying by 1 changes nothing")
	# A uniform weight of 0.5 is a density factor of one half.
	var thin := _hard_region(Vector2(400, 400))
	thin.relative_to_owner = false
	thin.strength = 0.5
	s.masks = [thin]
	gen.rebuild_now()
	t.check(settle(gen), "settled with the half-strength mask")
	var thinned := ScatterBuilder.collect(gen, s).size()
	t.check_in_range(float(thinned) / float(all_count), 0.35, 0.65,
		"a uniform 0.5 weight halves the density (%d of %d)" % [thinned, all_count])

# --- the three consumers: field, modifier, scatter, on one mask instance -------------------

func test_one_mask_instance_gates_a_field_a_modifier_and_a_scatter() -> void:
	var m := _hard_region(Vector2(12, 12))
	m.relative_to_owner = false
	var f := _global(10.0)
	f.mask = m
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.use_max = true
	clamp_mod.max_height = 2.0
	clamp_mod.mask = m
	var s := _scatter(6.0)
	s.placement_scope = TerrainTypes.Space.GLOBAL
	s.masks = [m]
	var gen := build(make_generator(), [f, clamp_mod, s])
	t.check(settle(gen), "settled")
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "field + modifier both act inside the one mask")
	t.check_almost_eq(h_at(gen, 24, 0), 0.0, "and neither acts outside it")
	var placed := ScatterBuilder.collect(gen, s)
	t.check(placed.size() > 0, "the scatter placed inside the same mask (%d)" % placed.size())
	var worst := 0.0
	for xf in placed:
		worst = maxf(worst, maxf(absf(xf.origin.x), absf(xf.origin.z)))
	t.check(worst <= 6.5, "every instance is inside the shared mask (worst %.2f m)" % worst)

# --- MaskSnapshot.weights contract ----------------------------------------------------------

## One value per sample of the rect, and bit-identical whether the pass runs inline or on 8 bands
## (the invert/strength post-pass is applied per band, not only to the first one).
func test_mask_weights_are_full_length_and_band_independent() -> void:
	var gen := build(make_generator())
	var grid = gen.get_grid()
	var rect: Rect2i = grid.full_rect()
	var dest := HMap.new(rect)
	for y in rect.size.y:
		for x in rect.size.x:
			dest.data[y * rect.size.x + x] = float(y) * 0.25
	var elev := TerrainMaskElevation.new()
	elev.min_height = 4.0
	elev.max_height = 8.0
	elev.softness = 1.0
	var ctx := _mask_ctx(gen)
	var serial: PackedFloat32Array = elev.make_snapshot(ctx).weights(grid, rect, dest, 1)
	var banded: PackedFloat32Array = elev.make_snapshot(ctx).weights(grid, rect, dest, 8)
	t.check_eq(serial.size(), rect.size.x * rect.size.y, "one value per sample")
	t.check_eq(banded.size(), serial.size(), "banding does not change the length")
	t.check_almost_eq(_worst_diff(serial, banded), 0.0, "banded weights are bit-identical to serial")
	var lowest := 1.0
	var highest := 0.0
	for v in serial:
		lowest = minf(lowest, v)
		highest = maxf(highest, v)
	t.check_almost_eq(lowest, 0.0, "the ramp leaves the band and gives 0")
	t.check_almost_eq(highest, 1.0, "and enters it at full weight")
	# inverted + scaled on 8 bands: the post-pass must reach every band, not only the first rows
	var region := _hard_region(Vector2(12, 12))
	region.relative_to_owner = false
	region.invert = true
	region.strength = 0.5
	var rs: PackedFloat32Array = region.make_snapshot(ctx).weights(grid, rect, null, 1)
	var rb: PackedFloat32Array = region.make_snapshot(ctx).weights(grid, rect, null, 8)
	t.check_almost_eq(_worst_diff(rs, rb), 0.0, "invert/strength are band independent")
	var min_banded := 1.0
	var max_banded := 0.0
	var mid_row: float = rb[(rect.size.y / 2) * rect.size.x + 4]
	for v in rb:
		min_banded = minf(min_banded, v)
		max_banded = maxf(max_banded, v)
	t.check_almost_eq(min_banded, 0.0, "inside the inverted rect: 0")
	t.check_almost_eq(max_banded, 0.5, "outside it: 1 inverted and scaled to 0.5")
	t.check_almost_eq(mid_row, 0.5, "a middle row was post-processed too")

## The documented fail-closed contract: an empty weight array means "unusable", and both consumers
## refuse to act on it - the modifier keeps the map it had, the composer publishes nothing of that
## field. Zeros would instead be a legal mask value (and an inverted one would read as full).
func test_empty_mask_weights_fail_closed() -> void:
	var grid := TerrainGrid.new(32, 32.0)
	var dest := HMap.new(grid.full_rect(), 5.0)
	var snap := ModifierSnapshot.new()
	snap.op = ModifierSnapshot.Op.CLAMP
	snap.use_min = false
	snap.use_max = true
	snap.clamp_max = 2.0
	snap.mask = EmptyMask.new()
	var ok: bool = snap.apply(dest, grid, 0.0, 1.0, 4)
	t.check(not ok, "an empty weight array aborts the modifier pass")
	t.check_almost_eq(dest.get_at(0, 0), 5.0, "and the map keeps its previous heights")
	t.check_almost_eq(dest.get_at(16, 16), 5.0, "in the middle of the pass too")
	var f := _global(10.0)
	f.mask = _hard_region(Vector2(20, 20))
	var gen := build(make_generator(32, 32.0), [f])
	var g2 = gen.get_grid()
	var plan = PlanBuilder.build(gen, gen.composition_context(g2, [], []))
	var patched := 0
	for unit in plan.all_units():
		if unit.kind == CompositionPlan.UnitKind.FIELD and unit.mask != null:
			unit.mask = EmptyMask.new()
			patched += 1
	t.check_eq(patched, 1, "the field's mask snapshot was replaced")
	var composer = Composer.new()
	composer.worker_threads = 4
	var out = composer.compose(plan, g2, 0.0)
	t.check(composer.failed, "the composer flags the abandoned mask pass")
	t.check_almost_eq(out.get_at(16, 16), 0.0, "and nothing of that field reached the composite")

## The PATH branch rasterizes its own band rows (`Raster.rasterize_polyline` per band). A segment
## only visits the samples of its own bounding box, so the split must not change a single weight.
func test_path_weights_are_band_independent() -> void:
	var gen := build(make_generator())
	var grid = gen.get_grid()
	var rect: Rect2i = grid.full_rect()
	var curve := Curve3D.new()
	for i in 41:
		curve.add_point(Vector3(-30.0 + float(i) * 1.5, 0.0, 9.0 * sin(float(i) * 0.5)))
	var m := TerrainMaskPath.new()
	m.curve = curve
	m.relative_to_owner = false
	m.width = 8.0
	m.falloff = CurveLut.default_falloff()
	var ctx := _mask_ctx(gen)
	var serial: PackedFloat32Array = m.make_snapshot(ctx).weights(grid, rect, null, 1)
	var banded: PackedFloat32Array = m.make_snapshot(ctx).weights(grid, rect, null, 8)
	t.check_eq(serial.size(), rect.size.x * rect.size.y, "one value per sample")
	t.check_eq(banded.size(), serial.size(), "banding does not change the length")
	t.check_almost_eq(_worst_diff(serial, banded), 0.0, "path weights are band independent")
	var inside := 0
	var outside := 0
	for y in rect.size.y:
		for x in rect.size.x:
			var v: float = serial[y * rect.size.x + x]
			if v > 0.0:
				inside += 1
			else:
				outside += 1
	t.check(inside > 0 and outside > 0, "the corridor covers part of the grid (%d / %d)" % [inside, outside])
	# the weight is 1 on the centre line and 0 beyond the 8 m width
	var mid: Vector2 = grid.sample_of(Vector2(0.0, 0.0))
	var on_line: float = serial[int(mid.y) * rect.size.x + int(mid.x)]
	t.check_almost_eq(on_line, 1.0, "the centre line has full weight")
	var off_line: Vector2 = grid.sample_of(Vector2(0.0, 20.0))
	t.check_almost_eq(serial[int(off_line.y) * rect.size.x + int(off_line.x)], 0.0,
		"20 m beside the route is empty")

## The query API's mask path now uses the composed surface's real height and slope. It used to pass
## `0.0` for the slope, so a SLOPE mask was always evaluated at 0 degrees and hid every field it
## should keep.
func test_get_fields_at_evaluates_slope_masks_with_the_real_slope() -> void:
	# The query API passed slope 0.0 to `MaskSnapshot.value_at`, so a slope mask never matched there
	# although the compose matches it. Scene: a steep ramp under a small, slope-masked field.
	var ramp := make_field(30.0, Vector2(40, 40))
	ramp.region_shape = TerrainTypes.RegionShape.RECTANGLE
	ramp.domain_falloff = null
	ramp.profile = _ramp_curve()
	ramp.blend_mode = TerrainTypes.BlendMode.REPLACE
	var gated := make_field(1.0, Vector2(8, 8), Vector3(10, 0, 0))
	gated.blend_mode = TerrainTypes.BlendMode.ADD
	var m := TerrainMaskSlope.new()
	m.min_degrees = 5.0
	m.max_degrees = 90.0
	m.softness_degrees = 0.0
	gated.mask = m
	var gen := build(make_generator(), [ramp, gated])
	var slope := gen.get_slope_deg_at(Vector3(10, 0, 0))
	t.check(slope > 5.0, "the composed surface is steep at the probe (%.1f deg)" % slope)
	var snap = m.make_snapshot(_mask_ctx(gen, gated))
	t.check_almost_eq(snap.value_at(10.0, 0.0, h_at(gen, 10, 0), slope), 1.0,
		"the mask allows at the real slope")
	t.check_almost_eq(snap.value_at(10.0, 0.0, h_at(gen, 10, 0), 0.0), 0.0,
		"and blocks at the hard-coded 0 deg the API used to pass")
	var found := gen.get_fields_at(Vector3(10, 0, 0))
	t.check(found.has(gated), "the query API sees the slope-masked field")

# --- value_at and the polyline index --------------------------------------------------------

## `value_at` on a long multi-segment polyline goes through Raster.polyline_index instead of a
## linear segment scan. Measured, not assumed: the per-query cost stays in the microsecond range
## and the index agrees with the reference scan inside the corridor.
func test_long_polyline_value_at_stays_cheap() -> void:
	var gen := build(make_generator())
	var curve := Curve3D.new()
	for i in 121:
		curve.add_point(Vector3(-30.0 + float(i) * 0.5, 0.0, 10.0 * sin(float(i) * 0.6)))
	var m := TerrainMaskPath.new()
	m.curve = curve
	m.relative_to_owner = false
	m.width = 6.0
	var snap = m.make_snapshot(_mask_ctx(gen))
	var points: PackedVector3Array = snap.polyline
	t.check(points.size() > 150, "the curve baked into a long polyline (%d points)" % points.size())
	var t0 := Time.get_ticks_usec()
	var index = Raster.polyline_index(points, snap.half_width)
	var build_us := Time.get_ticks_usec() - t0
	t.check(build_us < 250000, "building the bucket index stays under 250 ms (%.2f ms)" % (build_us / 1000.0))
	t.check(Raster.polyline_index(points, snap.half_width) == index, "the index is cached per polyline")
	var queries := 4000
	var hits := 0
	t0 = Time.get_ticks_usec()
	for i in queries:
		var wx := -32.0 + fmod(float(i) * 0.37, 64.0)
		var wz := -32.0 + fmod(float(i) * 0.71, 64.0)
		if snap.value_at(wx, wz, 0.0, 0.0) > 0.0:
			hits += 1
	var total_us := Time.get_ticks_usec() - t0
	var per_query := float(total_us) / float(queries)
	# The pre-index reference: a linear segment scan for the same query pattern. Measured here, not
	# quoted, so the ratio stays honest if the polyline or the box changes.
	var reference_queries := 200
	var ref_t0 := Time.get_ticks_usec()
	for i in reference_queries:
		var wx := -32.0 + fmod(float(i) * 0.37, 64.0)
		var wz := -32.0 + fmod(float(i) * 0.71, 64.0)
		Raster.polyline_nearest(points, wx, wz)
	var reference_us := float(Time.get_ticks_usec() - ref_t0) / float(reference_queries)
	print("[regression-masks] polyline %d points, index %.2f ms, %d value_at queries in %.2f ms (%.3f us/query, %d hits), linear scan %.3f us/query (%.1fx)" % [
		points.size(), build_us / 1000.0, queries, total_us / 1000.0, per_query, hits,
		reference_us, reference_us / maxf(per_query, 0.001)])
	t.check(hits > 100, "some queries land in the corridor (%d)" % hits)
	t.check(total_us < 400000, "4000 queries stay under 400 ms (%.1f us/query)" % per_query)
	t.check(reference_us > per_query * 2.0,
		"the bucketed index beats the linear scan (%.3f vs %.3f us/query)" % [per_query, reference_us])
	# parity with the reference scan for the queries the index is allowed to answer exactly
	var compared := 0
	var worst := 0.0
	for i in 200:
		var wx := -32.0 + fmod(float(i) * 1.7, 64.0)
		var wz := -32.0 + fmod(float(i) * 3.1, 64.0)
		var ref: Vector2 = Raster.polyline_nearest(points, wx, wz)
		if ref.x >= snap.half_width:
			continue
		var got: Vector2 = index.nearest(wx, wz)
		worst = maxf(worst, absf(got.x - ref.x))
		compared += 1
	t.check(compared > 20, "enough in-corridor queries to compare (%d)" % compared)
	t.check(worst < 0.001, "the index matches the reference scan inside the corridor (worst %.6f m)" % worst)

# --- declared defaults ----------------------------------------------------------------------

## The 27 exported properties of the mask family, pinned at their declared defaults. A silent
## default change in a data resource rewrites every scene that never set the property, so this row
## is asserted even though read-back alone proves nothing about behaviour (the cases above do that).
func test_mask_defaults() -> void:
	var base := TerrainMaskResource.new()
	t.check_eq(base.invert, false, "TerrainMaskResource.invert = false")
	t.check_almost_eq(base.strength, 1.0, "TerrainMaskResource.strength = 1.0")
	t.check_eq(base.relative_to_owner, true, "TerrainMaskResource.relative_to_owner = true")
	var region := TerrainMaskRegion.new()
	t.check_eq(region.shape, TerrainTypes.RegionShape.CIRCLE, "TerrainMaskRegion.shape = Circle")
	t.check_eq(region.size, Vector2(32, 32), "TerrainMaskRegion.size = (32, 32)")
	t.check_eq(region.offset, Vector2.ZERO, "TerrainMaskRegion.offset = ZERO")
	t.check_almost_eq(region.rotation, 0.0, "TerrainMaskRegion.rotation = 0")
	t.check(region.falloff != null and region.falloff.point_count == 3, "TerrainMaskRegion.falloff = default curve")
	t.check_eq(region._falloff_cleared, false, "TerrainMaskRegion._falloff_cleared = false")
	var path := TerrainMaskPath.new()
	t.check(path.path_node.is_empty(), "TerrainMaskPath.path_node = empty")
	t.check(path.curve == null, "TerrainMaskPath.curve = null")
	t.check_almost_eq(path.width, 8.0, "TerrainMaskPath.width = 8")
	t.check(path.falloff != null, "TerrainMaskPath.falloff = default curve")
	t.check_eq(path._falloff_cleared, false, "TerrainMaskPath._falloff_cleared = false")
	var tex := TerrainMaskTexture.new()
	t.check(tex.texture == null, "TerrainMaskTexture.texture = null")
	t.check_eq(tex.use_luminance, false, "TerrainMaskTexture.use_luminance = false")
	t.check_eq(tex.size, Vector2(64, 64), "TerrainMaskTexture.size = (64, 64)")
	t.check_eq(tex.offset, Vector2.ZERO, "TerrainMaskTexture.offset = ZERO")
	t.check_almost_eq(tex.rotation, 0.0, "TerrainMaskTexture.rotation = 0")
	var elev := TerrainMaskElevation.new()
	t.check_almost_eq(elev.min_height, 0.0, "TerrainMaskElevation.min_height = 0")
	t.check_almost_eq(elev.max_height, 50.0, "TerrainMaskElevation.max_height = 50")
	t.check_almost_eq(elev.softness, 2.0, "TerrainMaskElevation.softness = 2")
	var slope := TerrainMaskSlope.new()
	t.check_almost_eq(slope.min_degrees, 0.0, "TerrainMaskSlope.min_degrees = 0")
	t.check_almost_eq(slope.max_degrees, 35.0, "TerrainMaskSlope.max_degrees = 35")
	t.check_almost_eq(slope.softness_degrees, 5.0, "TerrainMaskSlope.softness_degrees = 5")
	var paint := TerrainMaskPaint.new()
	t.check_eq(paint.layer_name, "", "TerrainMaskPaint.layer_name = \"\"")
	var owner_shape := TerrainMaskOwnerShape.new()
	t.check_eq(owner_shape.use_shape_falloff, true, "TerrainMaskOwnerShape.use_shape_falloff = true")

# --- the cleared-falloff serialization vehicle ----------------------------------------------

## `_falloff_cleared` has no read site in the code; it exists so that an explicitly cleared
## (`falloff = null`) hard edge survives a save/load round trip, because Godot does not serialize
## a null object property. Pin the behaviour it is there for.
func test_cleared_falloff_survives_a_round_trip() -> void:
	var region := TerrainMaskRegion.new()
	t.check(region.falloff != null, "a fresh region mask has the default curve")
	region.falloff = null
	t.check(region._falloff_cleared, "clearing the curve records the cleared state")
	var region_path := "user://regression_mask_region_cleared.tres"
	t.check_eq(ResourceSaver.save(region, region_path), OK, "region mask saved")
	var region_back = ResourceLoader.load(region_path, "", ResourceLoader.CACHE_MODE_IGNORE)
	t.check(region_back != null, "region mask reloaded")
	if region_back != null:
		t.check(region_back.falloff == null, "the cleared curve is still cleared after the round trip")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(region_path))
	var path_mask := TerrainMaskPath.new()
	path_mask.falloff = null
	var path_file := "user://regression_mask_path_cleared.tres"
	t.check_eq(ResourceSaver.save(path_mask, path_file), OK, "path mask saved")
	var path_back = ResourceLoader.load(path_file, "", ResourceLoader.CACHE_MODE_IGNORE)
	if path_back != null:
		t.check(path_back.falloff == null, "the path mask keeps its hard edge too")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path_file))
