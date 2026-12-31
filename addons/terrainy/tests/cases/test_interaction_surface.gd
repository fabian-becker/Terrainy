extends "res://addons/terrainy/tests/framework/test_case.gd"

## X5 - interaction sweep: surface contributions x the texture palette x TEXTURE paint x
## `texture_array_size`.
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x5.md (rows X5-01..X5-14) plus the rows the card
## body names on top of it (the full mode x strength x gate matrix, two claims on one layer vs claims
## on different layers, contribution-owned vs declared layers, ADD/SUPPRESS under a cap that binds,
## paint over a claim, a contribution on a group child / a heightmap node / a corridor field, the two
## silently dropped shapes, and the palette insert) = X5-15..X5-24.
##
## This is the area the shipped claim-plane bug lived in, so every case states its numbers and at
## least one knob has to actually BIND:
##   - the PLANE SIZE is `min(texture_array_size, grid.samples)` once a TEXTURE paint layer holds
##     paint, else `grid.samples` (`ControlMaps.plane_size_for`, control_maps.gd:36-42). The fixture
##     grid is 64 cells = 65 samples, so `texture_array_size = 16` makes the plane 16 px: 4 m per
##     plane pixel against 1 m cells, and a claim written at a grid index and read as a plane pixel
##     lands at 16/65 of its distance from the origin and is clipped at pixel 15.
##   - the MODULATION planes are always built at `grid.samples` (control_maps.gd:147), i.e. a
##     different size from the claims in the same scene - both are asserted in X5-02/X5-18.
##   - `MaterialBuilder.MAX_LAYERS = 32` (X5-06), a field `strength = 0` (X5-14), and the palette
##     insert (X5-11/X5-22).
##
## The two conventions a reader has to keep apart (`on_paint_grid := size == paint_grid`,
## control_maps.gd:85): a plane whose size equals `paint_layer_grid` is addressed by pixel CENTRES,
## every other plane by grid sample index scaled by `size / grid.samples`. The fixture keeps
## `paint_layer_grid = 128` and the array at 16/64/2048, so no case accidentally lands on the
## equality that flips the convention (X4-03 measured that flip).
##
## The shader cannot run headless, so every claim is read from the R8 plane through
## `gen.get_weight_planes()` at a world position computed here, and mirrored through
## `MaterialBuilder.blend_weights` (the CPU port of the shader's final blend).

const ControlMaps = preload("res://addons/terrainy/gen/build/control_maps.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
# BrushStamp is inherited from the framework's test_case.gd.

# =================================================================================================
# fixtures
# =================================================================================================

func _layer(layer_name: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = layer_name
	return l

## Hard-edged RECTANGLE field (no falloff): weight exactly 1 inside the footprint, 0 outside.
func _hard(height: float, size: float, pos: Vector3) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.REGION
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(size, size)
	f.domain_falloff = null
	f.profile_height = height
	f.blend_mode = TerrainTypes.BlendMode.ADD
	f.position = pos
	return f

## Corridor along +X at [param z] (the shape roads/rivers use), hard edge, flat cross-section.
func _corridor(width: float, height: float, z: float) -> TerrainFieldNode:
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

func _contrib(layer: TerrainyTextureLayer, mode: int = TerrainySurfaceContribution.Mode.REPLACE,
		strength: float = 1.0, gate: bool = false) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = mode
	c.strength = strength
	c.respect_layer_gate = gate
	return c

## A TEXTURE paint layer added before the generator enters the tree (data allocates at the fixture's
## paint grid, 128 px = 0.5 m).
func _paint_layer(gen: TerrainGenerator, index: int = 0, layer_name: String = "P") -> TerrainPaintLayer:
	var l := TerrainPaintLayer.new()
	l.name = layer_name
	l.kind = TerrainPaintLayer.PaintKind.TEXTURE
	l.texture_layer_index = index
	gen.add_child(l)
	return l

## Paint one flat disc of value 1.0 into a TEXTURE layer (full strength up to the rim).
func _stroke(gen: TerrainGenerator, layer: TerrainPaintLayer, x: float, z: float, radius: float = 4.0) -> void:
	var s := BrushStamp.new(BrushStamp.StrokeOp.TEXTURE, Vector3(x, 0, z), radius, 1.0)
	s.value = 1.0
	s.falloff_lut = PackedFloat32Array([1.0, 1.0])
	gen.paint_stamps(layer, [s])

# =================================================================================================
# observation
# =================================================================================================

func _grid(gen: TerrainGenerator) -> int:
	return gen.get_grid().samples

## Composed (generator-local) height at a world XZ, read at the grid SAMPLE nearest it (never
## `get_height_at()`, which is bilinear and would smear a one-sample footprint over three).
func _h(gen: TerrainGenerator, x: float, z: float) -> float:
	var g: Vector2 = gen.get_grid().sample_of(Vector2(x, z))
	return gen.get_final_map().get_at(clampi(int(round(g.x)), 0, _grid(gen) - 1),
		clampi(int(round(g.y)), 0, _grid(gen) - 1))

## Side length of the claim plane actually stored (`_planes["size"]`, or the image's own width).
func _plane_size(gen: TerrainGenerator) -> int:
	var claims: Array = gen.get_weight_planes()["claims"]
	if claims.is_empty():
		return -1
	return (claims[0] as Image).get_width()

## Plane texel that carries grid sample (gx, gy), in the plane's own convention: pixel CENTRES when
## the plane is the paint canvas, scaled grid index otherwise (control_maps.gd:202-211).
func _texel_for_sample(gen: TerrainGenerator, size: int, gx: int, gy: int) -> Vector2i:
	if size == gen.paint_layer_grid:
		var w := gen.get_terrain_world_rect()
		var px := w.size.x / float(size)
		var wp: Vector2 = gen.get_grid().world_of(gx, gy)
		return Vector2i(clampi(int(floor((wp.x - w.position.x) / px)), 0, size - 1),
			clampi(int(floor((wp.y - w.position.y) / px)), 0, size - 1))
	var scale := float(size) / float(_grid(gen))
	return Vector2i(clampi(int(floor(gx * scale)), 0, size - 1), clampi(int(floor(gy * scale)), 0, size - 1))

## Claim of palette layer [param index] at a world XZ - the texel that covers that position.
func _claim(gen: TerrainGenerator, index: int, x: float, z: float) -> float:
	var img: Image = gen.get_weight_planes()["claims"][index]
	var g: Vector2 = gen.get_grid().sample_of(Vector2(x, z))
	var px := _texel_for_sample(gen, img.get_width(), int(round(g.x)), int(round(g.y)))
	return img.get_pixelv(px).r

## Add (red) / suppress (green) modulation at a world XZ; (-1, -1) when the layer has no plane.
func _mod_at(gen: TerrainGenerator, index: int, x: float, z: float) -> Vector2:
	var mods: Array = gen.get_weight_planes()["modulation"]
	if mods.size() <= index:
		return Vector2(-1.0, -1.0)
	var img: Image = mods[index]
	var g: Vector2 = gen.get_grid().sample_of(Vector2(x, z))
	var px := Vector2i(clampi(int(round(g.x)), 0, img.get_width() - 1), clampi(int(round(g.y)), 0, img.get_height() - 1))
	var c := img.get_pixelv(px)
	return Vector2(c.r, c.g)

## World XZ centroid of a plane's non-zero mass and its total weight. A claim written at the wrong
## world position moves this, a claim clipped out of the plane empties it.
func _centroid(gen: TerrainGenerator, index: int) -> Array:
	var img: Image = gen.get_weight_planes()["claims"][index]
	var size := img.get_width()
	var sx := 0.0
	var sy := 0.0
	var sw := 0.0
	for y in size:
		for x in size:
			var v := img.get_pixel(x, y).r
			if v > 0.02:
				sx += x * v
				sy += y * v
				sw += v
	if sw <= 0.0:
		return [Vector2.ZERO, 0.0]
	var gx := int(round(sx / sw))
	var gy := int(round(sy / sw))
	var world: Vector2
	if size == gen.paint_layer_grid:
		var w := gen.get_terrain_world_rect()
		var px := w.size.x / float(size)
		world = w.position + Vector2(gx + 0.5, gy + 0.5) * px
	else:
		var scale := float(size) / float(_grid(gen))
		world = gen.get_grid().world_of(int(round(gx / scale)), int(round(gy / scale)))
	return [world, sw]

## Unit weight (the field's own blended weight) at a world XZ: the raw material a claim is built
## from before `strength` / the layer gate are applied.
func _uw(gen: TerrainGenerator, node: Node, x: float, z: float) -> float:
	var m: Variant = gen.get_unit_weights().get(node.get_instance_id())
	if m == null:
		return -999.0
	var g: Vector2 = gen.get_grid().sample_of(Vector2(x, z))
	return m.get_at(clampi(int(round(g.x)), 0, _grid(gen) - 1), clampi(int(round(g.y)), 0, _grid(gen) - 1))

## CPU weight mirror at a world XZ: the stored claims plus both modulation channels through
## `MaterialBuilder.blend_weights` (the shader's final blend, material_builder.gd:79-114).
func _mirror(gen: TerrainGenerator, x: float, z: float) -> PackedFloat32Array:
	var n: int = gen.get_palette().size()
	var claims := PackedFloat32Array()
	claims.resize(n)
	var add := PackedFloat32Array()
	add.resize(n)
	var sup := PackedFloat32Array()
	sup.resize(n)
	for i in n:
		claims[i] = _claim(gen, i, x, z)
		var m := _mod_at(gen, i, x, z)
		add[i] = maxf(m.x, 0.0)
		sup[i] = maxf(m.y, 0.0)
	var g: Vector2 = gen.get_grid().sample_of(Vector2(x, z))
	var height: float = gen.get_final_map().get_at(int(round(g.x)), int(round(g.y)))
	var capture: Array = gen.get_state().palette_capture
	return MaterialBuilder.blend_weights(capture, height, 0.0, claims, add, sup)

## Palette names, for the order cases.
func _names(gen: TerrainGenerator) -> Array:
	return gen.get_palette().map(func(l): return l.layer_name)

func _set_layers(gen: TerrainGenerator, layers: Array) -> void:
	var typed: Array[TerrainyTextureLayer] = []
	for l in layers:
		typed.append(l)
	gen.texture_layers = typed

# =================================================================================================
# X5-01 - texture_array_size x grid.samples with a REPLACE claim (the shipped bug's pair)
# =================================================================================================

## X5-01 - `texture_array_size` x `grid.samples`, one REPLACE claim, one TEXTURE layer with paint.
##
## Binding: 64 cells over 64 m = 65 samples; `texture_array_size = 16` and a painted TEXTURE layer
## make `_planes["size"]` = `min(16, 65)` = 16, i.e. 4 m per plane pixel against 1 m cells, while the
## modulation planes stay at 65. The claim is read at a world position computed here, both as a texel
## value and as the plane's centroid.
## Broken shape: a claim written in grid-sample space and read as a plane pixel (the bug that
## shipped at array 2048 over 4097 samples, where every coordinate was halved) is only 16/65 of its
## distance from the origin, and a claim written at a grid index into a 16 px plane is clipped out
## altogether - so the field at world (16, 8), grid sample (48, 40), would read 0.0 at its own centre
## while the plane's far corner lights up. The twin with `texture_array_size = 2048` is the identity
## case (65 px plane, `size == samples`): it passes in both implementations, which is why the pair
## needed a case where the cap binds.
func test_x5_01_texture_array_size_vs_grid_samples_with_a_claim() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
	_set_layers(gen, [grass])
	var paint := _paint_layer(gen, 0)
	build(gen, [field])
	_stroke(gen, paint, -24, -24, 3.0)

	var planes := gen.get_weight_planes()
	t.check_eq(_grid(gen), 65, "the grid is 65 samples per side")
	t.check_eq(int(planes["size"]), 16, "the plane is min(texture_array_size 16, 65 samples) = 16 px")
	t.check_eq(_plane_size(gen), 16, "and both claim slices carry that width")
	t.check(16 < _grid(gen), "the cap binds: the plane is coarser than the grid")
	t.check(planes["has_claims"], "a claim exists")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "the claim is 1.0 at the field's own centre", 0.01)
	t.check_almost_eq(_claim(gen, 1, 16, 24), 0.0, "and 0.0 one field-width further out", 0.02)
	t.check_almost_eq(_claim(gen, 1, 30, 30), 0.0, "and 0.0 at the plane's far corner (the clip corner)", 0.02)
	t.check_almost_eq(_claim(gen, 1, 0, 0), 0.0, "and 0.0 at the world origin", 0.02)
	var c := _centroid(gen, 1)
	t.check_almost_eq(c[0].x, 16.0, "the claim's centroid sits at the field's x", 2.0)
	t.check_almost_eq(c[0].y, 8.0, "and at the field's z", 2.0)
	t.check(c[1] > 0.0, "the claim is inside the plane at all (weight sum %.1f)" % c[1])

	# The uploaded array has to be the plane, not the grid: the shader samples a 16 px R8 slice.
	var weight_array: Variant = gen.current_material().get_shader_parameter("terrainy_weight_planes")
	t.check(weight_array != null, "the material carries a weight array")
	t.check_eq((weight_array as Texture2DArray).get_width(), 16, "the uploaded weight array is 16 px too")
	t.check_eq((weight_array as Texture2DArray).get_layers(), 2, "one slice per palette layer")

	# Twin: the cap does not bind -> plane == grid, and the same world position reads 1.0.
	var grass2 := _layer("grass")
	var rock2 := _layer("rock")
	var field2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field2.surface_contributions = [_contrib(rock2)]
	var wide := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 2048)
	_set_layers(wide, [grass2])
	var paint2 := _paint_layer(wide, 0)
	build(wide, [field2])
	_stroke(wide, paint2, -24, -24, 3.0)
	t.check_eq(int(wide.get_weight_planes()["size"]), 65, "array 2048 over 65 samples leaves the plane at 65 px")
	t.check_eq(int(wide.get_weight_planes()["size"]), _grid(wide), "plane == grid, the identity case")
	t.check_almost_eq(_claim(wide, 1, 16, 8), 1.0, "and the claim is in the same world place", 0.01)

