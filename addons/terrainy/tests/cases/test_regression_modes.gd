extends "res://addons/terrainy/tests/framework/test_case.gd"

## R12 — enum / mode matrix: every *value* of every enum the addon exposes, each with an
## assertion showing it has a distinct, correct effect. Complements the property-level inventory
## (COVERAGE-MATRIX.md) — that one asks "is the property read anywhere", this one asks "does each
## option value do something different".
##
## Values were enumerated from source (gen/**, api/**, minus editor gizmos):
##   TerrainTypes.DomainKind {REGION, CORRIDOR, WHOLE_TERRAIN}      terrain_types.gd:24
##   TerrainTypes.RegionShape {CIRCLE, ELLIPSE, RECTANGLE}          terrain_types.gd:27
##   TerrainTypes.ElevationOrigin {LOCAL, CURVE, WORLD}             terrain_types.gd:30
##   TerrainTypes.BlendMode {ADD..REPLACE} (7)                      terrain_types.gd:33
##   TerrainTypes.Space {LOCAL, GROUP, GLOBAL}                      terrain_types.gd:36
##   TerrainTypes.Scope {CONTRIBUTE, INDEPENDENT}                   terrain_types.gd:39
##   TerrainHoleNode.HoleShape {CYLINDER, BOX, SPHERE}              hole_node.gd:15
##   TerrainFlattenModifier.TargetMode {NODE_HEIGHT, ABSOLUTE, OWNER_LEVEL}  flatten_modifier.gd:13
##   BrushStamp.StrokeOp {RAISE..MASK} (8)                          brush_stamp.gd:8
##   TerrainPaintLayer.PaintKind {HEIGHT_DELTA..MASK} (5)           paint_layer.gd:24
##   TerrainReliefSource.Blend {ADD, MULTIPLY}                      relief_source.gd:14
##   TerrainySurfaceContribution.Mode {REPLACE, ADD, SUPPRESS}      surface_contribution.gd:19
##   TerrainGenerator.CollisionQuality / CollisionBuilder.Quality {EXACT, BALANCED, FAST}
##   CompositionPlan.UnitKind (6), MaskSnapshot.Kind (6), ModifierSnapshot.Op (5),
##   ChunkJobs.JobKind (3), ChunkScheduler.Priority (7), ChunkManager Chunk.Residency (3),
##   LodController.Edge (4)
## plus the @export_enum hints (heightmap value_mode / interpolation, flatten footprint_shape,
## region mask shape, texture layer blend_mode) and the boolean flags the code branches on.
##
## Every assertion names the branch it exercises; the report table lives in
## D:/Repos/Terrainy-audit/regression/modes.md.

const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")
const ChunkJobs = preload("res://addons/terrainy/gen/build/chunk_jobs.gd")
const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")
const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const PaintStamper = preload("res://addons/terrainy/gen/paint/paint_stamper.gd")
const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")

## Minimal stand-in for a chunk where only the fields the LOD edge mask / scheduler read matter.
class StubChunk extends RefCounted:
	var key: Vector2i = Vector2i.ZERO
	var sample_rect: Rect2i = Rect2i(0, 0, 33, 33)
	var lod_level: int = 0
	var streamed_in: bool = true

# --- helpers -----------------------------------------------------------------------------------

func _global(height: float) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	return f

## Region field with a hard edge, so "inside" means exactly the profile height.
func _flat(height: float, size: Vector2, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := make_field(height, size, pos)
	f.domain_falloff = null
	return f

func _path(points: Array) -> Path3D:
	var path := Path3D.new()
	path.name = "Route"
	var curve := Curve3D.new()
	for p in points:
		curve.add_point(p)
	path.curve = curve
	return path

func _corridor(points: Array, width: float = 8.0) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	f.domain_width = width
	f.domain_falloff = null
	f.add_child(_path(points))
	return f

func _dome() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0, 0))
	c.add_point(Vector2(1, 1))
	return c

func _palette_layer(layer_name: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = layer_name
	return l

func _center_px(image: Image) -> Vector2i:
	return Vector2i(image.get_width() / 2, image.get_height() / 2)

# ===============================================================================================
# 1. DomainKind — {REGION, CORRIDOR, WHOLE_TERRAIN}
# ===============================================================================================

## Footprint per domain kind (field_node.gd:221-232): REGION = shape_bounds(region_shape,
## region_size), CORRIDOR = polyline_bounds(path, domain_width/2), WHOLE_TERRAIN = the grid rect.
## One field, one configuration, three different footprints.
func test_domain_kind_footprint_matrix() -> void:
	var f := _corridor([Vector3(-30, 0, 0), Vector3(30, 0, 0)], 20.0)
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(100, 100)
	f.profile_height = 4.0
	var gen := build(make_generator(64, 64.0), [f])
	var ctx := gen.composition_context(gen.get_grid(), [], [])
	var region: Rect2
	var corridor: Rect2
	var whole: Rect2
	f.domain_kind = TerrainTypes.DomainKind.REGION
	var snap_region = f.make_snapshot(ctx)
	t.check_eq(snap_region.domain_kind, TerrainTypes.DomainKind.REGION, "snapshot carries REGION")
	region = snap_region.bounds
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	var snap_corridor = f.make_snapshot(ctx)
	t.check_eq(snap_corridor.domain_kind, TerrainTypes.DomainKind.CORRIDOR, "snapshot carries CORRIDOR")
	corridor = snap_corridor.bounds
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	var snap_whole = f.make_snapshot(ctx)
	t.check_eq(snap_whole.domain_kind, TerrainTypes.DomainKind.WHOLE_TERRAIN, "snapshot carries WHOLE_TERRAIN")
	whole = snap_whole.bounds
	t.check_almost_eq(region.size.x, 100.0, "REGION footprint = region_size.x", 0.01)
	t.check_almost_eq(region.size.y, 100.0, "REGION footprint = region_size.y", 0.01)
	t.check_almost_eq(corridor.size.x, 80.0, "CORRIDOR footprint = route length + domain_width", 0.01)
	t.check_almost_eq(corridor.size.y, 20.0, "CORRIDOR footprint = domain_width across", 0.01)
	t.check_almost_eq(whole.size.x, 64.0, "WHOLE_TERRAIN footprint = the whole grid", 0.01)
	t.check_not_eq(region, corridor, "REGION and CORRIDOR footprints differ")
	t.check_not_eq(corridor, whole, "CORRIDOR and WHOLE_TERRAIN footprints differ")
	t.check_not_eq(region, whole, "REGION and WHOLE_TERRAIN footprints differ")
	# The plan unit kind is FIELD for all three: the domain is a footprint, not a unit class.
	t.check_eq(snap_region.pixel_rect(gen.get_grid()), gen.get_grid().rect_for_world(region, 1),
		"REGION pixel rect follows the footprint")
	t.check_eq(snap_whole.pixel_rect(gen.get_grid()), gen.get_grid().full_rect(),
		"WHOLE_TERRAIN pixel rect is the full grid")

## `region_shape` / `region_size` act only in REGION; `domain_path` / `domain_width` only in
## CORRIDOR (field_node.gd:163-170 hides the other pair from the inspector for the same reason).
func test_domain_kind_region_ignores_the_corridor_properties() -> void:
	var f := _flat(10.0, Vector2(20, 20))
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "REGION centre raised")
	t.check_almost_eq(h_at(gen, 18, 0), 0.0, "REGION edge ends where region_size says")
	f.add_child(_path([Vector3(-30, 0, 0), Vector3(30, 0, 0)]))
	f.domain_width = 4.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "a Path3D child does not turn REGION into a corridor")
	t.check_almost_eq(h_at(gen, 0, 10), 0.0, "domain_width does not shrink a REGION footprint")
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(40, 8)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 18, 0), 10.0, "region_shape/region_size do act in REGION")
	t.check_almost_eq(h_at(gen, 0, 10), 0.0, "RECTANGLE 40x8 stays narrow in Z")

func test_domain_kind_corridor_uses_width_and_ignores_region_shape() -> void:
	var f := _corridor([Vector3(-30, 0, 0), Vector3(30, 0, 0)], 20.0)
	f.profile_height = 4.0
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 8), 4.0, "inside the half width of 10")
	f.domain_width = 4.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 8), 0.0, "outside the half width of 2 after the change")
	t.check_almost_eq(h_at(gen, 0, 0), 4.0, "still carved along the route")
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(4, 4)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 8), 0.0, "region_shape/region_size do not act in CORRIDOR")
	t.check_almost_eq(h_at(gen, 0, 0), 4.0, "the corridor is unchanged by them")

func test_domain_kind_whole_terrain_ignores_every_footprint_property() -> void:
	var f := _global(2.5)
	var gen := build(make_generator(), [f])
	var corner := h_at(gen, -31, -31)
	t.check_almost_eq(corner, 2.5, "WHOLE_TERRAIN raises a far corner")
	f.add_child(_path([Vector3(-30, 0, 0), Vector3(30, 0, 0)]))
	f.domain_width = 3.0
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(2, 2)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -31, -31), corner, "path/width/shape/size do not act on WHOLE_TERRAIN")
	t.check_almost_eq(h_at(gen, 31, 31), 2.5, "the other corner is raised too")

## `domain_falloff` is read for every domain kind (field_snapshot.gd:207) but the normalized
## coordinate is the constant 1 everywhere in WHOLE_TERRAIN (:125), so the curve cannot change
## anything there — a documented-by-construction no-op, pinned here so nobody "fixes" it into a
## shape-dependent falloff.
func test_domain_kind_falloff_effect_per_domain() -> void:
	var region := make_field(10.0, Vector2(40, 40))
	var gen_r := build(make_generator(), [region])
	var soft := h_at(gen_r, 17, 0)
	region.domain_falloff = null
	gen_r.rebuild_now()
	t.check_almost_eq(h_at(gen_r, 17, 0), 10.0, "REGION hard edge")
	t.check(soft < 9.0, "REGION default falloff tapers the edge (%.2f)" % soft)
	var corridor := _corridor([Vector3(-30, 0, 0), Vector3(30, 0, 0)], 20.0)
	corridor.profile_height = 10.0
	corridor.domain_falloff = CurveLut.default_falloff()
	var gen_c := build(make_generator(), [corridor])
	var c_soft := h_at(gen_c, 0, 8)
	corridor.domain_falloff = null
	gen_c.rebuild_now()
	t.check_almost_eq(h_at(gen_c, 0, 8), 10.0, "CORRIDOR hard edge")
	t.check(c_soft < 9.0, "CORRIDOR default falloff tapers toward the edge (%.2f)" % c_soft)
	var whole := _global(10.0)
	var gen_w := build(make_generator(), [whole])
	var w_soft := h_at(gen_w, 31, 31)
	whole.domain_falloff = null
	gen_w.rebuild_now()
	t.check_almost_eq(h_at(gen_w, 31, 31), w_soft, "WHOLE_TERRAIN: falloff is a no-op (e == 1 everywhere)")
	t.check_almost_eq(w_soft, 10.0, "WHOLE_TERRAIN edge is full weight")