# =================================================================================================
# X5-02 - ADD/SUPPRESS x the planes a REGION update builds
# =================================================================================================

## X5-02 - `TerrainySurfaceContribution` (ADD) x the modular planes built during a region update.
##
## Binding: `ControlMaps.build` fills `modulation` only `if not mod_units.is_empty() and area ==
## full` (control_maps.gd:146); `_update_planes_region` always passes a sub-rect, so a TEXTURE stroke
## recomputes claims for its rect and returns `modulation: []` - `has_modulation` in that partial
## result is still true, because it only reports that mod_units exist.
## Broken shape: a stroke path that rebuilt the whole planes dictionary from the region result (or
## uploaded `part["modulation"]`) would drop every ADD/SUPPRESS channel - the array would become
## empty or a 4x4 rect - and the layer that was being added to would snap back to its band weight.
func test_x5_02_modulation_planes_survive_a_region_update() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var sand := _layer("sand")
	var claim_field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	claim_field.surface_contributions = [_contrib(rock, TerrainySurfaceContribution.Mode.REPLACE)]
	var add_field := _hard(6.0, 16.0, Vector3(-16, 0, 8))
	add_field.surface_contributions = [_contrib(sand, TerrainySurfaceContribution.Mode.ADD, 0.5)]
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
	_set_layers(gen, [grass])
	var paint := _paint_layer(gen, 0)
	build(gen, [claim_field, add_field])
	_stroke(gen, paint, -24, -24, 3.0)

	var planes := gen.get_weight_planes()
	t.check_eq(int(planes["size"]), 16, "claims are capped at 16 px")
	t.check_eq((planes["modulation"] as Array).size(), 3, "one modulation plane per palette layer")
	t.check_eq((planes["modulation"][2] as Image).get_width(), _grid(gen), "modulation is built at grid.samples (65), not at the claim size")
	t.check(planes["has_modulation"], "the flag is set")
	t.check_almost_eq(_mod_at(gen, 2, -16, 8).x, 0.5, "ADD strength 0.5 lands 0.5 in the red channel", 0.02)
	t.check_almost_eq(_mod_at(gen, 2, -16, 8).y, 0.0, "and nothing in the green channel", 0.02)

	# The partial product the stroke path really gets: claims only, no modulation, 4x4.
	var ctx := gen.composition_context(gen.get_grid())
	var snaps: Array = []
	for l in gen.get_paint_layers():
		if l.enabled:
			snaps.append(l.make_snapshot(ctx, false))
	var capture: Array = gen.get_state().palette_capture
	var part := ControlMaps.build(gen.get_grid(), gen.get_terrain_world_rect(), gen.get_final_map(),
		planes["units"], gen.get_unit_weights(), snaps, capture, gen.paint_layer_grid,
		int(planes["size"]), Rect2i(10, 10, 4, 4), gen.texture_array_size)
	t.check_eq(part["region"], Rect2i(10, 10, 4, 4), "the region is the sub-rect asked for")
	t.check_eq((part["claims"][0] as Image).get_width(), 4, "the partial claim is 4 px wide")
	t.check_eq((part["modulation"] as Array).size(), 0, "the partial product carries NO modulation array")
	t.check(part["has_modulation"], "but still reports has_modulation, so the caller cannot tell from the flag")

	# A stroke inside the ADD footprint: claims are re-blitted, the modulation array must survive.
	_stroke(gen, paint, -16, 8, 6.0)
	var after := gen.get_weight_planes()
	t.check_eq(int(after["size"]), 16, "the claim plane kept its size through the stroke")
	t.check_eq((after["modulation"] as Array).size(), 3, "the modulation array is still complete")
	t.check_eq((after["modulation"][2] as Image).get_width(), _grid(gen), "and still 65 px")
	t.check(after["has_modulation"], "has_modulation is still true")
	t.check_almost_eq(_mod_at(gen, 2, -16, 8).x, 0.5, "the ADD value under the stroke is unchanged (0.5)", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the REPLACE claim elsewhere is unchanged", 0.01)
	t.check_almost_eq(_claim(gen, 1, -16, 8), 0.0, "the stroke did not spread the claim to the other field", 0.02)

# =================================================================================================
# X5-03 - two contributions on the SAME layer
# =================================================================================================

## X5-03 - two `surface_contributions` on one palette layer.
##
## Binding: claims accumulate as `1 - (1-a)(1-b)` (control_maps.gd:109), then
## `_normalize_total` only divides when the SUM OVER LAYERS exceeds 1 (control_maps.gd:111-112,
## 239-246) - two claims on the same layer land in one buffer, so they saturate at 1 instead of
## being normalized against each other.
## Broken shape: `+=` instead of the mix would read 2.0 (only R8 clamps it) and two half-claims would
## read 1.0 instead of the union 0.75; normalizing per claim instead of per layer would read 0.5/0.5
## on ONE layer, i.e. half the terrain unpainted.
func test_x5_03_two_contributions_on_the_same_layer() -> void:
	# Both strength 1, overlapping hard footprints: the union is exactly 1, not 2.
	var grass := _layer("grass")
	var rock := _layer("rock")
	var big := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var small := _hard(6.0, 8.0, Vector3(16, 0, 8))
	big.surface_contributions = [_contrib(rock)]
	small.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [big, small])
	t.check_eq(gen.get_palette().size(), 2, "one contribution-owned layer, not two")
	var planes := gen.get_weight_planes()
	t.check_eq((planes["claims"] as Array).size(), 2, "two claim planes")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "both full claims saturate at 1 in the overlap", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 3), 1.0, "and the big field alone still claims 1", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 24), 0.0, "outside both footprints the claim is 0", 0.02)
	var mirror := _mirror(gen, 16, 8)
	t.check_almost_eq(mirror[1], 1.0, "the CPU mirror hands the layer 1.0, not 2.0", 0.02)
	t.check_almost_eq(mirror[0], 0.0, "and the other layer nothing", 0.02)

	# Both strength 0.5: the union formula reads 0.75, not 1.0 and not 0.5.
	var grass2 := _layer("grass")
	var rock2 := _layer("rock")
	var big2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var small2 := _hard(6.0, 8.0, Vector3(16, 0, 8))
	big2.surface_contributions = [_contrib(rock2, TerrainySurfaceContribution.Mode.REPLACE, 0.5)]
	small2.surface_contributions = [_contrib(rock2, TerrainySurfaceContribution.Mode.REPLACE, 0.5)]
	var half := make_generator(64, 64.0)
	_set_layers(half, [grass2])
	build(half, [big2, small2])
	t.check_almost_eq(_claim(half, 1, 16, 8), 0.75, "two half claims mix to 0.75 in the overlap", 0.01)
	t.check_almost_eq(_claim(half, 1, 16, 3), 0.5, "and stay 0.5 where only one acts", 0.01)
	t.check_almost_eq(_claim(half, 1, 16, 24), 0.0, "0 outside", 0.02)
	t.check_almost_eq(_mirror(half, 16, 8)[1], 0.75, "the mirror agrees with the plane", 0.01)

# =================================================================================================
# X5-04 - strength x respect_layer_gate
# =================================================================================================

## X5-04 - `TerrainySurfaceContribution.strength` x `respect_layer_gate`.
##
## Binding: `v = clamp(w * strength, 0, 1)` and then, with the gate on, `v *= layer_weight(height,
## slope)` at the plane pixel's nearest grid sample (control_maps.gd:103-107, 213-223). The target
## layer's band is `height_min = 100 .. height_max = 200` with zero falloff, so it excludes the
## surface the field raises (0..6 m) and the gate must zero the claim.
## Broken shape: a gate evaluated at height 0 / slope 0 (the pre-fix mistake) would read the band as
## "0 is below 100" -> 0 anyway here, so the sharper shape is a gate that ignores the band entirely
## (claim 1.0 at strength 1 with the gate on) or that scales by strength twice (0.25 instead of 0.5).
func test_x5_04_strength_vs_respect_layer_gate() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	rock.height_min = 100.0
	rock.height_max = 200.0
	rock.height_falloff = 0.0
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var c := _contrib(rock, TerrainySurfaceContribution.Mode.REPLACE, 1.0, false)
	field.surface_contributions = [c]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [field])
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "strength 1, gate off: full claim", 0.01)
	c.respect_layer_gate = true
	gen.rebuild_now()
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "the same claim with the gate on: the band excludes the surface", 0.02)
	c.respect_layer_gate = false
	c.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.5, "strength 0.5 scales the claim to 0.5", 0.01)
	t.check_almost_eq(_claim(gen, 1, 16, 24), 0.0, "outside the footprint nothing changes", 0.02)
	var mirror := _mirror(gen, 16, 8)
	t.check_almost_eq(mirror[1], 0.5, "the CPU mirror settles the layer to 0.5", 0.01)
	t.check_almost_eq(mirror[0], 0.5, "and the other layer to the remainder", 0.01)
	c.respect_layer_gate = true
	gen.rebuild_now()
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "gate on at strength 0.5 is still 0", 0.02)
	t.check_almost_eq(_mirror(gen, 16, 8)[1], 0.0, "and the mirror follows", 0.02)
	c.strength = 0.0
	c.respect_layer_gate = false
	gen.rebuild_now()
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "strength 0 claims nothing", 0.02)

# =================================================================================================
# X5-05 - ADD contribution x a Multiply palette layer
# =================================================================================================

## X5-05 - `TerrainySurfaceContribution.mode = ADD` x `TerrainyTextureLayer.blend_mode = Multiply`.
##
## Binding: ADD goes to the modulation plane (red), and `blend_weights` divides only the Normal-mode
## layers by their own total (material_builder.gd:91-98) before settling the claims: a Multiply layer
## keeps `w = own_band + add`, un-normalized.
## Broken shape: normalizing every layer's weight (the pre-fix shape) would give the Multiply layer
## 1/3 instead of 2 - i.e. the added layer would be capped by the palette it is supposed to sit on
## top of, and the shader's documented order (add before normalization, Multiply outside the total)
## would be inverted.
func test_x5_05_add_contribution_vs_a_multiply_layer() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock, TerrainySurfaceContribution.Mode.ADD, 1.0)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, rock])
	build(gen, [field])
	t.check_eq(rock.blend_mode, 0, "the layer starts Normal (0 = Normal, 1 = Add, 2 = Multiply)")
	t.check_almost_eq(_mod_at(gen, 1, 16, 8).x, 1.0, "the ADD claim is 1.0 in the red channel", 0.02)
	var normal := _mirror(gen, 16, 8)
	t.check_almost_eq(normal[1], 2.0 / 3.0, "Normal: the layer takes 2/3 after normalization", 0.01)
	t.check_almost_eq(normal[0], 1.0 / 3.0, "and the base layer 1/3", 0.01)
	rock.blend_mode = 2
	gen.rebuild_now()
	var mult := _mirror(gen, 16, 8)
	t.check_almost_eq(mult[1], 2.0, "Multiply: own band 1.0 + add 1.0 = 2.0, outside the normal total", 0.01)
	t.check_almost_eq(mult[0], 1.0, "and the base layer is normalized against itself only", 0.01)
	t.check_almost_eq(_mod_at(gen, 1, 16, 8).x, 1.0, "the modulation plane does not care about the blend mode", 0.02)

	# SUPPRESS on a Multiply layer: w = 1.0 * (1 - 1) = 0, same number on both modes.
	var grass2 := _layer("grass")
	var rock2 := _layer("rock")
	rock2.blend_mode = 2
	var field2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field2.surface_contributions = [_contrib(rock2, TerrainySurfaceContribution.Mode.SUPPRESS, 1.0)]
	var sup := make_generator(64, 64.0)
	_set_layers(sup, [grass2, rock2])
	build(sup, [field2])
	t.check_almost_eq(_mod_at(sup, 1, 16, 8).y, 1.0, "SUPPRESS writes the green channel", 0.02)
	t.check_almost_eq(_mirror(sup, 16, 8)[1], 0.0, "Multiply + suppress 1 removes the layer", 0.02)
	rock2.blend_mode = 0
	sup.rebuild_now()
	t.check_almost_eq(_mirror(sup, 16, 8)[1], 0.0, "Normal + suppress 1 removes it too", 0.02)

# =================================================================================================
# X5-06 - the 32-layer palette cap
# =================================================================================================

## X5-06 - `texture_layers.size() >= 32` x a contribution that would append its own layer.
##
## Binding: `_resolve_contributions` skips the contribution when `palette.size() >= 32`, with a
## `push_warning` and nothing else (plan_builder.gd:121-126); `MaterialBuilder.MAX_LAYERS` is 32 and
## the claim planes follow the palette, so a 33rd append would write a slice the shader cannot index.
## Broken shape: a 33rd append would make `get_palette()` 33 and the claim array 33 while
## `layer_texture_index`/the weight array stay 32 deep - a claim that exists nowhere, or an index-32
## write into a 32-slice array.
func test_x5_06_the_32_layer_palette_cap() -> void:
	var layers: Array = []
	for i in 32:
		layers.append(_layer("L%d" % i))
	var extra := _layer("extra33")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(extra)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, layers)
	build(gen, [field])
	var planes := gen.get_weight_planes()
	t.check_eq(gen.get_palette().size(), 32, "the palette stops at 32 layers")
	t.check_eq((planes["claims"] as Array).size(), 32, "and so do the claim planes")
	t.check(not gen.get_palette().has(extra), "the 33rd layer is absent from the palette")
	t.check(not planes["has_claims"], "with the only claim gone, has_claims is false")
	t.check_almost_eq(_uw(gen, field, 16, 8), 1.0, "the field itself still acts (its weight is 1)", 0.01)
	var lit := 0
	for i in 32:
		if _claim(gen, i, 16, 8) > 0.02:
			lit += 1
	t.check_eq(lit, 0, "no layer claims the field's footprint")
	t.check_eq(gen.texture_layers.size(), 32, "the declared palette is untouched")

	# One layer fewer: the contribution fits and claims the last slice.
	var layers2: Array = []
	for i in 31:
		layers2.append(_layer("L%d" % i))
	var extra2 := _layer("extra33")
	var field2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field2.surface_contributions = [_contrib(extra2)]
	var fits := make_generator(64, 64.0)
	_set_layers(fits, layers2)
	build(fits, [field2])
	t.check_eq(fits.get_palette().size(), 32, "31 declared + 1 contribution = 32")
	t.check(fits.get_palette().has(extra2), "the contribution-owned layer is appended at the cap")
	t.check_almost_eq(_claim(fits, 31, 16, 8), 1.0, "and claims slice 31", 0.01)
	t.check(fits.get_weight_planes()["has_claims"], "has_claims is true here")