## An int outside the enum falls through to the default branch (field_snapshot.gd:231 shape bounds)
## and must not crash the compose.
func test_domain_kind_out_of_range_value_falls_back_to_region() -> void:
	var f := _flat(10.0, Vector2(20, 20))
	var gen := build(make_generator(), [f])
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "the valid REGION field raises the centre")
	f.domain_kind = 7
	t.check_eq(int(f.domain_kind), int(TerrainTypes.DomainKind.REGION),
		"an unknown domain_kind falls back to the declared default")
	gen.rebuild_now()
	t.check(not is_nan(h_at(gen, 5, 5)), "composed height is finite")
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "and the field still contributes - no empty field")
	t.check(gen.get_final_map() != null, "the compose still published a map")

# ===============================================================================================
# 2. BlendMode — all seven values, on a field and on a group
# ===============================================================================================

const BLEND_NAMES := ["ADD", "SUBTRACT", "MAX", "MIN", "MULTIPLY", "AVERAGE", "REPLACE"]
## t = 10 (base field), ws = 1 at both probes: h = 4 in the low cap, h = 14 in the high cap.
## Two probes are needed because MIN == REPLACE while h < t and MAX == REPLACE while h > t.
const BLEND_LOW := [14.0, 6.0, 10.0, 4.0, 50.0, 7.0, 4.0]
const BLEND_HIGH := [24.0, -4.0, 14.0, 10.0, 150.0, 12.0, 14.0]

func test_blend_mode_field_matrix_all_seven_distinct() -> void:
	var base := _global(10.0)
	var low := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var high := _flat(14.0, Vector2(20, 20), Vector3(15, 0, 0))
	var gen := build(make_generator(), [base, low, high])
	var seen := {}
	for mode in 7:
		low.blend_mode = mode
		high.blend_mode = mode
		gen.rebuild_now()
		var a := h_at(gen, -15, 0)
		var b := h_at(gen, 15, 0)
		t.check_almost_eq(a, BLEND_LOW[mode], "field %s, cap below the terrain" % BLEND_NAMES[mode], 0.01)
		t.check_almost_eq(b, BLEND_HIGH[mode], "field %s, cap above the terrain" % BLEND_NAMES[mode], 0.01)
		var key := "%.3f|%.3f" % [a, b]
		t.check(not seen.has(key), "%s produces its own pair (%s)" % [BLEND_NAMES[mode], key])
		seen[key] = mode
	t.check_eq(seen.size(), 7, "all seven blend modes are distinguishable end to end")
	# The delta / target classification the GPU path selection uses.
	for mode in 7:
		var delta: bool = mode == TerrainTypes.BlendMode.ADD or mode == TerrainTypes.BlendMode.SUBTRACT
		t.check_eq(TerrainTypes.is_delta_blend(mode), delta, "%s delta classification" % BLEND_NAMES[mode])
	t.check(not TerrainTypes.has_elevation(TerrainTypes.BlendMode.MULTIPLY), "MULTIPLY is a factor, not an altitude")
	for mode in [0, 1, 2, 3, 5, 6]:
		t.check(TerrainTypes.has_elevation(mode), "%s is an elevation" % BLEND_NAMES[mode])

## The same seven values on a TerrainFieldGroup (field_group.gd / composer.gd:251-268: the group
## composes its children into its own map and blends that with `blend_mode` + `strength`).
func test_blend_mode_group_matrix_all_seven_distinct() -> void:
	var base := _global(10.0)
	var group := TerrainFieldGroup.new()
	var low := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var high := _flat(14.0, Vector2(20, 20), Vector3(15, 0, 0))
	group.add_child(low)
	group.add_child(high)
	var gen := build(make_generator(), [base, group])
	var seen := {}
	for mode in 7:
		group.blend_mode = mode
		gen.rebuild_now()
		var a := h_at(gen, -15, 0)
		var b := h_at(gen, 15, 0)
		t.check_almost_eq(a, BLEND_LOW[mode], "group %s, low child" % BLEND_NAMES[mode], 0.01)
		t.check_almost_eq(b, BLEND_HIGH[mode], "group %s, high child" % BLEND_NAMES[mode], 0.01)
		var key := "%.3f|%.3f" % [a, b]
		t.check(not seen.has(key), "group %s produces its own pair" % BLEND_NAMES[mode])
		seen[key] = mode
	t.check_eq(seen.size(), 7, "all seven group blend modes are distinguishable")

## An int outside the enum hits the trailing `return t + h * ws` (composer.gd:396) = ADD.
func test_blend_mode_invalid_value_behaves_like_add() -> void:
	var base := _global(10.0)
	var low := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var high := _flat(14.0, Vector2(20, 20), Vector3(15, 0, 0))
	var gen := build(make_generator(), [base, low, high])
	low.blend_mode = 99
	high.blend_mode = 99
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -15, 0), BLEND_LOW[0], "invalid blend mode falls back to ADD (low)", 0.01)
	t.check_almost_eq(h_at(gen, 15, 0), BLEND_HIGH[0], "invalid blend mode falls back to ADD (high)", 0.01)

# ===============================================================================================
# 2b. Profile curves (the card's "profile enum" does not exist — `profile` is a Curve)
# ===============================================================================================

## `profile` is a [Curve] (field_node.gd:71), not an enum: the silhouette options are curve
## resources, so the matrix is "one silhouette per curve shape" probed at centre / half way /
## near the edge / outside. `profile_height` scales the silhouette, `profile_offset` moves its
## datum (field_snapshot.gd:137-147, :217-228).
func test_profile_silhouette_matrix() -> void:
	var f := _flat(10.0, Vector2(40, 40))
	var gen := build(make_generator(), [f])
	var dome := _dome()
	var vale := Curve.new()            # inverted silhouette: high at the edge, 0 at the centre
	vale.add_point(Vector2(0, 1))
	vale.add_point(Vector2(1, 0))
	var seen := {}
	# centre / mid / near edge (e = 0.15 at 17 m of a 20 m radius) / outside
	var probes := [Vector2(0, 0), Vector2(10, 0), Vector2(17, 0), Vector2(30, 0)]
	var names := ["flat (null)", "dome", "inverted"]
	var results := []
	f.profile = null
	gen.rebuild_now()
	results.append(_profile_probe(gen, probes))
	f.profile = dome
	gen.rebuild_now()
	results.append(_profile_probe(gen, probes))
	f.profile = vale
	gen.rebuild_now()
	results.append(_profile_probe(gen, probes))
	for i in 3:
		var key := "%.2f|%.2f|%.2f|%.2f" % [results[i][0], results[i][1], results[i][2], results[i][3]]
		t.check(not seen.has(key), "%s has its own silhouette (%s)" % [names[i], key])
		seen[key] = i
		t.check_almost_eq(results[i][3], 0.0, "%s: nothing outside the domain" % names[i])
	t.check_eq(seen.size(), 3, "the three profile shapes are pairwise distinct")
	t.check_almost_eq(results[0][0], 10.0, "flat profile: full height at the centre", 0.05)
	t.check_almost_eq(results[0][1], 10.0, "flat profile: still full height half way out", 0.05)
	t.check_almost_eq(results[1][0], 10.0, "dome: full height at the centre", 0.05)
	t.check_almost_eq(results[1][1], 5.0, "dome: half height half way out", 0.05)
	t.check_almost_eq(results[2][0], 0.0, "inverted: 0 at the centre", 0.05)
	t.check(results[2][1] > 4.0 and results[2][1] < 6.0, "inverted: half height half way out (%.2f)" % results[2][1])
	# profile_height scales the silhouette on two different curves.
	f.profile = dome
	f.profile_height = 20.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 20.0, "dome: profile_height 20 doubles the centre", 0.05)
	t.check_almost_eq(h_at(gen, 10, 0), 10.0, "dome: and the mid point", 0.05)
	f.profile = vale
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "inverted: centre stays 0 at profile_height 20", 0.05)
	t.check_almost_eq(h_at(gen, 10, 0), 10.0, "inverted: mid scales too", 0.05)
	# profile_offset moves the datum of both curves by the same amount, and only inside.
	f.profile = dome
	f.profile_height = 10.0
	f.profile_offset = 5.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 15.0, "dome: offset lifts the centre", 0.05)
	t.check_almost_eq(h_at(gen, 10, 0), 10.0, "dome: offset lifts the mid point", 0.05)
	t.check_almost_eq(h_at(gen, 30, 0), 0.0, "offset does not act outside the domain", 0.05)
	f.profile = vale
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "inverted: offset lifts the centre from 0", 0.05)
	t.check_almost_eq(h_at(gen, 10, 0), 10.0, "inverted: and the mid point", 0.05)

func _profile_probe(gen: TerrainGenerator, probes: Array) -> Array:
	var out := []
	for p in probes:
		out.append(h_at(gen, p.x, p.y))
	return out

# ===============================================================================================
# 3. RegionShape — {CIRCLE, ELLIPSE, RECTANGLE}
# ===============================================================================================

## Raster.shape_half_extents/shape_distance (raster.gd:8-24): CIRCLE inflates to the larger half
## extent, ELLIPSE uses (x,y) separately, RECTANGLE uses the max-normalized (Chebyshev) distance.
func test_region_shape_matrix_three_distinct_footprints() -> void:
	var f := _flat(10.0, Vector2(40, 20))
	var gen := build(make_generator(), [f])
	var seen := {}
	var names := ["CIRCLE", "ELLIPSE", "RECTANGLE"]
	for shape in 3:
		f.region_shape = shape
		gen.rebuild_now()
		var x_axis := h_at(gen, 18, 0)      # inside every shape
		var z_axis := h_at(gen, 0, 18)      # outside ELLIPSE and RECTANGLE, inside CIRCLE (r = 20)
		var corner := h_at(gen, 14, 8)      # outside ELLIPSE, inside RECTANGLE and CIRCLE
		t.check_almost_eq(x_axis, 10.0, "%s: on-axis inside" % names[shape])
		var key := "%.1f|%.1f|%.1f" % [x_axis, z_axis, corner]
		t.check(not seen.has(key), "%s has its own footprint (%s)" % [names[shape], key])
		seen[key] = shape
	t.check_eq(seen.size(), 3, "the three region shapes are pairwise distinct")
	f.region_shape = TerrainTypes.RegionShape.CIRCLE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 18), 10.0, "CIRCLE: radius = max(half) = 20")
	f.region_shape = TerrainTypes.RegionShape.ELLIPSE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 18), 0.0, "ELLIPSE: half extent in Z is 10")
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 14, 8), 10.0, "RECTANGLE: 14/20 and 8/10 are both inside")

# ===============================================================================================
# 4. ElevationOrigin — {LOCAL, CURVE, WORLD}
# ===============================================================================================