# =================================================================================================
# X5-07 - texture_array_size is in neither signature
# =================================================================================================

## X5-07 - `texture_array_size` x `RebuildController.compose_sig` / `_planes`.
##
## Binding: the export is in neither `compose_sig` (rebuild_controller.gd:175-177) nor `paint_sig`
## (178-182), and its setter only sets `_material_dirty` (terrain_generator.gd:414-417): the next
## rebuild takes the `compose_reused` path and keeps the OLD plane size.
## Broken shape (the one measured): after `texture_array_size = 64` the planes stay 65 px, while
## `ControlMaps.plane_size_for` - the rule they were built from - already answers 64. The knob
## cannot invalidate itself; only an unrelated compose (a palette change here) picks it up.
func test_x5_07_texture_array_size_does_not_invalidate_the_planes() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 2048)
	_set_layers(gen, [grass])
	var paint := _paint_layer(gen, 0)
	build(gen, [field])
	_stroke(gen, paint, -24, -24, 3.0)
	gen.rebuild_now()
	t.check_eq(int(gen.get_weight_planes()["size"]), 65, "built with array 2048: plane == grid")
	t.check_eq((gen.get_weight_planes()["claims"][0] as Image).get_width(), 65, "and the images are 65 px")
	gen.texture_array_size = 64
	gen.rebuild_now()
	t.check_eq(gen.texture_array_size, 64, "the knob changed")
	t.check_eq(int(gen.get_weight_planes()["size"]), 64, "ONE rebuild re-plans the planes at the new cap")
	t.check_eq((gen.get_weight_planes()["claims"][0] as Image).get_width(), 64,
		"and the stored claim images are the 64 px ones, not the old 65")
	var answer := ControlMaps.plane_size_for(gen.get_grid(), _snaps(gen), gen.get_palette().size(),
		gen.paint_layer_grid, gen.texture_array_size)
	t.check_eq(answer, 64, "the stored planes and their own rule now agree")
	t.check_almost_eq(_claim(gen, 0, -24.0, -24.0), 1.0, "and the stroke survived the re-plan", 0.05)
	gen.rebuild_now()
	t.check_eq(int(gen.get_weight_planes()["size"]), 64, "a second rebuild is a no-op, not a second size")
	# Raising the cap re-plans once too: min(512, 65) = 65 is the composition grid again.
	gen.texture_array_size = 512
	gen.rebuild_now()
	t.check_eq(int(gen.get_weight_planes()["size"]), 65, "min(512, 65) = 65 in one rebuild")
	t.check_eq((gen.get_weight_planes()["claims"][0] as Image).get_width(), 65, "images 65 px again")
	t.check_almost_eq(_claim(gen, 0, -24.0, -24.0), 1.0, "the stroke is still there", 0.05)

## Paint snapshots for a direct `plane_size_for` call.
func _snaps(gen: TerrainGenerator) -> Array:
	var ctx := gen.composition_context(gen.get_grid())
	var out: Array = []
	for l in gen.get_paint_layers():
		if l.enabled:
			out.append(l.make_snapshot(ctx, false))
	return out

# =================================================================================================
# X5-08 - the uploaded Texture2DArray size vs the export
# =================================================================================================

## X5-08 - `texture_array_size` x the palette's own texture size (`_resolve_array_size`).
##
## Binding: the upload size is `min(largest map, texture_array_size)` floored to a power of two, at
## least 16 (material_builder.gd:288-305), and it is independent of the CLAIM plane size (a different
## `min`, against grid.samples). 3000 px with array 16 -> 16; 3000 px with array 1000 -> 512 while the
## claim plane stays at 65; an 8 px map with array 2048 -> 16, i.e. UPSCALED.
## Broken shape: one size for both (or a floor/ceiling mix) would upload 3000 px (48 MB per map at
## RGBA8), or 8 px for the small map -- and a claim plane sized from the texture would follow the
## power of two instead of the array cap.
func test_x5_08_array_size_cap_vs_the_uploaded_arrays() -> void:
	var big := _layer("big")
	big.albedo_texture = ImageTexture.create_from_image(Image.create(3000, 3000, false, Image.FORMAT_RGBA8))
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
	_set_layers(gen, [big])
	var paint := _paint_layer(gen, 0)
	build(gen, [field])
	_stroke(gen, paint, -24, -24, 3.0)
	var arr: Variant = gen.current_material().get_shader_parameter("albedo_textures")
	t.check(arr != null, "the material carries an albedo array")
	t.check_eq((arr as Texture2DArray).get_width(), 16, "3000 px map, array 16: uploaded at 16")
	t.check_eq(int(gen.get_weight_planes()["size"]), 16, "and the claim plane is min(16, 65) = 16")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "the claim is in the field's own place", 0.01)

	var mid := _layer("mid")
	mid.albedo_texture = ImageTexture.create_from_image(Image.create(3000, 3000, false, Image.FORMAT_RGBA8))
	var rock2 := _layer("rock2")
	var field2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field2.surface_contributions = [_contrib(rock2)]
	var gen2 := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 1000)
	_set_layers(gen2, [mid])
	var paint2 := _paint_layer(gen2, 0)
	build(gen2, [field2])
	_stroke(gen2, paint2, -24, -24, 3.0)
	var arr2: Variant = gen2.current_material().get_shader_parameter("albedo_textures")
	t.check_eq((arr2 as Texture2DArray).get_width(), 512, "3000 px map, array 1000: floored to 512")
	t.check_eq(int(gen2.get_weight_planes()["size"]), 65, "the claim plane is min(1000, 65) = 65, a different min")
	t.check((arr2 as Texture2DArray).get_width() != int(gen2.get_weight_planes()["size"]), "the two sizes are independent")

	var small := _layer("small")
	small.albedo_texture = ImageTexture.create_from_image(Image.create(8, 8, false, Image.FORMAT_RGBA8))
	var gen3 := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 2048)
	_set_layers(gen3, [small])
	build(gen3)
	var arr3: Variant = gen3.current_material().get_shader_parameter("albedo_textures")
	t.check_eq((arr3 as Texture2DArray).get_width(), 16, "an 8 px map is upscaled to the 16 px floor")

# =================================================================================================
# X5-09 - the first TEXTURE stroke changes the plane size of the session
# =================================================================================================

## X5-09 - `paint_layer_grid` x `texture_array_size`, before and after the first stroke.
##
## Binding: `plane_size_for` returns `grid.samples` until a TEXTURE layer has a non-empty
## `content_rect`, and only then `min(array, samples)` (control_maps.gd:36-42). With array 16 the
## first stroke re-plans every claim plane from 65 px to 16 px - the whole session changes size
## because one pixel was painted.
## Broken shape: claims already stored in the 65 px planes would be blitted into the new 16 px ones
## at their raw pixel indices (the claim would jump to the plane's corner), or the size would only be
## recomputed on the next full compose (the claims keep a size their rule no longer gives).
func test_x5_09_first_stroke_changes_the_plane_size() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
	_set_layers(gen, [grass])
	var paint := _paint_layer(gen, 0)
	build(gen, [field])
	t.check_eq(int(gen.get_weight_planes()["size"]), 65, "an empty TEXTURE layer leaves the plane at grid.samples")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "the claim is at the field's centre", 0.01)

	_stroke(gen, paint, -24, -24, 3.0)
	# The stroke goes through notify_paint_rect_changed -> _update_planes_region, not a rebuild.
	t.check_eq(int(paint.texture_layer_index), 0, "the paint went to palette layer 0")
	t.check_eq(int(gen.get_weight_planes()["size"]), 16, "the first stroke re-plans the claims to min(16, 65)")
	t.check_eq(_plane_size(gen), 16, "both stored claim slices are 16 px")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the claim is STILL at the field's centre after the resize", 0.01)
	t.check_almost_eq(_claim(gen, 1, 30, 30), 0.0, "not at the new plane's far corner", 0.02)
	var c := _centroid(gen, 1)
	t.check_almost_eq(c[0].x, 16.0, "the centroid did not move", 2.0)
	t.check_almost_eq(c[0].y, 8.0, "in either axis", 2.0)
	# A second stroke must not move it again.
	_stroke(gen, paint, -22, -24, 2.0)
	t.check_eq(int(gen.get_weight_planes()["size"]), 16, "the plane size is stable across further strokes")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the claim stays put", 0.01)

# =================================================================================================
# X5-10 - a group cannot carry contributions, its child can
# =================================================================================================

## X5-10 — `TerrainFieldGroup` carrying `surface_contributions` x `unit_weights`.
##
## Binding: a contribution resolves for the unit that OWNS it and claims the weight that unit's
## blend recorded (`unit_weights[node_id]`, times the enclosing factor published in its meta) —
## the same source a field's claim reads (control_maps.gd:100-112). A GROUP records a weight map as
## well (its coverage, i.e. presence x its mask), so a contribution on the group itself resolves
## against the group's own composite. A group CHILD keeps resolving against the child, unchanged.
## Broken shape: a resolver that only walked FIELD units, so a group's contributions are inert dead
## configuration; or one that resolved a group's contribution against a weight map the composer
## does not fill (`unit_weights` without groups), i.e. a claim of 0 everywhere.
func test_x5_10_group_contributions_vs_a_group_child() -> void:
	var group := TerrainFieldGroup.new()
	t.check("surface_contributions" in group, "TerrainFieldGroup carries surface_contributions")
	t.check(group.get_property_list().any(func(p): return p["name"] == "surface_contributions"),
		"and it appears in its property list, so the inspector offers one")

	var grass := _layer("grass")
	var rock := _layer("rock")
	# The GROUP owns a contribution: it claims the group's own composite weight.
	var group2 := TerrainFieldGroup.new()
	group2.name = "Group"
	group2.surface_contributions = [_contrib(rock)]
	var child := _hard(6.0, 16.0, Vector3(16, 0, 8))
	group2.add_child(child)
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [group2])
	t.check_eq(gen.get_palette().size(), 2, "the group's contribution appends its layer")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "a contribution on the GROUP resolves where the group composed", 0.01)
	t.check_almost_eq(_claim(gen, 1, 16, 24), 0.0, "and stops with the group's coverage", 0.02)
	t.check_almost_eq(gen.get_final_map().get_at(48, 40), 6.0, "the child's height went through the group", 0.05)
	var units: Array = gen.get_weight_planes()["units"]
	var ids: Array = units.map(func(u): return u["node_id"])
	t.check(ids.has(group2.get_instance_id()), "the claim is resolved for the GROUP's unit")
	t.check(gen.get_unit_weights().has(group2.get_instance_id()), "the group has the weight map it claims from")

	# The group CHILD keeps its own contribution: same path, one level down.
	var group3 := TerrainFieldGroup.new()
	var child3 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	child3.surface_contributions = [_contrib(rock)]
	group3.add_child(child3)
	var gen2 := make_generator(64, 64.0)
	_set_layers(gen2, [grass])
	build(gen2, [group3])
	t.check_eq(gen2.get_palette().size(), 2, "the child's contribution appends its layer")
	t.check_almost_eq(_claim(gen2, 1, 16, 8), 1.0, "a contribution on a group CHILD resolves", 0.01)
	t.check_almost_eq(_claim(gen2, 1, 16, 24), 0.0, "and stops with the child's footprint", 0.02)
	t.check_almost_eq(gen2.get_final_map().get_at(48, 40), 6.0, "the child's height went through the group", 0.05)
	var ids2: Array = gen2.get_weight_planes()["units"].map(func(u): return u["node_id"])
	t.check(ids2.has(child3.get_instance_id()), "the claim is resolved for the child's unit")
	t.check(not ids2.has(group3.get_instance_id()), "a group without a contribution owns no claim entry")

# =================================================================================================
# X5-11 - the claim follows the layer through a palette insert
# =================================================================================================

## X5-11 - `texture_layers` order x the claim's palette index.
##
## Binding: a contribution resolves its layer by RESOURCE IDENTITY at plan time
## (`palette.find(contribution.texture_layer)`, plan_builder.gd:121), so inserting a layer at index 0
## re-indexes the palette and the claim has to move with its layer, not with its old index.
## Broken shape: a claim stored against the palette index it had last rebuild would stay on slice 1
## after the insert - the new "sand" layer would inherit the rock claim (1.0) and rock would read 0.
func test_x5_11_palette_insert_moves_the_claim_with_its_layer() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, rock])
	build(gen, [field])
	t.check_eq(_names(gen), ["grass", "rock"], "the palette is the declared order")
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "grass claims nothing", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "rock holds the claim at index 1", 0.01)

	var sand := _layer("sand")
	_set_layers(gen, [sand, grass, rock])
	gen.rebuild_now()
	t.check_eq(_names(gen), ["sand", "grass", "rock"], "sand was inserted at index 0")
	t.check_eq((gen.get_weight_planes()["claims"] as Array).size(), 3, "three claim planes")
	t.check_almost_eq(_claim(gen, 2, 16, 8), 1.0, "the claim followed rock to index 2", 0.01)
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "sand did not inherit it", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "nor did grass", 0.02)
	var mirror := _mirror(gen, 16, 8)
	t.check_almost_eq(mirror[2], 1.0, "the CPU mirror agrees: rock 1.0", 0.02)
	t.check_almost_eq(mirror[0] + mirror[1], 0.0, "and the two layers before it 0", 0.02)
	t.check_almost_eq(_uw(gen, field, 16, 8), 1.0, "the field weight did not change", 0.01)

# =================================================================================================
# X5-13 - has_claims with no contribution and no paint
# =================================================================================================

## X5-13 - `custom_material` x `terrainy_has_claims` with an empty claim set.
##
## Binding: `has_claims` is `not (claim_units.is_empty() and texture_layers.is_empty())`
## (control_maps.gd:71) and is uploaded as a uniform for a custom ShaderMaterial
## (material_builder.gd:155). With a palette of one and no contribution/paint the flag is false -
## but the array is NOT a 1x1 dummy: `_array_or_dummy` keeps the real claim images, so the upload is
## a full-size zero plane (65 px here) and only the flag says "ignore it".
## Broken shape: a custom shader that ignores the flag blends layer 0 everywhere (UNTESTABLE headless
## - it is a pixel question); a dummy upload would make `terrainy_weight_planes` 1x1, so a shader that
## sampled it with terrain UVs would read one texel wherever it looked.
func test_x5_13_custom_material_vs_has_claims() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	var material := ShaderMaterial.new()
	material.shader = load("res://addons/terrainy/shaders/terrain2_material.gdshader")
	gen.custom_material = material
	build(gen, [field])
	var planes := gen.get_weight_planes()
	t.check(not planes["has_claims"], "no contribution and no paint: has_claims is false")
	t.check_eq(material.get_shader_parameter("terrainy_has_claims"), false, "and the uniform says the same")
	t.check_eq((planes["claims"] as Array).size(), 1, "one zero plane for the one palette layer")
	var arr: Variant = material.get_shader_parameter("terrainy_weight_planes")
	t.check(arr != null, "the array is bound even without claims")
	t.check_eq((arr as Texture2DArray).get_width(), _grid(gen), "it is a full-size zero plane, not a 1x1 dummy")
	t.check_eq((arr as Texture2DArray).get_layers(), 1, "one slice per palette layer")
	field.surface_contributions = [_contrib(rock)]
	gen.rebuild_now()
	t.check(gen.get_weight_planes()["has_claims"], "a contribution flips has_claims")
	t.check_eq(material.get_shader_parameter("terrainy_has_claims"), true, "and the uniform follows")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "the new layer claims the field", 0.01)

# =================================================================================================
# X5-14 - a field's strength 0 makes its contribution invisible
# =================================================================================================

## X5-14 - a field's `strength = 0` x its `surface_contributions`.
##
## Binding: the claim is the field's BLENDED weight (`domain x strength x mask`, via `unit_weights`),
## so `strength = 0` makes it 0 even though the contribution is REPLACE, enabled and strength 1 - and
## `has_claims` is still true, because it only reports that a claim UNIT exists
## (control_maps.gd:71). This is the "strength 0" cap row: the claim plane is all zero while the
## palette and the flag both say there is a claim.
## Broken shape: a claim baked from the domain alone (ignoring the field's strength) would read 1.0
## over the footprint while the terrain stayed flat - geometry that does not move and a texture that
## does.
func test_x5_14_field_strength_0_vs_its_contribution() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.strength = 0.0
	field.surface_contributions = [_contrib(rock, TerrainySurfaceContribution.Mode.REPLACE, 1.0)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [field])
	var planes := gen.get_weight_planes()
	t.check_almost_eq(_uw(gen, field, 16, 8), 0.0, "the field's own weight is 0 at strength 0", 0.001)
	t.check_almost_eq(gen.get_final_map().get_at(48, 40), 0.0, "and it raises nothing", 0.001)
	t.check_eq(gen.get_palette().size(), 2, "the contribution still appends its layer")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "but the claim is 0 over its own footprint", 0.02)
	t.check(planes["has_claims"], "has_claims is true anyway - the flag means 'a claim unit exists'")
	t.check_almost_eq(_mirror(gen, 16, 8)[1], 0.0, "and the CPU mirror gives the layer nothing", 0.02)
	field.strength = 1.0
	gen.rebuild_now()
	t.check_almost_eq(gen.get_final_map().get_at(48, 40), 6.0, "strength 1 raises the field", 0.05)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the claim appears with it", 0.01)

# =================================================================================================
# X5-15 - the full mode x strength x gate matrix
# =================================================================================================