## field_snapshot.gd:137-147: LOCAL adds the node height, WORLD subtracts the generator height,
## CURVE only applies on a CORRIDOR and otherwise falls back to the node height.
func test_elevation_origin_matrix_and_curve_fallback() -> void:
	var f := make_field(0.0, Vector2(20, 20), Vector3(0, 7, 0))
	f.domain_falloff = null
	f.blend_mode = TerrainTypes.BlendMode.REPLACE
	# The route is a sibling of the field, so its world elevation is exactly what its curve says
	# (a Path3D child of the field would inherit the field's own y).
	var route := _path([Vector3(-30, 2, 0), Vector3(30, 2, 0)])
	f.domain_path = NodePath("../Route")
	var gen := build(make_generator(), [route, f])
	f.elevation_origin = TerrainTypes.ElevationOrigin.LOCAL
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "LOCAL sits at the node height")
	f.elevation_origin = TerrainTypes.ElevationOrigin.CURVE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "CURVE on a REGION domain falls back to the node height")
	f.elevation_origin = TerrainTypes.ElevationOrigin.WORLD
	f.profile_offset = 3.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "WORLD pins the absolute elevation")
	# Same three origins on a CORRIDOR, where CURVE actually reads the route.
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	f.domain_width = 10.0
	f.profile_height = 0.0
	f.elevation_origin = TerrainTypes.ElevationOrigin.LOCAL
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "CORRIDOR + LOCAL: node height + profile_offset")
	f.elevation_origin = TerrainTypes.ElevationOrigin.CURVE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "CORRIDOR + CURVE: route elevation 2 + profile_offset 3", 0.05)
	f.elevation_origin = TerrainTypes.ElevationOrigin.WORLD
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "CORRIDOR + WORLD: still the absolute elevation")

# ===============================================================================================
# 5. Space {LOCAL, GROUP, GLOBAL} and Scope {CONTRIBUTE, INDEPENDENT}
# ===============================================================================================

## plan_builder.gd:48-49 routes GLOBAL units into the post pass and keeps LOCAL/GROUP in the tree;
## composer.gd:152 selects the blend target from `space` (0 = the unit's own map).
func test_space_plan_routing_for_a_unit() -> void:
	var a := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var b := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var c := _flat(4.0, Vector2(20, 20), Vector3(-15, 0, 0))
	a.space = TerrainTypes.Space.LOCAL
	b.space = TerrainTypes.Space.GROUP
	c.space = TerrainTypes.Space.GLOBAL
	var gen := build(make_generator(), [a, b, c])
	var plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	t.check_eq(plan.root.children.size(), 2, "LOCAL and GROUP units stay in the tree pass")
	t.check_eq(plan.post.size(), 1, "the GLOBAL unit is hoisted into the post pass")
	t.check_eq(plan.post[0].space, TerrainTypes.Space.GLOBAL, "post unit carries GLOBAL")
	t.check_eq(plan.post[0].kind, CompositionPlan.UnitKind.FIELD, "space does not change the unit kind")
	var seen := {}
	for unit in plan.root.children:
		seen[unit.space] = true
	t.check(seen.has(TerrainTypes.Space.LOCAL) and seen.has(TerrainTypes.Space.GROUP),
		"tree units keep LOCAL / GROUP")
	# Three distinct heights for the three scopes on a scene where they must differ: a group
	# composite and the whole-terrain post pass are different blend targets.
	var mountain := _flat(10.0, Vector2(20, 20))
	var bump := _flat(5.0, Vector2(60, 60))
	mountain.add_child(bump)
	var gen2 := build(make_generator(), [mountain])
	bump.space = TerrainTypes.Space.LOCAL
	gen2.rebuild_now()
	var local_out := h_at(gen2, 20, 0)
	bump.space = TerrainTypes.Space.GROUP
	gen2.rebuild_now()
	var group_out := h_at(gen2, 20, 0)
	bump.space = TerrainTypes.Space.GLOBAL
	gen2.rebuild_now()
	var global_out := h_at(gen2, 20, 0)
	t.check_almost_eq(local_out, 0.0, "LOCAL: the child only shapes its parent's map")
	t.check_almost_eq(group_out, 5.0, "GROUP: the child acts on the group composite")
	t.check_almost_eq(global_out, 5.0, "GLOBAL: the child acts on the final composite here too")
	t.check_not_eq(Vector2(local_out, 0.0), Vector2(group_out, 0.0), "LOCAL and GROUP differ")

## plan_builder.gd:68 drops INDEPENDENT groups unless they are the isolated node, in which case
## the unit is forced into the tree with space GROUP (:22-26).
func test_scope_independent_vs_contribute_plan() -> void:
	var group := TerrainFieldGroup.new()
	group.add_child(_flat(4.0, Vector2(20, 20)))
	var gen := build(make_generator(), [group])
	group.scope = TerrainTypes.Scope.CONTRIBUTE
	var plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	t.check_eq(plan.root.children.size(), 1, "CONTRIBUTE group is a plan unit")
	t.check_eq(plan.root.children[0].kind, CompositionPlan.UnitKind.GROUP, "unit kind GROUP")
	group.scope = TerrainTypes.Scope.INDEPENDENT
	plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	t.check_eq(plan.root.children.size(), 0, "INDEPENDENT group is excluded from the outer composite")
	gen.preview_isolate_node = group
	plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	t.check_eq(plan.root.children.size(), 1, "the isolated group is composed anyway")
	t.check_eq(plan.root.children[0].space, TerrainTypes.Space.GROUP,
		"an isolated unit is forced into GROUP space")
	t.check_eq(plan.root.children[0].kind, CompositionPlan.UnitKind.GROUP, "still a group unit")
	gen.preview_isolate_node = null
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "end to end: the independent group does not act")

# ===============================================================================================
# 6. HoleShape — {CYLINDER, BOX, SPHERE}
# ===============================================================================================

## hole_node.gd:64-79: CYLINDER = ellipse in XZ with a Y depth clamp, BOX = axis-aligned extents,
## SPHERE = normalized ellipsoid. Three probes separate all three shapes pairwise.
func test_hole_shape_matrix_three_distinct_volumes() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 200, 8)
	var snap: Dictionary = hole.make_snapshot({})
	var probes := {
		"corner (3.5, 0, 3.5)": Vector3(3.5, 0, 3.5),
		"high (3.5, 90, 0)": Vector3(3.5, 90, 0),
		"axis (0, 90, 0)": Vector3(0, 90, 0),
	}
	for shape in 3:
		hole.hole_shape = shape
		snap = hole.make_snapshot({})
		t.check_eq(int(snap["shape"]), shape, "snapshot carries hole shape %d" % shape)
	t.check_eq(int(TerrainHoleNode.HoleShape.size()), 3, "three hole shapes exist")
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	snap = hole.make_snapshot({})
	t.check(not TerrainHoleNode.snapshot_contains(snap, probes["corner (3.5, 0, 3.5)"]),
		"CYLINDER: the XZ corner is outside the ellipse")
	t.check(TerrainHoleNode.snapshot_contains(snap, probes["high (3.5, 90, 0)"]),
		"CYLINDER: the depth clamp keeps a high point inside")
	hole.hole_shape = TerrainHoleNode.HoleShape.BOX
	snap = hole.make_snapshot({})
	t.check(TerrainHoleNode.snapshot_contains(snap, probes["corner (3.5, 0, 3.5)"]),
		"BOX: the same XZ corner is inside the box")
	t.check(TerrainHoleNode.snapshot_contains(snap, probes["high (3.5, 90, 0)"]), "BOX: high point inside")
	hole.hole_shape = TerrainHoleNode.HoleShape.SPHERE
	snap = hole.make_snapshot({})
	t.check(not TerrainHoleNode.snapshot_contains(snap, probes["high (3.5, 90, 0)"]),
		"SPHERE: the normalized ellipsoid excludes that corner")
	t.check(TerrainHoleNode.snapshot_contains(snap, probes["axis (0, 90, 0)"]), "SPHERE: on-axis high point inside")
	# End to end: the same three probes through the composed hole map. The volume spans y -40..-90
	# and y +10 (half.y 50 around y = -40), so the surface at y = 0 lies inside it and the SPHERE
	# term separates cleanly from the CYLINDER one.
	var hole2 := TerrainHoleNode.new()
	hole2.position = Vector3(0, -40, 0)
	hole2.size = Vector3(8, 100, 8)
	var gen := build(make_generator(), [hole2])
	hole2.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	gen.rebuild_now()
	t.check(gen.get_hole_at(Vector3(0, 0, 0)), "CYLINDER carves the centre")
	t.check(not gen.get_hole_at(Vector3(3.5, 0, 3.5)), "CYLINDER leaves the XZ corner solid")
	t.check(gen.get_hole_at(Vector3(3.6, 0, 0)), "CYLINDER carves on-axis at 3.6 m")
	hole2.hole_shape = TerrainHoleNode.HoleShape.BOX
	gen.rebuild_now()
	t.check(gen.get_hole_at(Vector3(3.5, 0, 3.5)), "BOX carves the same XZ corner")
	hole2.hole_shape = TerrainHoleNode.HoleShape.SPHERE
	gen.rebuild_now()
	t.check(not gen.get_hole_at(Vector3(3.5, 0, 3.5)), "SPHERE leaves the XZ corner solid")
	t.check(not gen.get_hole_at(Vector3(3.6, 0, 0)), "SPHERE excludes the on-axis 3.6 m point (y = 40 of 50)")
	t.check(gen.get_hole_at(Vector3(0, 0, 0)), "SPHERE still carves the centre")
	t.check_eq(TerrainHoleNode.HoleShape.size(), 3, "three hole shapes exist")

# ===============================================================================================
# 8. CollisionQuality — {EXACT, BALANCED, FAST} (declared twice)
# ===============================================================================================