## X5-15 - `mode` {REPLACE, ADD, SUPPRESS} x `strength` {0, 0.5, 1} x `respect_layer_gate`, all 18
## combinations, each read on the claim plane AND on the modulation plane AND through the CPU mirror.
##
## Binding: REPLACE writes `1-(1-a)(1-b)` into the claim buffer (control_maps.gd:109), ADD/SUPPRESS
## write `clamp(w*strength)` into the red/green channel of the modulation planes (159-170), and the
## gate multiplies either by the target layer's own band (107 / 167). The layer band excludes the
## surface (height 100..200, zero falloff), so the gate has to zero all three modes.
## Broken shape: a mode that lands in the wrong plane (ADD in the claims), a strength applied twice
## (0.25), a gate that only works for REPLACE, or a clamp that lets 0.5 read as 1.0.
func test_x5_15_mode_strength_gate_matrix() -> void:
	var modes := [TerrainySurfaceContribution.Mode.REPLACE, TerrainySurfaceContribution.Mode.ADD,
		TerrainySurfaceContribution.Mode.SUPPRESS]
	var names := ["REPLACE", "ADD", "SUPPRESS"]
	for mode in 3:
		for step in 3:
			var strength := float(step) * 0.5
			for gate in [false, true]:
				var grass := _layer("grass")
				var rock := _layer("rock")
				rock.height_min = 100.0
				rock.height_max = 200.0
				rock.height_falloff = 0.0
				var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
				field.surface_contributions = [_contrib(rock, modes[mode], strength, gate)]
				var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
				_set_layers(gen, [grass])
				var paint := _paint_layer(gen, 0)
				build(gen, [field])
				_stroke(gen, paint, -24, -24, 3.0)
				var tag := "%s s=%.1f gate=%s" % [names[mode], strength, str(gate)]
				var claim := _claim(gen, 1, 16, 8)
				var mod := _mod_at(gen, 1, 16, 8)
				var mirror := _mirror(gen, 16, 8)
				var expected := 0.0 if gate else strength
				if mode == 0:
					t.check_almost_eq(claim, expected, "%s: claim plane" % tag, 0.02)
					var mods: Array = gen.get_weight_planes()["modulation"]
					t.check_eq(mods.size(), 0, "%s: a REPLACE-only scene has no modulation planes" % tag)
					t.check_almost_eq(mirror[1], expected, "%s: CPU mirror" % tag, 0.02)
				elif mode == 1:
					t.check_almost_eq(claim, 0.0, "%s: no claim for ADD" % tag, 0.02)
					t.check_almost_eq(mod.x, expected, "%s: red modulation channel" % tag, 0.02)
					t.check_almost_eq(mod.y, 0.0, "%s: green stays 0" % tag, 0.02)
				else:
					t.check_almost_eq(claim, 0.0, "%s: no claim for SUPPRESS" % tag, 0.02)
					t.check_almost_eq(mod.y, expected, "%s: green modulation channel" % tag, 0.02)
					t.check_almost_eq(mod.x, 0.0, "%s: red stays 0" % tag, 0.02)
				gen.queue_free()

# =================================================================================================
# X5-16 - claims on DIFFERENT layers are normalized against each other
# =================================================================================================

## X5-16 - two (then three) contributions on DIFFERENT layers, overlapping.
##
## Binding: `_normalize_total` divides every claim by the column total once the total exceeds 1
## (control_maps.gd:111-112, 239-246): two full claims on two layers become 0.5/0.5, three become
## 1/3 each, and where only one field acts the claim stays 1.0.
## Broken shape: normalizing per claim (0.5 at the single-field point too) would halve the terrain
## everywhere, and clamping instead of dividing (both at 1.0, total 2) would leave the shader with a
## 2.0 weight sum - i.e. a 50 % brighter terrain in the overlap.
func test_x5_16_two_layers_are_normalized_against_each_other() -> void:
	var grass := _layer("grass")
	var a := _layer("a")
	var b := _layer("b")
	var fa := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var fb := _hard(6.0, 8.0, Vector3(16, 0, 8))
	fa.surface_contributions = [_contrib(a)]
	fb.surface_contributions = [_contrib(b)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [fa, fb])
	t.check_eq(gen.get_palette().size(), 3, "two contribution-owned layers")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.5, "in the overlap layer a gets 0.5", 0.02)
	t.check_almost_eq(_claim(gen, 2, 16, 8), 0.5, "and layer b the other 0.5", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 3), 1.0, "where only a acts it keeps 1.0", 0.02)
	t.check_almost_eq(_claim(gen, 2, 16, 3), 0.0, "and b is 0", 0.02)
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "the base layer claims nothing", 0.02)
	var mirror := _mirror(gen, 16, 8)
	t.check_almost_eq(mirror[1], 0.5, "the CPU mirror gives a 0.5", 0.02)
	t.check_almost_eq(mirror[2], 0.5, "and b 0.5", 0.02)
	t.check_almost_eq(mirror[0], 0.0, "and nothing to the base layer", 0.02)

	# Three layers at the same point: 1/3 each.
	var grass3 := _layer("grass")
	var c1 := _layer("c1")
	var c2 := _layer("c2")
	var c3 := _layer("c3")
	var f1 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var f2 := _hard(6.0, 12.0, Vector3(16, 0, 8))
	var f3 := _hard(6.0, 8.0, Vector3(16, 0, 8))
	f1.surface_contributions = [_contrib(c1)]
	f2.surface_contributions = [_contrib(c2)]
	f3.surface_contributions = [_contrib(c3)]
	var three := make_generator(64, 64.0)
	_set_layers(three, [grass3])
	build(three, [f1, f2, f3])
	t.check_eq(three.get_palette().size(), 4, "three contribution-owned layers")
	t.check_almost_eq(_claim(three, 1, 16, 8), 1.0 / 3.0, "three full claims become 1/3 each", 0.02)
	t.check_almost_eq(_claim(three, 2, 16, 8), 1.0 / 3.0, "for the second layer", 0.02)
	t.check_almost_eq(_claim(three, 3, 16, 8), 1.0 / 3.0, "and the third", 0.02)
	t.check_almost_eq(_claim(three, 1, 16, 15), 1.0, "where only the big field acts its claim is 1.0", 0.02)
	t.check_almost_eq(_claim(three, 2, 16, 15), 0.0, "and the smaller ones 0", 0.02)

# =================================================================================================
# X5-17 - contribution-owned vs declared layer
# =================================================================================================

## X5-17 - a contribution-owned layer (appended + `owned`) x a declared layer.
##
## Binding: a layer that is not in `texture_layers` is appended to the palette and its index goes
## into `owned` (plan_builder.gd:121-128); `blend_weights` then REBUILDS an owned layer's weight from
## the modulation channel only (`w[i] = add[i]`, material_builder.gd:89-90) instead of taking its own
## band weight. With a zero-strength claim the difference is visible: the declared twin is normalized
## to 0.5/0.5 (its own band weight counts), the owned layer is 0 and the base layer takes everything.
## Broken shape: treating an owned layer like a declared one would leave it in the normal total and
## hand it 0.5 of every pixel it never claimed - a layer that only exists because a contribution
## points at it would paint half the terrain.
func test_x5_17_contribution_owned_vs_declared_layer() -> void:
	# Declared: rock is in texture_layers, so it is not owned and its band weight counts.
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock, TerrainySurfaceContribution.Mode.REPLACE, 0.0)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, rock])
	build(gen, [field])
	t.check_eq(gen.get_palette().size(), 2, "the palette did not grow")
	t.check_eq((gen.get_state().owned as Array).size(), 0, "a declared layer is not owned")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "the zero-strength claim is 0", 0.02)
	var declared := _mirror(gen, 16, 8)
	t.check_almost_eq(declared[0], 0.5, "declared: both layers count in the normal total", 0.02)
	t.check_almost_eq(declared[1], 0.5, "so the unclaimed layer still gets 0.5", 0.02)

	# Owned: rock is NOT declared, the contribution appends it.
	var grass2 := _layer("grass")
	var rock2 := _layer("rock")
	var field2 := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field2.surface_contributions = [_contrib(rock2, TerrainySurfaceContribution.Mode.REPLACE, 0.0)]
	var owned_gen := make_generator(64, 64.0)
	_set_layers(owned_gen, [grass2])
	build(owned_gen, [field2])
	t.check_eq(owned_gen.get_palette().size(), 2, "the contribution appended its layer")
	t.check_eq(owned_gen.texture_layers.size(), 1, "without touching texture_layers")
	t.check((owned_gen.get_state().owned as Array).has(1), "the appended index is marked owned")
	t.check_almost_eq(_claim(owned_gen, 1, 16, 8), 0.0, "the claim is 0 (strength 0)", 0.02)
	var owned_mirror := _mirror(owned_gen, 16, 8)
	t.check_almost_eq(owned_mirror[1], 0.0, "owned: the layer's weight is its add channel, i.e. 0", 0.02)
	t.check_almost_eq(owned_mirror[0], 1.0, "so the base layer takes the whole pixel", 0.02)
	field2.surface_contributions = [_contrib(rock2, TerrainySurfaceContribution.Mode.ADD, 0.5)]
	owned_gen.rebuild_now()
	t.check_almost_eq(_mirror(owned_gen, 16, 8)[1], 1.0 / 3.0,
		"an ADD contribution is what an owned layer paints with (0.5 against the base's 1.0 -> 0.333)", 0.02)

# =================================================================================================
# X5-18 - ADD / SUPPRESS under an array cap that binds (both plane sizes)
# =================================================================================================