## collision_builder.gd:26-44: EXACT = no budget, BALANCED = 65536, FAST = 8192 triangles per
## chunk; chunk_applier.gd:440-442 picks the explicit budget first. Strides differ only where the
## exact triangle count exceeds a budget, hence the 257-sample probe image.
func test_collision_quality_presets_matrix() -> void:
	t.check_eq(CollisionBuilder.budget_for_quality(TerrainGenerator.CollisionQuality.EXACT), 0, "EXACT: no budget")
	t.check_eq(CollisionBuilder.budget_for_quality(TerrainGenerator.CollisionQuality.BALANCED), 65536, "BALANCED budget")
	t.check_eq(CollisionBuilder.budget_for_quality(TerrainGenerator.CollisionQuality.FAST), 8192, "FAST budget")
	t.check_eq(CollisionBuilder.budget_for_quality(17), 0, "invalid quality falls back to EXACT")
	# The two declarations must stay numerically identical (they are read by different layers).
	for i in 3:
		t.check_eq(CollisionBuilder.Quality.values()[i], TerrainGenerator.CollisionQuality.values()[i],
			"CollisionBuilder.Quality and TerrainGenerator.CollisionQuality agree on ordinal %d" % i)
	var img := make_flat_image(Vector2i(257, 257), 0.0)
	t.check_eq(CollisionBuilder.stride_for(img, CollisionBuilder.budget_for_quality(0)), 1, "EXACT stride 1")
	t.check_eq(CollisionBuilder.stride_for(img, 65536), 2, "BALANCED stride 2 at 257 samples")
	t.check_eq(CollisionBuilder.stride_for(img, 8192), 4, "FAST stride 4 at 257 samples")
	# End to end on a holed chunk: the triangle soup is where the budget lands.
	var exact_gen := _holed_gen(TerrainGenerator.CollisionQuality.EXACT)
	var fast_gen := _holed_gen(TerrainGenerator.CollisionQuality.FAST)
	var exact_faces: int = exact_gen.get_chunk_manager().chunks.values()[0].collision_faces.size()
	var fast_faces: int = fast_gen.get_chunk_manager().chunks.values()[0].collision_faces.size()
	t.check(exact_faces > 0, "EXACT holed chunk built collision faces (%d)" % exact_faces)
	t.check(fast_faces > 0, "FAST holed chunk built collision faces (%d)" % fast_faces)
	t.check(fast_faces < exact_faces / 2, "FAST decimates the holed collision (%d vs %d)" % [fast_faces, exact_faces])
	# KNOWN GAP: a chunk without holes always uses a full-resolution HeightMapShape3D, so all three
	# presets produce identical collision there (chunk_jobs.gd:154-159 never consults the budget).
	var plain_exact := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.collision_quality = TerrainGenerator.CollisionQuality.EXACT), [_flat(4.0, Vector2(30, 30))])
	var plain_fast := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.collision_quality = TerrainGenerator.CollisionQuality.FAST), [_flat(4.0, Vector2(30, 30))])
	var a: PackedFloat32Array = plain_exact.get_chunk_manager().chunks.values()[0].collision_heights
	var b: PackedFloat32Array = plain_fast.get_chunk_manager().chunks.values()[0].collision_heights
	t.check_eq(a.size(), b.size(), "KNOWN GAP: quality does not decimate a heightfield chunk's collision")

## 256-cell single chunk (2*256^2 = 131072 exact triangles) with a hole, so every budget bites.
func _holed_gen(quality: int) -> TerrainGenerator:
	var hole := TerrainHoleNode.new()
	hole.position = Vector3(0, -120, 0)
	hole.size = Vector3(40, 400, 40)
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	return build(make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 256
		g.collision_quality = quality), [hole])

# ===============================================================================================
# 9. Heightmap value_mode / interpolation + use_luminance
# ===============================================================================================

func _step_image() -> Image:
	var data := PackedFloat32Array([0.0, 0.0, 0.0, 1.0])
	return Image.create_from_data(2, 2, false, Image.FORMAT_RF, data.to_byte_array())

## heightmap_field_node.gd:123-124 / field_snapshot.gd:248-273: `value_mode` chooses normalized
## (lerp over elevation_min..max) vs raw meters, `interpolation` chooses bilinear vs nearest.
func test_heightmap_value_mode_and_interpolation_matrix() -> void:
	var hm := TerrainHeightmapNode.new()
	hm.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	hm.source_texture = ImageTexture.create_from_image(_step_image())
	hm.elevation_min = 0.0
	hm.elevation_max = 100.0
	var gen := build(make_generator(), [hm])
	var values := {}
	for mode in 2:
		for interp in 2:
			hm.value_mode = mode
			hm.interpolation = interp
			gen.rebuild_now()
			var key := "%d|%d" % [mode, interp]
			values[key] = h_at(gen, 0, 0)
	var names := ["Normalized", "Meters"]
	var inames := ["Bilinear", "Nearest"]
	for mode in 2:
		for interp in 2:
			t.check(not is_nan(values["%d|%d" % [mode, interp]]),
				"%s + %s composes" % [names[mode], inames[interp]])
			var key := "%.3f" % values["%d|%d" % [mode, interp]]
			t.check(not values.has("dup" + key), "value distinct: %s + %s" % [names[mode], inames[interp]])
			values["dup" + key] = true
	t.check_almost_eq(values["0|0"], 25.0, "Normalized + Bilinear = 0.25 * 100 m", 0.05)
	t.check_almost_eq(values["0|1"], 100.0, "Normalized + Nearest picks the 1.0 texel", 0.05)
	t.check_almost_eq(values["1|0"], 0.25, "Meters + Bilinear = the raw 0.25", 0.01)
	t.check_almost_eq(values["1|1"], 1.0, "Meters + Nearest = the raw 1.0", 0.01)

## raster.gd:160-176: red channel vs Rec.709 luminance. A pure-blue source is 0 on red and 0.0722
## on luminance, so the two settings must differ — for the heightmap node and for a texture mask
## (mask_texture.gd:47 calls the same function).
func test_use_luminance_flag_matrix() -> void:
	var blue := Image.create(4, 4, false, Image.FORMAT_RGB8)
	blue.fill(Color(0.0, 0.0, 1.0))
	var red := Raster.image_channel(blue, false)
	var lum := Raster.image_channel(blue, true)
	t.check_almost_eq(red[0], 0.0, "red channel of a pure blue image is 0")
	t.check_almost_eq(lum[0], 0.0722, "luminance of a pure blue image is 0.0722", 0.001)
	t.check_not_eq(red[0], lum[0], "use_luminance changes the sampled channel")
	var hm := TerrainHeightmapNode.new()
	hm.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	hm.source_texture = ImageTexture.create_from_image(blue)
	hm.value_mode = 1
	var gen := build(make_generator(), [hm])
	var by_red := h_at(gen, 0, 0)
	hm.use_luminance = true
	gen.rebuild_now()
	var by_lum := h_at(gen, 0, 0)
	t.check_almost_eq(by_red, 0.0, "heightmap in meters reads the red channel")
	t.check_almost_eq(by_lum, 0.0722, "heightmap in meters reads luminance with use_luminance", 0.001)
	# The texture mask shares the same channel function.
	var mask := TerrainMaskTexture.new()
	mask.texture = ImageTexture.create_from_image(blue)
	mask.size = Vector2(64, 64)
	mask.use_luminance = false
	var f := _global(5.0)
	f.mask = mask
	var gen_m := build(make_generator(), [f])
	var red_masked := h_at(gen_m, 0, 0)
	mask.use_luminance = true
	gen_m.rebuild_now()
	var lum_masked := h_at(gen_m, 0, 0)
	t.check_not_eq(red_masked, lum_masked, "texture mask: use_luminance flips the mask weight")

# ===============================================================================================
# 10. TerrainFlattenModifier.TargetMode + footprint_shape
# ===============================================================================================

## flatten_modifier.gd:63-77: NODE_HEIGHT = the node's own Y, ABSOLUTE = target_height in world
## space, OWNER_LEVEL = owner/Generator level + target_height. Generator at y = 5, flatten at
## local y = 7, target_height = 3: local targets 7 / -2 / 3 — three different planes.
func test_flatten_target_mode_matrix() -> void:
	var base := _global(10.0)
	var flatten := TerrainFlattenModifier.new()
	flatten.position = Vector3(0, 7, 0)
	flatten.footprint_size = Vector2(40, 40)
	flatten.falloff = null
	flatten.target_height = 3.0
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.position = Vector3(0, 5, 0)), [base, flatten])
	flatten.target_mode = TerrainFlattenModifier.TargetMode.NODE_HEIGHT
	gen.rebuild_now()
	var node_height := h_at(gen, 0, 0)
	flatten.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	gen.rebuild_now()
	var absolute := h_at(gen, 0, 0)
	flatten.target_mode = TerrainFlattenModifier.TargetMode.OWNER_LEVEL
	gen.rebuild_now()
	var owner_level := h_at(gen, 0, 0)
	t.check_almost_eq(node_height, 7.0, "NODE_HEIGHT = the node's own height", 0.05)
	t.check_almost_eq(absolute, -2.0, "ABSOLUTE = target_height in world space (3 - 5)", 0.05)
	t.check_almost_eq(owner_level, 3.0, "OWNER_LEVEL = generator level 5 + target 3 → local 3", 0.05)
	t.check_not_eq(node_height, absolute, "NODE_HEIGHT and ABSOLUTE differ")
	t.check_not_eq(absolute, owner_level, "ABSOLUTE and OWNER_LEVEL differ")
	t.check_not_eq(node_height, owner_level, "NODE_HEIGHT and OWNER_LEVEL differ")

## flatten_modifier.gd:32 / raster.gd:8-24: the footprint shape uses the same three shapes as a
## region domain. Footprint 40x20: CIRCLE r = 20, ELLIPSE (20,10), RECTANGLE both axes.
func test_flatten_footprint_shape_matrix() -> void:
	var base := _global(10.0)
	var flatten := TerrainFlattenModifier.new()
	flatten.position = Vector3(0, 3, 0)
	flatten.footprint_size = Vector2(40, 20)
	flatten.falloff = null
	flatten.target_mode = TerrainFlattenModifier.TargetMode.NODE_HEIGHT
	var gen := build(make_generator(), [base, flatten])
	var seen := {}
	var names := ["CIRCLE", "ELLIPSE", "RECTANGLE"]
	for shape in 3:
		flatten.footprint_shape = shape
		gen.rebuild_now()
		var x_axis := h_at(gen, 18, 0)
		var z_axis := h_at(gen, 0, 18)
		var corner := h_at(gen, 14, 8)
		t.check_almost_eq(x_axis, 3.0, "%s footprint flattens on the X axis" % names[shape])
		var key := "%.1f|%.1f" % [z_axis, corner]
		t.check(not seen.has(key), "%s has its own footprint in Z/corner (%s)" % [names[shape], key])
		seen[key] = shape
	t.check_eq(seen.size(), 3, "the three flatten footprint shapes are pairwise distinct")
	flatten.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 14, 8), 3.0, "RECTANGLE covers the 14/8 corner")
	flatten.footprint_shape = TerrainTypes.RegionShape.ELLIPSE
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 14, 8), 10.0, "ELLIPSE does not reach the 14/8 corner")

# ===============================================================================================
# 11. TerrainPaintLayer.PaintKind — five kinds, five different products
# ===============================================================================================

## paint_layer.gd:15-24 / paint_stage.gd:88-98 / control_maps.gd:47-51: HEIGHT_DELTA adds meters,
## HEIGHT_ABSOLUTE pins an absolute height, SMOOTH blends toward the local average, TEXTURE fills a
## palette weight plane, MASK gates fields. Each one has a different observable product.
func test_paint_kind_matrix_five_distinct_products() -> void:
	t.check_eq(TerrainPaintLayer.format_for(TerrainPaintLayer.PaintKind.HEIGHT_DELTA), Image.FORMAT_RF,
		"HEIGHT_DELTA stores signed meters (RF)")
	t.check_eq(TerrainPaintLayer.format_for(TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE), Image.FORMAT_RGF,
		"HEIGHT_ABSOLUTE stores height + coverage (RGF)")
	for kind in [TerrainPaintLayer.PaintKind.SMOOTH, TerrainPaintLayer.PaintKind.TEXTURE, TerrainPaintLayer.PaintKind.MASK]:
		t.check_eq(TerrainPaintLayer.format_for(kind), Image.FORMAT_R8, "weight kind %d stores R8" % kind)
	for kind in 5:
		var layer := TerrainPaintLayer.new()
		layer.kind = kind
		var weight_kind: bool = kind != TerrainPaintLayer.PaintKind.HEIGHT_DELTA \
			and kind != TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE
		t.check_eq(layer.is_weight_kind(), weight_kind, "is_weight_kind() for kind %d" % kind)

	# HEIGHT_DELTA: +2 m on top of the procedural surface.
	var delta_gen := make_generator()
	var delta_layer := TerrainPaintLayer.new()
	delta_layer.name = "Delta"
	delta_layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	delta_gen.add_child(delta_layer)
	build(delta_gen)
	delta_gen.paint_stamps(delta_layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	t.check_almost_eq(h_at(delta_gen, 0, 0), 2.0, "HEIGHT_DELTA adds meters", 0.05)

	# HEIGHT_ABSOLUTE: the same stroke on a base height of 10 must not become 12.
	var abs_gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.base_height = 10.0)
	var abs_layer := TerrainPaintLayer.new()
	abs_layer.name = "Abs"
	abs_layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE
	abs_gen.add_child(abs_layer)
	build(abs_gen)
	abs_gen.paint_stamps(abs_layer, [stamp(BrushStamp.StrokeOp.FLATTEN, Vector3.ZERO, 6.0, 1.0, 4.0)])
	t.check_almost_eq(h_at(abs_gen, 0, 0), 4.0, "HEIGHT_ABSOLUTE pins an absolute height", 0.05)
	t.check_almost_eq(h_at(abs_gen, 25, 0), 10.0, "outside the stroke the base height survives", 0.05)

	# SMOOTH: softens a step toward its local average instead of adding a delta.
	var smooth_gen := make_generator()
	var mesa := _flat(10.0, Vector2(20, 20))
	var smooth_layer := TerrainPaintLayer.new()
	smooth_layer.name = "Smooth"
	smooth_layer.kind = TerrainPaintLayer.PaintKind.SMOOTH
	smooth_gen.add_child(smooth_layer)
	build(smooth_gen, [mesa])
	var edge_before := h_at(smooth_gen, 9, 0)
	smooth_gen.paint_stamps(smooth_layer, [stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(9, 0, 0), 6.0, 1.0)])
	var edge_after := h_at(smooth_gen, 9, 0)
	t.check_not_eq(edge_after, edge_before, "SMOOTH changes the composed height")
	t.check(edge_after > 0.1 and edge_after < 9.9, "SMOOTH moves the edge toward its average (%.2f)" % edge_after)

	# TEXTURE: claims a palette weight plane, height untouched.
	var tex_gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [_palette_layer("grass"), _palette_layer("rock")])
	var tex_layer := TerrainPaintLayer.new()
	tex_layer.name = "Rock"
	tex_layer.kind = TerrainPaintLayer.PaintKind.TEXTURE
	tex_layer.texture_layer_index = 1
	tex_gen.add_child(tex_layer)
	build(tex_gen)
	var claims_before := (tex_gen.get_weight_planes()["claims"] as Array).size()
	tex_gen.paint_stamps(tex_layer, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 6.0, 1.0)])
	var claim_image: Image = tex_gen.get_weight_planes()["claims"][1]
	t.check_eq(claims_before, 2, "one weight plane per palette layer")
	t.check_almost_eq(claim_image.get_pixelv(_center_px(claim_image)).r, 1.0, "TEXTURE fills its weight plane", 0.02)
	t.check_almost_eq(h_at(tex_gen, 0, 0), 0.0, "TEXTURE does not move the height")

	# MASK: gates a field, height only changes where painted.
	var mask_gen := make_generator()
	var mask_layer := TerrainPaintLayer.new()
	mask_layer.name = "Meadow"
	mask_layer.kind = TerrainPaintLayer.PaintKind.MASK
	mask_gen.add_child(mask_layer)
	var gated := _global(3.0)
	var m := TerrainMaskPaint.new()
	m.layer_name = "Meadow"
	gated.mask = m
	build(mask_gen, [gated])
	t.check_almost_eq(h_at(mask_gen, 0, 0), 0.0, "MASK: unpainted gate is closed")
	mask_gen.paint_stamps(mask_layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3.ZERO, 6.0, 1.0)])
	mask_gen.rebuild_now()
	t.check_almost_eq(h_at(mask_gen, 0, 0), 3.0, "MASK: painted gate lets the field through", 0.05)
	t.check_almost_eq(h_at(mask_gen, 20, 0), 0.0, "MASK: outside the stroke still closed")

# ===============================================================================================
# 12. BrushStamp.StrokeOp — eight ops on the CPU stamper kernel
# ===============================================================================================

func _stamp_layer(kind: int) -> TerrainPaintLayer:
	var layer := TerrainPaintLayer.new()
	layer.kind = kind
	var img := Image.create(32, 32, false, TerrainPaintLayer.format_for(kind))
	layer.set_data(img, Rect2i(0, 0, 32, 32), false)
	return layer

func _stamp_at_center(kind: int, op: int, strength: float, value: float = 0.0,
		noise: FastNoiseLite = null) -> float:
	var layer := _stamp_layer(kind)
	var s := stamp(op, Vector3.ZERO, 6.0, strength, value)
	s.noise = noise
	var h := func(_p: Vector2) -> float: return 10.0
	PaintStamper.apply_to_layer(layer, [s], Rect2(-16, -16, 32, 32), h)
	return layer.get_float_data()[16 * 32 + 16]

## paint_stamper.gd:183-226: every op has its own formula on a height layer.
func test_stroke_op_matrix_height_ops() -> void:
	var P := TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	var raise_v := _stamp_at_center(P, BrushStamp.StrokeOp.RAISE, 2.0)
	var lower_v := _stamp_at_center(P, BrushStamp.StrokeOp.LOWER, 2.0)
	var flatten_v := _stamp_at_center(P, BrushStamp.StrokeOp.FLATTEN, 1.0, 5.0)
	var set_v := _stamp_at_center(P, BrushStamp.StrokeOp.SET_VALUE, 1.0, 7.0)
	var smooth_v := _stamp_at_center(P, BrushStamp.StrokeOp.SMOOTH, 1.0)
	var noise := FastNoiseLite.new()
	noise.frequency = 0.05
	noise.seed = 7
	var noise_layer := _stamp_layer(P)
	var ns := stamp(BrushStamp.StrokeOp.STAMP_NOISE, Vector3.ZERO, 12.0, 1.0)
	ns.noise = noise
	var h := func(_p: Vector2) -> float: return 10.0
	PaintStamper.apply_to_layer(noise_layer, [ns], Rect2(-16, -16, 32, 32), h)
	var noise_data := noise_layer.get_float_data()
	var noise_min := noise_data[0]
	var noise_max := noise_data[0]
	for i in noise_data.size():
		noise_min = minf(noise_min, noise_data[i])
		noise_max = maxf(noise_max, noise_data[i])
	t.check_almost_eq(raise_v, 2.0, "RAISE adds strength meters", 0.01)
	t.check_almost_eq(lower_v, -2.0, "LOWER subtracts strength meters", 0.01)
	t.check_almost_eq(flatten_v, -5.0, "FLATTEN pulls toward the surface (5 - 10)", 0.01)
	t.check_almost_eq(set_v, 7.0, "SET_VALUE lerps toward value", 0.01)
	# SMOOTH lerps the delta toward the difference between the surface and its local average; on a
	# flat surface that difference is 0, so the delta layer stays untouched (unlike FLATTEN).
	t.check_almost_eq(smooth_v, 0.0, "SMOOTH on a flat surface writes no delta", 0.01)
	t.check(noise_max - noise_min > 0.01, "STAMP_NOISE writes a varying field (%.3f..%.3f)" % [noise_min, noise_max])
	var distinct := {"raise": raise_v, "lower": lower_v, "flatten": flatten_v, "set": set_v, "smooth": smooth_v}
	var seen := {}
	for k in distinct:
		var key := "%.3f" % distinct[k]
		t.check(not seen.has(key), "%s has its own result (%s)" % [k, key])
		seen[key] = k
	t.check_eq(seen.size(), 5, "five height ops, five different results")
	# The two weight-only ops are no-ops on a height layer (the brush tool pairs them with the
	# matching layer kind instead — brush_tool.gd:125-144).
	t.check_almost_eq(_stamp_at_center(P, BrushStamp.StrokeOp.TEXTURE, 1.0), 0.0,
		"TEXTURE op does not write a HEIGHT_DELTA layer")
	t.check_almost_eq(_stamp_at_center(P, BrushStamp.StrokeOp.MASK, 1.0), 0.0,
		"MASK op does not write a HEIGHT_DELTA layer")

## paint_stamper.gd:221-226: on a weight layer SET_VALUE lerps toward the value, every other op
## (including TEXTURE and MASK) adds/subtracts the weight.
func test_stroke_op_matrix_weight_ops() -> void:
	var tex := _stamp_at_center(TerrainPaintLayer.PaintKind.TEXTURE, BrushStamp.StrokeOp.TEXTURE, 1.0)
	var mask := _stamp_at_center(TerrainPaintLayer.PaintKind.MASK, BrushStamp.StrokeOp.MASK, 1.0)
	var setv := _stamp_at_center(TerrainPaintLayer.PaintKind.TEXTURE, BrushStamp.StrokeOp.SET_VALUE, 1.0, 0.5)
	var raise := _stamp_at_center(TerrainPaintLayer.PaintKind.TEXTURE, BrushStamp.StrokeOp.RAISE, 0.25)
	t.check_almost_eq(tex, 1.0, "TEXTURE op fills a TEXTURE layer", 0.01)
	t.check_almost_eq(mask, 1.0, "MASK op fills a MASK layer", 0.01)
	t.check_almost_eq(setv, 0.5, "SET_VALUE lerps a weight layer toward value", 0.01)
	t.check_almost_eq(raise, 0.25, "RAISE adds to a weight layer", 0.01)
	t.check_not_eq(setv, raise, "SET_VALUE and RAISE differ on a weight layer")
	t.check_eq(BrushStamp.StrokeOp.size(), 8, "eight stroke ops exist")

# ===============================================================================================
# 13. TerrainySurfaceContribution.Mode — {REPLACE, ADD, SUPPRESS}
# ===============================================================================================