## X5-18 - `mode = ADD` / `SUPPRESS` x `texture_array_size` BELOW `grid.samples`.
##
## Binding: the claim planes are capped at 16 px while the modulation planes are built at
## `grid.samples` = 65 (control_maps.gd:62 vs 147) - two different sizes in one dictionary. The
## regression case that pinned REPLACE
## (`regression_paint::claim_planes_keep_their_world_position_when_the_array_caps_the_grid`) never
## looked at this path, where the value a reader wants is in the OTHER entry.
## Broken shape: a modulation plane built at the capped claim size (16 px) - the shader survives
## because it addresses the array by UV, but every CPU consumer that indexes it by grid sample
## (48, 40) reads out of range or wraps to texel (0, 8), where the ADD/SUPPRESS is 0: the mode
## silently does nothing for the API, the debug views and this suite, while the picture stays right.
func test_x5_18_add_and_suppress_under_the_array_cap() -> void:
	for mode in [TerrainySurfaceContribution.Mode.ADD, TerrainySurfaceContribution.Mode.SUPPRESS]:
		var grass := _layer("grass")
		var rock := _layer("rock")
		var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
		field.surface_contributions = [_contrib(rock, mode, 0.5)]
		var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
		_set_layers(gen, [grass])
		var paint := _paint_layer(gen, 0)
		build(gen, [field])
		_stroke(gen, paint, -24, -24, 3.0)
		var planes := gen.get_weight_planes()
		var tag := "ADD" if mode == TerrainySurfaceContribution.Mode.ADD else "SUPPRESS"
		t.check_eq(int(planes["size"]), 16, "%s: the claim planes are capped at 16 px" % tag)
		t.check_eq((planes["modulation"][1] as Image).get_width(), _grid(gen), "%s: the modulation plane is 65 px" % tag)
		t.check_eq((planes["claims"][1] as Image).get_width(), 16, "%s: and the claim plane 16 px, in one dictionary" % tag)
		var mod := _mod_at(gen, 1, 16, 8)
		if mode == TerrainySurfaceContribution.Mode.ADD:
			t.check_almost_eq(mod.x, 0.5, "ADD: 0.5 in the red channel at the field's centre", 0.02)
			t.check_almost_eq(mod.y, 0.0, "ADD: green stays 0", 0.02)
		else:
			t.check_almost_eq(mod.y, 0.5, "SUPPRESS: 0.5 in the green channel", 0.02)
			t.check_almost_eq(mod.x, 0.0, "SUPPRESS: red stays 0", 0.02)
		t.check_almost_eq(_mod_at(gen, 1, 16, 24).x + _mod_at(gen, 1, 16, 24).y, 0.0,
			"%s: nothing outside the footprint" % tag, 0.02)
		t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "%s: the claim plane for this layer is untouched" % tag, 0.02)
		gen.queue_free()

# =================================================================================================
# X5-19 - TEXTURE paint over a claim
# =================================================================================================

## X5-19 - a claim and a TEXTURE paint on the same surface: which one wins.
##
## Binding: paint is applied AFTER the claims, `b[i] *= 1 - p` for every layer and then `+= p` to the
## painted layer (control_maps.gd:113-142). So a stroke on ANOTHER layer wipes the claim there, and a
## stroke on the CLAIMED layer leaves it at 1 (`1*(1-p) + p`), which is the trap in reverse.
## Broken shape: paint applied before the claims (the claim would come back over the stroke), or
## `+= p` without the `*= 1 - p` (both layers at 1.0, a 2.0 weight sum), or a stroke on the claimed
## layer reading 0.0 because the multiply ran after the add.
func test_x5_19_paint_wins_over_a_claim() -> void:
	for target in [0, 1]:
		var grass := _layer("grass")
		var rock := _layer("rock")
		var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
		field.surface_contributions = [_contrib(rock)]
		var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void: g.texture_array_size = 16)
		_set_layers(gen, [grass, rock])
		var paint := _paint_layer(gen, target)
		build(gen, [field])
		_stroke(gen, paint, -24, -24, 3.0)
		t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "the claim is 1.0 before the stroke (layer target %d)" % target, 0.01)
		_stroke(gen, paint, 16, 8, 6.0)
		var grass_claim := _claim(gen, 0, 16, 8)
		var rock_claim := _claim(gen, 1, 16, 8)
		if target == 0:
			t.check_almost_eq(rock_claim, 0.0, "paint on the base layer wipes the rock claim", 0.02)
			t.check_almost_eq(grass_claim, 1.0, "and gives the painted layer 1.0", 0.02)
			var mirror := _mirror(gen, 16, 8)
			t.check_almost_eq(mirror[0], 1.0, "the CPU mirror: the painted layer owns the pixel", 0.02)
			t.check_almost_eq(mirror[1], 0.0, "and the claimed one does not", 0.02)
		else:
			t.check_almost_eq(rock_claim, 1.0, "paint on the CLAIMED layer leaves the claim at 1 (1*(1-p)+p)", 0.02)
			t.check_almost_eq(grass_claim, 0.0, "and the base layer at 0", 0.02)
			t.check_almost_eq(_mirror(gen, 16, 8)[1], 1.0, "the mirror agrees", 0.02)
		t.check_almost_eq(_claim(gen, 1, 16, 24), 0.0, "outside both the claim and the stroke: 0", 0.02)
		t.check_eq(int(gen.get_weight_planes()["size"]), 16, "the plane stayed at the capped 16 px through both strokes")
		gen.queue_free()

# =================================================================================================
# X5-20 - a contribution on a TerrainHeightmapNode
# =================================================================================================

## X5-20 - a contribution on a `TerrainHeightmapNode` (a FIELD unit with an external source).
##
## Binding: `TerrainHeightmapNode` extends `TerrainFieldNode` and reports `UnitKind.FIELD`, so its
## contributions go through the same `_resolve_contributions` and claim the heightmap's own weight -
## which for a WHOLE_TERRAIN source is 1 everywhere, so the claim covers the whole plane.
## Broken shape: a resolver keyed on the node class (or on the presence of a profile) would drop the
## heightmap's contributions: the palette would stay at 1 and the source texture would never be
## textured, with no warning.
func test_x5_20_contribution_on_a_heightmap_node() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var heightmap := TerrainHeightmapNode.new()
	heightmap.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	heightmap.blend_mode = TerrainTypes.BlendMode.REPLACE
	heightmap.source_texture = ImageTexture.create_from_image(make_ramp_image(Vector2i(16, 16), 10.0))
	heightmap.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [heightmap])
	t.check_eq(heightmap.get_unit_kind(), 0, "a heightmap node is a FIELD unit")
	t.check_eq(gen.get_palette().size(), 2, "its contribution appends a palette layer")
	t.check_almost_eq(_uw(gen, heightmap, 0, 0), 1.0, "its blended weight is 1 (whole terrain)", 0.01)
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "so the claim covers the middle", 0.02)
	t.check_almost_eq(_claim(gen, 1, -30, -30), 1.0, "and the far corner", 0.02)
	t.check_almost_eq(_claim(gen, 1, 0, 0), _uw(gen, heightmap, 0, 0), "claim == unit weight", 0.02)
	var final = gen.get_final_map()
	var mm: Vector2 = final.min_max()
	t.check_almost_eq(mm.x, 0.0, "the heightmap's own ramp starts at 0 m at the origin corner", 0.05)
	t.check(mm.y > 1.0, "and reaches the composed map (max %.1f m)" % mm.y)

# =================================================================================================
# X5-21 - a contribution on a corridor field
# =================================================================================================

## X5-21 - a contribution on a corridor field (`domain_kind = CORRIDOR`, a Path3D route).
##
## Binding: the claim is the field's blended weight, and a corridor's weight is 1 across its width
## and 0 outside it (hard edge here: `domain_falloff = null`), so the claim has to follow the ROUTE,
## not the node's region box - which for a corridor is not even used.
## Broken shape: a claim built from the node's bounds/region (or a corridor whose weight was never
## written into `unit_weights`) would smear the claim over a square around the route instead of a
## 6 m band, and the road would get a 40 m wide texture.
func test_x5_21_contribution_on_a_corridor_field() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var road := _corridor(12.0, 6.0, 0.0)
	road.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [road])
	t.check_eq(gen.get_palette().size(), 2, "the corridor's contribution appends a layer")
	t.check_almost_eq(_uw(gen, road, 0, 0), 1.0, "full weight on the route", 0.01)
	t.check_almost_eq(_uw(gen, road, 0, 20), 0.0, "0 off the route", 0.01)
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "the claim follows the route centre", 0.02)
	t.check_almost_eq(_claim(gen, 1, 19, 0), 1.0, "and runs to the route's end", 0.02)
	t.check_almost_eq(_claim(gen, 1, 0, 5), 1.0, "just inside the 6 m half width", 0.02)
	t.check_almost_eq(_claim(gen, 1, 0, 9), 0.0, "and stops outside it", 0.02)
	t.check_almost_eq(_claim(gen, 1, 0, 20), 0.0, "nothing 20 m off the route", 0.02)
	t.check_almost_eq(gen.get_final_map().get_at(32, 32), 6.0, "the corridor raised the route", 0.05)

# =================================================================================================
# X5-22 - the paint index does not follow an insert
# =================================================================================================