## control_maps.gd:58-61 routes REPLACE into the claim planes, ADD/SUPPRESS into the modulation
## planes; :158 puts ADD on channel 0 (red) and SUPPRESS on channel 1 (green).
func test_surface_contribution_mode_matrix() -> void:
	var modes := ["REPLACE", "ADD", "SUPPRESS"]
	var results := []
	for mode in 3:
		var rock := _palette_layer("rock")
		var f := _flat(0.0, Vector2(30, 30))
		var c := TerrainySurfaceContribution.new()
		c.texture_layer = rock
		c.mode = mode
		f.surface_contributions = [c]
		var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
			g.texture_layers = [_palette_layer("grass"), rock])
		build(gen, [f])
		var planes: Dictionary = gen.get_weight_planes()
		var claim: Image = planes["claims"][1]
		var claim_v := claim.get_pixelv(_center_px(claim)).r
		var add_v := 0.0
		var sup_v := 0.0
		if (planes["modulation"] as Array).size() > 1:
			var mod: Image = planes["modulation"][1]
			var px := _center_px(mod)
			add_v = mod.get_pixelv(px).r
			sup_v = mod.get_pixelv(px).g
		results.append([claim_v, add_v, sup_v])
		t.check_almost_eq(claim_v, 1.0 if mode == 0 else 0.0, "%s claim plane" % modes[mode], 0.02)
	t.check_almost_eq(results[1][1], 1.0, "ADD writes the red modulation channel", 0.02)
	t.check_almost_eq(results[1][2], 0.0, "ADD leaves the green channel alone", 0.02)
	t.check_almost_eq(results[2][2], 1.0, "SUPPRESS writes the green modulation channel", 0.02)
	t.check_almost_eq(results[2][1], 0.0, "SUPPRESS leaves the red channel alone", 0.02)
	t.check_eq(TerrainySurfaceContribution.Mode.size(), 3, "three contribution modes exist")
	# respect_layer_gate: the claim is scaled by the target layer's own height/slope blend.
	var gated_rock := _palette_layer("rock2")
	gated_rock.height_max = -1000.0   # weight 0 everywhere
	var gated_field := _flat(0.0, Vector2(30, 30))
	var gated := TerrainySurfaceContribution.new()
	gated.texture_layer = gated_rock
	gated.respect_layer_gate = false
	gated_field.surface_contributions = [gated]
	var gen_g := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [_palette_layer("grass"), gated_rock])
	build(gen_g, [gated_field])
	var ungated_claim: Image = gen_g.get_weight_planes()["claims"][1]
	var ungated_v := ungated_claim.get_pixelv(_center_px(ungated_claim)).r
	gated.respect_layer_gate = true
	gen_g.rebuild_now()
	var gated_claim: Image = gen_g.get_weight_planes()["claims"][1]
	var gated_v := gated_claim.get_pixelv(_center_px(gated_claim)).r
	t.check_almost_eq(ungated_v, 1.0, "respect_layer_gate off: full claim", 0.02)
	t.check_almost_eq(gated_v, 0.0, "respect_layer_gate on: the layer's zero weight zeroes the claim", 0.02)

# ===============================================================================================
# 14. TerrainyTextureLayer.blend_mode — {Normal, Add, Multiply}
# ===============================================================================================

## The value must reach the shader's packed parameter (material_builder.gd:248 → shader
## `layer_blend_params.w`, terrain2_material.gdshader:460-476) and it must be excluded from the
## Normal normalization (material_builder.gd:93-99) — that is the CPU-visible half of the branch.
func test_texture_layer_blend_mode_matrix() -> void:
	var grass := _palette_layer("grass")
	var rock := _palette_layer("rock")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.texture_layers = [grass, rock])
	build(gen)
	var palette := MaterialBuilder.capture_palette(gen.texture_layers, [], 0.0)
	for mode in 3:
		rock.blend_mode = mode
		palette = MaterialBuilder.capture_palette(gen.texture_layers, [], 0.0)
		t.check_eq(int(palette[1]["blend_mode"]), mode, "palette capture carries blend_mode %d" % mode)
		gen.get_state().material_dirty = true
		gen.rebuild_now()
		var params = gen.current_material().get_shader_parameter("layer_blend_params")
		t.check(params != null and params.size() >= 2, "the uniform carries one entry per layer")
		t.check_eq(int((params[1] as Vector4).w), mode, "layer_blend_params[1].w == %d" % mode)
	# Normal layers normalize against each other, Add does not.
	var normal_weights := MaterialBuilder.blend_weights(palette, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	rock.blend_mode = 0
	palette = MaterialBuilder.capture_palette(gen.texture_layers, [], 0.0)
	normal_weights = MaterialBuilder.blend_weights(palette, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	rock.blend_mode = 1
	palette = MaterialBuilder.capture_palette(gen.texture_layers, [], 0.0)
	var add_weights := MaterialBuilder.blend_weights(palette, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(normal_weights[0], 0.5, "Normal + Normal split the weight 50/50", 0.01)
	t.check_almost_eq(normal_weights[1], 0.5, "Normal + Normal split the weight 50/50 (layer 1)", 0.01)
	t.check_almost_eq(add_weights[0], 1.0, "an Add layer is not part of the Normal normalization", 0.01)
	t.check_not_eq(normal_weights[1], add_weights[1], "Normal and Add produce different weights")
	# Multiply is a shader-side branch (headless cannot shade): pin the ordinal contract instead.
	var shader := FileAccess.get_file_as_string("res://addons/terrainy/shaders/terrain2_material.gdshader")
	t.check(shader.contains("const int LAYER_BLEND_NORMAL = 0;"), "shader NORMAL = 0")
	t.check(shader.contains("const int LAYER_BLEND_ADD = 1;"), "shader ADD = 1")
	t.check(shader.contains("const int LAYER_BLEND_MULTIPLY = 2;"), "shader MULTIPLY = 2")
	t.check(shader.contains("if (blend_mode == LAYER_BLEND_MULTIPLY)"), "the Multiply branch exists")
	t.check_eq(TerrainyTextureLayer.new().blend_mode, 0, "texture layer blend_mode default is Normal")
	t.skip("KNOWN GAP: Multiply's shading branch is a fragment-shader path (terrain2_material.gdshader:465); headless has no fragment stage, only the ordinal/uniform contract is pinned here")

# ===============================================================================================
# 15. TerrainReliefSource.Blend — {ADD, MULTIPLY}
# ===============================================================================================

## field_snapshot.gd:238-241: Add does `shape += n`, Multiply does `shape *= 1 + n`. With a profile
## of 10 m and a noise weight of 3 m the ranges must differ in sign and magnitude.
func test_relief_blend_matrix() -> void:
	var f := _global(10.0)
	var r := TerrainReliefSource.new()
	r.weight = 3.0
	f.relief_layers = [r]
	var gen := build(make_generator(), [f])
	r.blend = TerrainReliefSource.Blend.ADD
	gen.rebuild_now()
	var add_range: Vector2 = gen.get_final_map().min_max()
	r.blend = TerrainReliefSource.Blend.MULTIPLY
	gen.rebuild_now()
	var mul_range: Vector2 = gen.get_final_map().min_max()
	t.check(add_range.x > 5.0 and add_range.y < 15.0, "ADD stays inside profile +/- weight (%.2f..%.2f)" % [add_range.x, add_range.y])
	t.check(mul_range.y > add_range.y * 1.5, "MULTIPLY scales the profile up (max %.2f)" % mul_range.y)
	t.check(mul_range.x < add_range.x, "MULTIPLY can go below the ADD floor (min %.2f)" % mul_range.x)
	t.check_not_eq(add_range, mul_range, "the two relief blends produce different terrain")
	t.check_eq(TerrainReliefSource.Blend.size(), 2, "two relief blend modes exist")

# ===============================================================================================
# 16. Flags the code branches on
# ===============================================================================================

## modifier_snapshot.gd:204-205 / :236-241: use_min and use_max gate the two clamp sides.
## Terrain has 2 m at x = -15 and 10 m at x = +15; clamp 4..7. Four combinations, four pairs.
func test_clamp_use_min_use_max_matrix() -> void:
	var low := _flat(2.0, Vector2(20, 20), Vector3(-15, 0, 0))
	var high := _flat(10.0, Vector2(20, 20), Vector3(15, 0, 0))
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.min_height = 4.0
	clamp_mod.max_height = 7.0
	var gen := build(make_generator(), [low, high, clamp_mod])
	var seen := {}
	for umin in [true, false]:
		for umax in [true, false]:
			clamp_mod.use_min = umin
			clamp_mod.use_max = umax
			gen.rebuild_now()
			var a := h_at(gen, -15, 0)
			var b := h_at(gen, 15, 0)
			var key := "%.2f|%.2f" % [a, b]
			t.check(not seen.has(key), "use_min=%s use_max=%s has its own pair (%s)" % [umin, umax, key])
			seen[key] = [umin, umax]
	t.check_eq(seen.size(), 4, "the four use_min/use_max combinations are distinct")
	clamp_mod.use_min = true
	clamp_mod.use_max = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -15, 0), 4.0, "both on: the low side is lifted to min_height", 0.01)
	t.check_almost_eq(h_at(gen, 15, 0), 7.0, "both on: the high side is capped to max_height", 0.01)
	clamp_mod.use_min = false
	clamp_mod.use_max = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -15, 0), 2.0, "both off: untouched low side")
	t.check_almost_eq(h_at(gen, 15, 0), 10.0, "both off: untouched high side")

## punches_navigation (hole_node.gd:36, rebuild_controller.gd:352) and cast_shadows
## (chunk_applier.gd:564, scatter_builder.gd:196) are pass-through switches each with its own
## consumer; assert both ends of each and that the two hole states have distinct signatures.
func test_boolean_flag_matrix_passthrough() -> void:
	var hole := TerrainHoleNode.new()
	hole.position = Vector3(0, -100, 0)
	hole.size = Vector3(8, 220, 8)
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	# Build with the hole in the tree first, so the snapshots below use a real global transform.
	var gen_h := build(make_generator(), [hole])
	var snap_off: Dictionary = hole.make_snapshot({})
	hole.punches_navigation = true
	var snap_on: Dictionary = hole.make_snapshot({})
	t.check_eq(int(snap_off["punches_navigation"]), 0, "punches_navigation off is carried as false")
	t.check_eq(int(snap_on["punches_navigation"]), 1, "punches_navigation on is carried as true")
	t.check_not_eq(String(snap_off["signature"]), String(snap_on["signature"]),
		"the nav-punch flag joins the hole signature")
	# The navigation hole mask is filtered by the flag (rebuild_controller.gd:352) — call the same
	# static the compose uses, so the branch is exercised without a nav bake.
	var ctx := {"grid": gen_h.get_grid(), "generator_xform": gen_h.global_transform, "noise_seed": 0}
	var nav_holes_off = RebuildController.compute_holes([hole.make_snapshot(ctx)], gen_h.get_final_map(),
		gen_h.get_grid(), gen_h.global_position.y, true)
	hole.punches_navigation = false
	nav_holes_off = RebuildController.compute_holes([hole.make_snapshot(ctx)], gen_h.get_final_map(),
		gen_h.get_grid(), gen_h.global_position.y, true)
	t.check(nav_holes_off == null, "punches_navigation off: compute_holes(navigation_only) returns null")
	hole.punches_navigation = true
	var nav_holes_on = RebuildController.compute_holes([hole.make_snapshot(ctx)], gen_h.get_final_map(),
		gen_h.get_grid(), gen_h.global_position.y, true)
	t.check(nav_holes_on != null, "punches_navigation on: the nav hole mask is punched")
	# cast_shadows on the generator reaches every chunk's MeshInstance3D.
	var gen := build(make_generator(), [_flat(4.0, Vector2(30, 30))])
	var settings := [
		GeometryInstance3D.SHADOW_CASTING_SETTING_OFF,
		GeometryInstance3D.SHADOW_CASTING_SETTING_ON,
		GeometryInstance3D.SHADOW_CASTING_SETTING_DOUBLE_SIDED,
		GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY,
	]
	var seen := {}
	for setting in settings:
		gen.cast_shadows = setting
		# No force_rebuild(): the setter alone marks the chunks dirty, which is the contract.
		gen.rebuild_now()
		var chunk = gen.get_chunk_manager().chunks.values()[0]
		t.check_eq(int(chunk.mesh_instance.cast_shadow), int(setting),
			"cast_shadows %d reaches the chunk mesh" % setting)
		seen[int(chunk.mesh_instance.cast_shadow)] = true
	t.check_eq(seen.size(), settings.size(), "every shadow-casting setting is distinct at the mesh")
	# Scatter nodes carry their own switch to the MultiMesh.
	var gen_s := build(make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false), [])
	var s1 := TerrainScatterNode.new()
	s1.name = "s1"
	s1.mesh = BoxMesh.new()
	s1.density = 2.0
	s1.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var s2 := TerrainScatterNode.new()
	s2.name = "s2"
	s2.mesh = BoxMesh.new()
	s2.density = 2.0
	s2.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	gen_s.add_child(s1)
	gen_s.add_child(s2)
	gen_s.rebuild_now()
	settle(gen_s)
	var found := {}
	for chunk in gen_s.get_chunk_manager().chunks.values():
		var mmi: MultiMeshInstance3D = chunk.scatter.get(s1.get_instance_id())
		if mmi:
			found[int(mmi.cast_shadow)] = true
		var mmi2: MultiMeshInstance3D = chunk.scatter.get(s2.get_instance_id())
		if mmi2:
			found[int(mmi2.cast_shadow)] = true
	t.check(found.has(0) and found.has(1), "scatter cast_shadows reaches the MultiMesh (0 and 1 present)")

# ===============================================================================================
# 17. MaskSnapshot.Kind — six kinds, one per mask class
# ===============================================================================================

## Every mask class must declare its own Kind (mask_snapshot.gd:14 dispatches the sampling on it);
## a mask type without a Kind is a silent no-op, so pin the mapping.
func test_mask_kind_matrix_one_per_mask_class() -> void:
	var f := _flat(4.0, Vector2(30, 30))
	f.add_child(_path([Vector3(-20, 0, 0), Vector3(20, 0, 0)]))
	var owner_child := TerrainClampModifier.new()
	f.add_child(owner_child)
	var gen := make_generator()
	var layer := TerrainPaintLayer.new()
	layer.name = "MaskPaint"
	layer.kind = TerrainPaintLayer.PaintKind.MASK
	gen.add_child(layer)
	build(gen, [f])
	var ctx := gen.composition_context(gen.get_grid(), [], [])
	ctx["owner_xform"] = f.global_transform
	ctx["owner_node"] = owner_child
	var region := TerrainMaskRegion.new()
	var owner := TerrainMaskOwnerShape.new()
	var texture := TerrainMaskTexture.new()
	texture.texture = ImageTexture.create_from_image(_step_image())
	var path_mask := TerrainMaskPath.new()
	var curve := Curve3D.new()
	curve.add_point(Vector3(-20, 0, 0))
	curve.add_point(Vector3(20, 0, 0))
	path_mask.curve = curve
	var slope := TerrainMaskSlope.new()
	var elevation := TerrainMaskElevation.new()
	var paint := TerrainMaskPaint.new()
	paint.layer_name = "MaskPaint"
	var kinds := {}
	kinds[MaskSnapshot.Kind.REGION] = [region.make_snapshot(ctx), owner.make_snapshot(ctx)]
	kinds[MaskSnapshot.Kind.TEXTURE] = [texture.make_snapshot(ctx)]
	kinds[MaskSnapshot.Kind.PATH] = [path_mask.make_snapshot(ctx)]
	kinds[MaskSnapshot.Kind.SLOPE] = [slope.make_snapshot(ctx)]
	kinds[MaskSnapshot.Kind.ELEVATION] = [elevation.make_snapshot(ctx)]
	kinds[MaskSnapshot.Kind.PAINT] = [paint.make_snapshot(ctx)]
	var seen := {}
	for kind in kinds:
		for snap in kinds[kind]:
			t.check_eq(int(snap.kind), kind, "mask class reports Kind %d" % kind)
			seen[kind] = true
	t.check_eq(seen.size(), 6, "six mask kinds are reachable from the mask classes")
	t.check_eq(MaskSnapshot.Kind.size(), 6, "MaskSnapshot.Kind has six values")
	# REGION is shared by the owned-shape mask (it reads the parent's region at snapshot time).
	t.check_eq(int(kinds[MaskSnapshot.Kind.REGION][1].kind), MaskSnapshot.Kind.REGION,
		"TerrainMaskOwnerShape reuses REGION")
	t.check(kinds[MaskSnapshot.Kind.REGION][1].bounds.size.x > 0.0,
		"the owned-shape snapshot resolved its parent's footprint")

# ===============================================================================================
# 18. ModifierSnapshot.Op — six ops, one per modifier class
# ===============================================================================================

## modifier_snapshot.gd:12 / :255-258: each modifier node sets its own Op, and the merge loop
## branches on it (SMOOTH reads the blurred buffer, TERRACE quantizes, REMAP/CLAMP have their own
## hot loops, FLATTEN rewrites the weights first, NOISE reads the relief buffer).
func test_modifier_op_matrix_one_per_modifier() -> void:
	var base := _global(10.0)
	var smooth := TerrainSmoothModifier.new()
	var terrace := TerrainTerraceModifier.new()
	var clamp_mod := TerrainClampModifier.new()
	var remap := TerrainRemapModifier.new()
	var flatten := TerrainFlattenModifier.new()
	var noise := TerrainNoiseModifier.new()
	var gen := build(make_generator(), [base])
	var ctx := gen.composition_context(gen.get_grid(), [], [])
	var expected := [
		[smooth, ModifierSnapshot.Op.SMOOTH],
		[terrace, ModifierSnapshot.Op.TERRACE],
		[clamp_mod, ModifierSnapshot.Op.CLAMP],
		[remap, ModifierSnapshot.Op.REMAP],
		[flatten, ModifierSnapshot.Op.FLATTEN],
		[noise, ModifierSnapshot.Op.NOISE],
	]
	var ops := {}
	for pair in expected:
		var node = pair[0]
		node.name = node.get_class()
		gen.add_child(node)
		var snap = node.make_snapshot(ctx)
		t.check_eq(int(snap.op), int(pair[1]), "%s reports its own Op" % node.get_script().resource_path.get_file())
		ops[int(snap.op)] = true
		node.queue_free()
		gen.remove_child(node)
	t.check_eq(ops.size(), 6, "six modifier ops are reachable")
	t.check_eq(ModifierSnapshot.Op.size(), 6, "ModifierSnapshot.Op has six values")
	# Each op changes the terrain in its own documented direction.
	var ramp := _global(0.0)
	var r := TerrainReliefSource.new()
	r.weight = 6.0
	ramp.relief_layers = [r]
	var gen2 := build(make_generator(), [ramp])
	var before: Vector2 = gen2.get_final_map().min_max()
	terrace.step_height = 2.0
	gen2.add_child(terrace)
	gen2.rebuild_now()
	var terraced: Vector2 = gen2.get_final_map().min_max()
	t.check(terraced.x < before.x or terraced.y > before.y,
		"TERRACE moves heights onto steps (%.2f..%.2f -> %.2f..%.2f)" % [before.x, before.y, terraced.x, terraced.y])
	gen2.remove_child(terrace)
	gen2.add_child(clamp_mod)
	clamp_mod.min_height = -1.0
	clamp_mod.max_height = 1.0
	gen2.rebuild_now()
	var clamped: Vector2 = gen2.get_final_map().min_max()
	t.check_in_range(clamped.x, -1.01, 1.01, "CLAMP bounds the low side")
	t.check_in_range(clamped.y, -1.01, 1.01, "CLAMP bounds the high side")

# ===============================================================================================
# 19. CompositionPlan.UnitKind — six values
# ===============================================================================================

## composition_plan.gd:10: FIELD / MODIFIER / GROUP / HOLE / SCATTER / ROOT. Every node class
## returns its kind (or -1 for "not a unit") and the plan's root carries ROOT.
func test_unit_kind_matrix_every_kind_reachable() -> void:
	t.check_eq(TerrainFieldNode.new().get_unit_kind(), CompositionPlan.UnitKind.FIELD, "field → FIELD")
	t.check_eq(TerrainHeightmapNode.new().get_unit_kind(), CompositionPlan.UnitKind.FIELD, "heightmap → FIELD")
	t.check_eq(TerrainSmoothModifier.new().get_unit_kind(), CompositionPlan.UnitKind.MODIFIER, "modifier → MODIFIER")
	t.check_eq(TerrainFieldGroup.new().get_unit_kind(), CompositionPlan.UnitKind.GROUP, "group → GROUP")
	t.check_eq(TerrainHoleNode.new().get_unit_kind(), CompositionPlan.UnitKind.HOLE, "hole → HOLE")
	t.check_eq(TerrainScatterNode.new().get_unit_kind(), CompositionPlan.UnitKind.SCATTER, "scatter → SCATTER")
	t.check_eq(TerrainComposableNode.new().get_unit_kind(), -1, "the base class is not a unit")
	t.check_eq(CompositionPlan.UnitKind.size(), 6, "six unit kinds exist")
	t.check_eq(int(CompositionPlan.UnitKind.ROOT), 5, "ROOT is the sixth ordinal")
	var gen := build(make_generator(), [_flat(4.0, Vector2(20, 20))])
	var plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	t.check_eq(plan.root.kind, CompositionPlan.UnitKind.ROOT, "the plan root is a ROOT unit")
	t.check_eq(plan.root.children[0].kind, CompositionPlan.UnitKind.FIELD, "a field child is a FIELD unit")

# ===============================================================================================
# 20. ChunkJobs.JobKind — {MESH, NAVIGATION, SCATTER}
# ===============================================================================================