## X5-22 - `texture_layers` insert x `TerrainPaintLayer.texture_layer_index`.
##
## Binding: paint layers address the palette by INDEX (`texture_layer_index`, paint_layer.gd:63-67 and
## the snapshot's `"texture_layer"`), while contributions resolve by resource identity. Inserting a
## layer at 0 therefore moves every paint layer's target one layer down: the claim follows its layer
## (X5-11), the paint does not.
## Broken shape (the one measured): after inserting "sand" at 0, the stroke that was painted for
## "rock" (index 1 before, index 2 after) still writes layer 1, i.e. "grass" - the stroke's texture
## jumps to the neighbouring layer and rock's claim is multiplied by (1-p) to 0.
## Verdict: GAP - nothing re-indexes or warns.
func test_x5_22_paint_index_does_not_follow_a_palette_insert() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, rock])
	var paint := _paint_layer(gen, 1)
	build(gen, [field])
	_stroke(gen, paint, -24, -24, 3.0)
	_stroke(gen, paint, 16, 8, 6.0)
	t.check_eq(paint.texture_layer_index, 1, "the paint layer was authored for palette index 1 (rock)")
	t.check(paint.texture_layer == rock, "and it follows the layer resource, not the slot")
	t.check_eq(paint.resolved_texture_index(), 1, "which is slot 1 in this palette")
	t.check_eq(_names(gen), ["grass", "rock"], "the palette before the insert")
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "the stroke multiplied grass' claim by (1-p), and it had 0", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and rock (index 1) holds the stroke", 0.02)

	var sand := _layer("sand")
	_set_layers(gen, [sand, grass, rock])
	gen.rebuild_now()
	t.check_eq(_names(gen), ["sand", "grass", "rock"], "sand is inserted at index 0")
	t.check_eq(paint.texture_layer_index, 1, "the authored index is left alone as the fallback")
	t.check_eq(paint.resolved_texture_index(), 2, "but the binding resolves to rock's new slot, 2")
	t.check_almost_eq(_claim(gen, 2, 16, 8), 1.0, "so the stroke still surfaces on rock (index 2)", 0.02)
	t.check_almost_eq(_claim(gen, 1, 16, 8), 0.0, "grass (index 1) did not inherit it", 0.02)
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "sand never had it", 0.02)

	# Reordering the palette the other way moves the slot back; the stroke follows the layer.
	_set_layers(gen, [grass, rock])
	gen.rebuild_now()
	t.check_eq(paint.resolved_texture_index(), 1, "removing sand puts rock back at slot 1")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the stroke follows it there", 0.02)
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "still nothing on grass", 0.02)

# =================================================================================================
# X5-23 - enabled = false is dropped silently (by design)
# =================================================================================================

## X5-23 - `TerrainySurfaceContribution.enabled = false` x the palette.
##
## Binding: `is_active()` is `enabled and texture_layer != null` (surface_contribution.gd:58-59) and
## `_resolve_contributions` skips an inactive contribution before it can append its layer, so
## disabling one SHRINKS the palette again - the layer it owned disappears, the claim planes go with
## it, and nothing warns (the same as `enabled` on every other node: a user choice, not a mistake).
## Broken shape: an inactive contribution still appended (palette 2, one empty slice that keeps the
## shader's LayerCount at 3), or one that kept its claim while its layer vanished (index out of the
## claim array).
func test_x5_23_a_disabled_contribution_is_dropped() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	var c := _contrib(rock)
	c.enabled = false
	field.surface_contributions = [c]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [field])
	t.check(not c.is_active(), "an enabled=false contribution is inactive")
	t.check_eq(gen.get_palette().size(), 1, "its owned layer is not in the palette")
	t.check_eq((gen.get_weight_planes()["claims"] as Array).size(), 1, "nor in the claim planes")
	t.check(not gen.get_weight_planes()["has_claims"], "has_claims is false")
	t.check_almost_eq(gen.get_final_map().get_at(48, 40), 6.0, "the field itself still raised the terrain", 0.05)
	c.enabled = true
	gen.rebuild_now()
	t.check_eq(gen.get_palette().size(), 2, "re-enabling appends the layer again")
	t.check_almost_eq(_claim(gen, 1, 16, 8), 1.0, "and the claim comes back", 0.01)
	t.check(gen.get_weight_planes()["has_claims"], "has_claims follows")

# =================================================================================================
# X5-24 - texture_layer = null is dropped silently (GAP)
# =================================================================================================

## X5-24 - `TerrainySurfaceContribution.texture_layer = null` x the palette.
##
## Binding: a contribution with no target layer is still dropped (there is nothing to write to), but
## unlike `enabled = false` it is almost certainly a half-finished configuration - visible in the
## inspector, enabled, with a mode and a strength - so the resolve path names it: the scan records
## the node, the missing member and what it saw (mode, strength) and counts it. The two reasons are
## told apart instead of both vanishing behind `is_active()`.
## Broken shape: a contribution that resolves without a layer would index `palette.find(null)` = -1
## and write to slice -1 (the last layer) - i.e. a stale target layer would quietly repaint; or the
## drop stays silent and the node is dead configuration nobody can see.
func test_x5_24_a_contribution_without_a_layer() -> void:
	var grass := _layer("grass")
	var field := _hard(6.0, 16.0, Vector3(16, 0, 8))
	field.name = "Hill"
	var c := _contrib(grass)
	c.texture_layer = null
	field.surface_contributions = [c]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [field])
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_contribution_no_layer", 0)), 1,
		"the half-configured contribution is counted once per build (IX25)")
	t.check(c.texture_layer == null, "the contribution has no target layer")
	t.check_eq(c.enabled, true, "and is enabled")
	t.check(not c.is_active(), "so it is inactive")
	t.check_eq(gen.get_palette().size(), 1, "the palette is unchanged")
	t.check(not gen.get_weight_planes()["has_claims"], "no claim exists")
	t.check_almost_eq(_claim(gen, 0, 16, 8), 0.0, "and the last slice was not written", 0.02)
	t.check_almost_eq(gen.get_final_map().get_at(48, 40), 6.0, "the field still raised the terrain", 0.05)
	# The diagnostic is on the plan, naming the node and the member it is missing.
	var plan = PlanBuilder.build(gen, gen.composition_context(gen.get_grid(), [], []))
	var hit := ""
	for note in plan.notes:
		if note.contains("'Hill'") and note.contains("texture_layer"):
			hit = note
	t.check(hit != "", "the drop names the node and the missing member: %s" % str(plan.notes))
	t.check(hit.contains("REPLACE") and hit.contains("1.00"),
		"and what it saw (mode, strength), so the author can decide: %s" % hit)
	# A contribution that is switched OFF is a choice, not a mistake: nothing to report.
	c.enabled = false
	field.surface_contributions = [_contrib(grass), c]
	gen.rebuild_now()
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_contribution_no_layer", 0)), 0,
		"a disabled contribution without a layer is dropped silently: that is a user choice")

# =================================================================================================
# X5-25 - a group contribution claims the weight the composite spent (capability, IX23)
# =================================================================================================

## X5-25 (capability, IX23) - a group-owned contribution x the group's composed height.
##
## Binding: the claim of a group-owned contribution is built from the map the composer recorded for
## the GROUP (`unit_weights[group_id]`: its coverage, multiplied by its own mask and carrying the
## enclosing factor in `WEIGHT_SCALE_META`) - the same source a field's claim reads
## (control_maps.gd:100-112, F1/F2). Measured against the composed height at the same sample: a
## group that raised 10 m claims 1, the same group under a strength-0.5 mask raises 5 m and claims
## 0.5. A constant would read 1 for both.
func test_x5_25_a_group_contribution_claims_the_weight_the_composite_spent() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var group := TerrainFieldGroup.new()
	group.name = "Group"
	group.add_child(_hard(10.0, 32.0, Vector3.ZERO))
	group.surface_contributions = [_contrib(rock)]
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [group])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "the group raised the terrain 10 m")
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "the group's contribution claims its weight (1) there", 0.02)
	t.check_almost_eq(_claim(gen, 1, 20, 20), 0.0, "and claims nothing where the group composed nothing", 0.02)
	# Half the group's weight through its own mask: the claim follows the height, sample by sample.
	var mask := TerrainMaskRegion.new()
	mask.shape = TerrainTypes.RegionShape.RECTANGLE
	mask.size = Vector2(64, 64)
	mask.falloff = null
	mask.strength = 0.5
	group.mask = mask
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 5.0, "the group's own mask at strength 0.5 halves its height")
	t.check_almost_eq(_claim(gen, 1, 0, 0), 0.5, "so the claim reads half, not the constant 1", 0.02)
	for probe in [Vector2(0, 0), Vector2(8, 8), Vector2(-12, 4)]:
		var h := _h(gen, probe.x, probe.y)
		var claim := _claim(gen, 1, probe.x, probe.y)
		t.check(h > 0.0, "the group raised the terrain at %s" % str(probe))
		t.check_almost_eq(claim, h / 10.0,
			"claim == composed height / profile height at %s (claim %.3f, height %.3f)" % [str(probe), claim, h], 0.03)
	# The contribution's own strength still scales it, like a field's.
	group.surface_contributions = [_contrib(rock, TerrainySurfaceContribution.Mode.REPLACE, 0.5)]
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 5.0, "the contribution's strength does not change the height")
	t.check_almost_eq(_claim(gen, 1, 0, 0), 0.25, "but halves the claim on top of the group's weight", 0.02)