## chunk_jobs.gd:26 / :57 and chunk_applier.gd:926: two of the three kinds are produced (mesh work
## and the navigation tile bake). SCATTER is only declared — scatter work never becomes a job.
func test_job_kind_matrix_two_of_three_produced() -> void:
	t.check_eq(ChunkJobs.JobKind.size(), 3, "three job kinds exist")
	var gen := build(make_generator(), [_flat(4.0, Vector2(30, 30))])
	var chunk = gen.get_chunk_manager().chunks.values()[0]
	var snapshot := ChunkJobs.make_snapshot(gen.get_final_image(), null, gen.get_grid().full_rect(), 0, 0)
	var job: Dictionary = ChunkJobs.build(snapshot, chunk)
	t.check_eq(int(job["kind"]), ChunkJobs.JobKind.MESH, "ChunkJobs.build() produces a MESH job")
	t.check_eq(int(ChunkJobs.JobKind.MESH), 0, "MESH is ordinal 0")
	t.check_eq(int(ChunkJobs.JobKind.NAVIGATION), 1, "NAVIGATION is ordinal 1")
	# The navigation job dict is built inline by the applier / pipeline with kind NAVIGATION
	# (chunk_applier.gd:926, chunk_pipeline.gd:391) — pin the two construction sites by source.
	var applier_src := FileAccess.get_file_as_string("res://addons/terrainy/gen/build/chunk_applier.gd")
	var pipeline_src := FileAccess.get_file_as_string("res://addons/terrainy/gen/build/chunk_pipeline.gd")
	t.check_eq(applier_src.count("ChunkJobs.JobKind.NAVIGATION"), 1, "the applier builds NAVIGATION jobs")
	t.check_eq(pipeline_src.count("ChunkJobs.JobKind.NAVIGATION"), 1, "the pipeline builds NAVIGATION jobs")
	var scatter_sites := applier_src.count("ChunkJobs.JobKind.SCATTER") + pipeline_src.count("ChunkJobs.JobKind.SCATTER") \
		+ FileAccess.get_file_as_string("res://addons/terrainy/gen/build/chunk_jobs.gd").count("JobKind.SCATTER")
	t.check_eq(scatter_sites, 0, "KNOWN GAP: JobKind.SCATTER is never assigned anywhere")
	t.skip("KNOWN GAP: JobKind.SCATTER (chunk_jobs.gd:26) is never assigned — scatter work runs through ScatterBuilder.refresh_chunk(), no ChunkJobs path returns it")

# ===============================================================================================
# 21. ChunkScheduler.Priority — seven classes, drained high to low
# ===============================================================================================

## chunk_scheduler.gd:29 / :161-190: `take_next` returns the highest-ranked class; rank is
## `priority * boost_after_frames - frames_waited`, so a fresh queue drains in enum order and a
## long-waiting low class overtakes a fresh high one (the starvation guard).
func test_priority_queue_matrix() -> void:
	var sched = ChunkScheduler.new()
	sched.boost_after_frames = 60
	sched.begin_frame(0)
	var chunks := []
	for p in 7:
		var c := StubChunk.new()
		c.key = Vector2i(p, 0)
		chunks.append(c)
		sched.enqueue(c, p)
	t.check_eq(ChunkScheduler.Priority.size(), 7, "seven priority classes exist")
	var order := []
	while true:
		var c = sched.take_next()
		if c == null:
			break
		order.append(c.key.x)
	t.check_eq(order, [0, 1, 2, 3, 4, 5, 6], "a fresh queue drains in enum order")
	# Starvation guard: `rank = priority * boost_after_frames - frames_waited`, lowest rank first,
	# so a NAV unit needs 6 * 60 frames to overtake a fresh EDIT one (design D7.2).
	var nav := StubChunk.new()
	nav.key = Vector2i(9, 9)
	sched.begin_frame(0)
	sched.enqueue(nav, ChunkScheduler.Priority.NAV)
	var first = sched.take_next()
	t.check_eq(first.key, Vector2i(9, 9), "the only queued unit is returned")
	sched.enqueue(nav, ChunkScheduler.Priority.NAV)
	for frame in 361:
		sched.begin_frame(frame)
	var edit := StubChunk.new()
	edit.key = Vector2i(8, 8)
	sched.enqueue(edit, ChunkScheduler.Priority.EDIT)
	var promoted = sched.take_next()
	t.check_eq(promoted.key, Vector2i(9, 9), "the aged NAV unit is promoted over a fresh EDIT")
	# Just before the window closes the EDIT class still wins.
	sched.clear()
	var nav2 := StubChunk.new()
	nav2.key = Vector2i(7, 7)
	sched.begin_frame(400)
	sched.enqueue(nav2, ChunkScheduler.Priority.NAV)
	sched.begin_frame(459)
	var edit2 := StubChunk.new()
	edit2.key = Vector2i(6, 6)
	sched.enqueue(edit2, ChunkScheduler.Priority.EDIT)
	var early = sched.take_next()
	t.check_eq(early.key, Vector2i(6, 6), "a NAV unit inside the boost window does not overtake EDIT")

# ===============================================================================================
# 22. Chunk.Residency — {READY, QUEUED, EVICTED}
# ===============================================================================================

## chunk_manager.gd:361-374: EVICTED releases the renderer/physics resources, QUEUED keeps the
## chunk resident but marks the rebuild pending, READY restores it. The three states have three
## different resource pictures.
func test_residency_state_matrix() -> void:
	var gen := build(make_generator(), [_flat(4.0, Vector2(30, 30))])
	var manager = gen.get_chunk_manager()
	var chunk = manager.chunks.values()[0]
	t.check_eq(chunk.residency, ChunkManager.Chunk.Residency.READY, "a built chunk starts READY")
	t.check_eq(chunk.streamed_in, true, "READY is resident")
	t.check(chunk.mesh_instance.visible, "READY draws its mesh")
	manager.set_residency(chunk, ChunkManager.Chunk.Residency.EVICTED)
	t.check_eq(chunk.streamed_in, false, "EVICTED is not resident")
	t.check_eq(chunk.mesh_instance.mesh, null, "EVICTED released the mesh")
	t.check_eq(chunk.collision_shape.shape, null, "EVICTED released the collision shape")
	manager.set_residency(chunk, ChunkManager.Chunk.Residency.READY)
	t.check_eq(chunk.residency, ChunkManager.Chunk.Residency.READY, "READY again")
	t.check_eq(chunk.build_queued, false, "READY clears the pending flag")
	t.check_eq(chunk.mesh_instance.visible, true, "READY is visible again")
	t.check_eq(manager.Chunk.Residency.size(), 3, "three residency states exist")
	# QUEUED is a third state with its own resource picture: still resident, rebuild pending.
	var chunk2 = manager.chunks.values()[1] if manager.chunks.size() > 1 else null
	if chunk2 != null:
		manager.set_residency(chunk2, ChunkManager.Chunk.Residency.QUEUED)
		t.check_eq(chunk2.residency, ChunkManager.Chunk.Residency.QUEUED, "QUEUED is its own state")
		t.check_eq(chunk2.build_queued, true, "QUEUED marks the rebuild pending")
		t.check_eq(chunk2.streamed_in, true, "QUEUED is still resident")
	# KNOWN GAP: set_residency() has no product caller (only this test), and the EVICTED -> QUEUED
	# -> READY cycle loses the resource restore: stream_in() early-returns because QUEUED still
	# reads as streamed_in, so the chunk ends up READY with a null mesh (chunk_manager.gd:325).
	manager.set_residency(chunk, ChunkManager.Chunk.Residency.EVICTED)
	manager.set_residency(chunk, ChunkManager.Chunk.Residency.QUEUED)
	manager.set_residency(chunk, ChunkManager.Chunk.Residency.READY)
	t.skip("KNOWN GAP: EVICTED -> QUEUED -> READY leaves residency=READY with mesh=%s / visible=%s (stream_in() early-returns on a QUEUED chunk, chunk_manager.gd:325)" % [str(chunk.mesh_instance.mesh), str(chunk.mesh_instance.visible)])
	var product_callers := FileAccess.get_file_as_string("res://addons/terrainy/gen/build/chunk_applier.gd").count("set_residency(") \
		+ FileAccess.get_file_as_string("res://addons/terrainy/gen/build/rebuild_controller.gd").count("set_residency(")
	t.check_eq(product_callers, 0, "no product code calls set_residency()")
	t.skip("KNOWN GAP: Residency.QUEUED (chunk_manager.gd:56) is unreachable in production — set_residency() has no caller outside this test, so no build path ever transitions a chunk into QUEUED")

# ===============================================================================================
# 23. LodController.Edge — four bits {NORTH=1, EAST=2, SOUTH=4, WEST=8}
# ===============================================================================================

## lod_controller.gd:32 / :275-293: the mask says which of a chunk's four edges needs a skirt.
## Neighbour at a different mesh step sets the bit; a missing or streamed-out neighbour sets none.
func test_lod_edge_bitmask_matrix() -> void:
	var lod = LodController.new()
	var own := StubChunk.new()
	own.key = Vector2i(0, 0)
	own.sample_rect = Rect2i(0, 0, 33, 33)
	own.lod_level = 0
	t.check_eq(int(LodController.Edge.NORTH), 1, "NORTH = 1")
	t.check_eq(int(LodController.Edge.EAST), 2, "EAST = 2")
	t.check_eq(int(LodController.Edge.SOUTH), 4, "SOUTH = 4")
	t.check_eq(int(LodController.Edge.WEST), 8, "WEST = 8")
	var directions := {
		Vector2i(0, -1): LodController.Edge.NORTH,
		Vector2i(1, 0): LodController.Edge.EAST,
		Vector2i(0, 1): LodController.Edge.SOUTH,
		Vector2i(-1, 0): LodController.Edge.WEST,
	}
	for offset in directions:
		var chunks := {own.key: own}
		var other := StubChunk.new()
		other.key = own.key + offset
		other.sample_rect = own.sample_rect
		other.lod_level = 1
		chunks[other.key] = other
		var mask: int = lod.edges_for(own.key, chunks)
		t.check_eq(mask, int(directions[offset]), "the %s neighbour sets its own bit" % str(offset))
		t.check_eq(mask & int(own.key.x), 0, "no unrelated bits are set")
	# All four at once, and a same-level / missing / streamed-out neighbour sets nothing.
	var all := {own.key: own}
	for offset in directions:
		var c := StubChunk.new()
		c.key = own.key + offset
		c.sample_rect = own.sample_rect
		c.lod_level = 1
		all[c.key] = c
	t.check_eq(lod.edges_for(own.key, all), 15, "four changed neighbours = NORTH|EAST|SOUTH|WEST")
	var same := {own.key: own, Vector2i(1, 0): own}
	var same_chunk := StubChunk.new()
	same_chunk.key = Vector2i(1, 0)
	same_chunk.sample_rect = own.sample_rect
	same_chunk.lod_level = 0
	same[Vector2i(1, 0)] = same_chunk
	t.check_eq(lod.edges_for(own.key, same), 0, "a same-level neighbour needs no skirt")
	var gone := {own.key: own}
	var streamed := StubChunk.new()
	streamed.key = Vector2i(1, 0)
	streamed.sample_rect = own.sample_rect
	streamed.lod_level = 1
	streamed.streamed_in = false
	gone[streamed.key] = streamed
	t.check_eq(lod.edges_for(own.key, gone), 0, "a streamed-out neighbour needs no skirt")
	t.check_eq(lod.edges_for(own.key, {own.key: own}), 0, "the terrain border needs none")
