extends "res://addons/terrainy/tests/framework/test_case.gd"

## X4 — interaction sweep: paint x surface x bundle.
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x4.md (rows X4-01..X4-15) plus the rows the card
## body names on top of it (the five paint kinds in one scene, the REPLACE field under an absolute
## stroke, the array cap below the grid, the paint-mask gate at the real height/slope, two competing
## claims, the bundle across a size change, a stroke during a rebuild, undo/redo of a stroke and a
## stroke across a chunk border followed by a LOD change) = X4-16..X4-24.
##
## Every case puts BOTH members in the same scene and asserts an OBSERVABLE effect: a composed height
## read from the final map at a grid SAMPLE (`get_final_map().get_at()`, never `get_height_at()`,
## which is bilinear), a claim-plane texel addressed by hand from a world position, the layer's own
## data image, a bundle record, a revision or the chunk meshes. Nothing is "set A, assert A".
##
## Two size knobs decide which code path a paint row takes, and both are easy to make *silently*
## equal to each other, so every case states its numbers:
##   - `paint_layer_grid` clamps to 64..8192 and is the width of a layer's own data image (paint px =
##     terrain_size / paint_layer_grid); it is set BEFORE the layer allocates, and a change after
##     that only reallocates through the resample answer (`_ensure_data()` early-returns while the
##     format matches).
##   - `texture_array_size` has no setter clamp (`@export_range` is editor advice only) and only
##     takes effect on the CLAIM PLANES: `ControlMaps.plane_size_for` returns
##     `min(array_size, grid.samples)` once a TEXTURE layer holds paint, and the plane flips from
##     composition-grid coordinates to paint-canvas coordinates only when that number equals
##     `paint_layer_grid` (`on_paint_grid := size == paint_grid`, control_maps.gd:85). The default
##     2048 array over a 64 m / 64-cell fixture caps at 65 samples and never equals a 64 px canvas.
##
## The heights are generator-local meters. `make_generator()` gives 64 cells over 64 m (1 m cells,
## origin -32,-32, 65 samples per side, paint grid 128 -> 0.5 m paint pixels) and every case stays
## inside the 256-cell budget; where a case needs a different cell (0.5 m) it says so.

const PaintStamper = preload("res://addons/terrainy/gen/paint/paint_stamper.gd")
const ControlMaps = preload("res://addons/terrainy/gen/build/control_maps.gd")
const PaintStage = preload("res://addons/terrainy/gen/paint/paint_stage.gd")

# =================================================================================================
# fixtures
# =================================================================================================

func _texture_layer(layer_name: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = layer_name
	return l

## WHOLE_TERRAIN field: a constant composed height over the grid.
func _whole(height: float, mode: int = TerrainTypes.BlendMode.ADD) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	f.blend_mode = mode
	return f

## Hard-edged RECTANGLE field (no falloff): exactly `height` inside, the base outside.
func _hard(height: float, size: float, pos: Vector3 = Vector3.ZERO,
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

## The same box with a linear falloff: `height * (1 - max(|x|,|z|) / (size/2))`, i.e. a pyramid with a
## constant 2*height/size slope on its flanks and a flat apex.
func _ramp(height: float, size: float, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := _hard(height, size, pos)
	var c := Curve.new()
	c.add_point(Vector2(0.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1.0, 1.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	f.domain_falloff = c
	return f

func _contribution(layer: TerrainyTextureLayer) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = TerrainySurfaceContribution.Mode.REPLACE
	return c

## A paint layer added before the generator enters the tree (so its data allocates at the fixture's
## paint grid).
func _add_paint(gen: TerrainGenerator, kind: int, layer_name: String) -> TerrainPaintLayer:
	var layer := TerrainPaintLayer.new()
	layer.name = layer_name
	layer.kind = kind
	gen.add_child(layer)
	return layer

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

func _plane_size(gen: TerrainGenerator) -> int:
	var planes := gen.get_weight_planes()
	if planes.is_empty() or (planes["claims"] as Array).is_empty():
		return -1
	return (planes["claims"][0] as Image).get_width()

func _plane_texel(gen: TerrainGenerator, index: int, px: int, py: int) -> float:
	var img: Image = gen.get_weight_planes()["claims"][index]
	return img.get_pixel(clampi(px, 0, img.get_width() - 1), clampi(py, 0, img.get_height() - 1)).r

## Plane texel that covers a world XZ, PAINT-CANVAS convention: a plane built on the paint grid is
## addressed by pixel CENTRES, so texel i covers world `origin + i * px` .. `+ px`.
func _paint_texel_of(gen: TerrainGenerator, plane_size: int, x: float, z: float) -> Vector2i:
	var w := gen.get_terrain_world_rect()
	var px := w.size.x / float(plane_size)
	return Vector2i(int(floor((x - w.position.x) / px)), int(floor((z - w.position.y) / px)))

## Plane texel that covers a world XZ, COMPOSITION-GRID convention: the plane pixel index IS the grid
## sample index (no half-cell offset).
func _grid_texel_of(gen: TerrainGenerator, x: float, z: float) -> Vector2i:
	var w := gen.get_terrain_world_rect()
	var grid = gen.get_grid()
	return Vector2i(int(round((x - w.position.x) / grid.cell)), int(round((z - w.position.y) / grid.cell)))

## World XZ of paint-canvas texel (px, py)'s sample point.
func _paint_texel_world(gen: TerrainGenerator, plane_size: int, px: int, py: int) -> Vector2:
	var w := gen.get_terrain_world_rect()
	var s := w.size.x / float(plane_size)
	return w.position + Vector2(px + 0.5, py + 0.5) * s

## World XZ of composition-grid sample (px, py).
func _grid_sample_world(gen: TerrainGenerator, px: int, py: int) -> Vector2:
	var grid = gen.get_grid()
	return grid.world_of(px, py)

## First plane texel along +X (at plane row [param py]) whose value exceeds [param threshold].
func _first_texel_above(gen: TerrainGenerator, index: int, py: int, threshold: float) -> int:
	var size := _plane_size(gen)
	for px in size:
		if _plane_texel(gen, index, px, py) > threshold:
			return px
	return -1

## Slope in degrees from the composed map, with the SAME central difference the claim gate uses
## (control_maps.gd:228-237): one cell, clamped at the map border.
func _gate_slope(gen: TerrainGenerator, x: float, z: float) -> float:
	var grid = gen.get_grid()
	var map = gen.get_final_map()
	var g: Vector2 = grid.sample_of(Vector2(x, z))
	var gx := clampi(int(round(g.x)), 0, grid.samples - 1)
	var gy := clampi(int(round(g.y)), 0, grid.samples - 1)
	var inv := 1.0 / (2.0 * maxf(grid.cell, 0.0001))
	var dx: float = (map.get_at(mini(gx + 1, grid.samples - 1), gy) - map.get_at(maxi(gx - 1, 0), gy)) * inv
	var dz: float = (map.get_at(gx, mini(gy + 1, grid.samples - 1)) - map.get_at(gx, maxi(gy - 1, 0))) * inv
	return rad_to_deg(atan(sqrt(dx * dx + dz * dz)))

func _layer_max(layer: TerrainPaintLayer) -> float:
	var mx := 0.0
	for v in layer.get_float_data():
		mx = maxf(mx, absf(v))
	return mx

## Max |value| of a single float channel at one paint pixel.
func _layer_px(layer: TerrainPaintLayer, px: int, py: int, channel: int = 0) -> float:
	var g := layer.grid_size()
	var channels := layer.get_float_channels()
	return (channels[channel] as PackedFloat32Array)[py * g + px]

## Paint pixel of a world XZ (pixel CENTRES, paint_stamper.gd:135-141).
func _paint_px_of(gen: TerrainGenerator, layer: TerrainPaintLayer, x: float, z: float) -> Vector2i:
	var w := gen.get_terrain_world_rect()
	var px := w.size.x / float(layer.grid_size())
	return Vector2i(int(floor((x - w.position.x) / px)), int(floor((z - w.position.y) / px)))

func _rm(path: String) -> void:
	var abs := ProjectSettings.globalize_path(path)
	if FileAccess.file_exists(abs):
		DirAccess.remove_absolute(abs)

# =================================================================================================
# X4-01 — paint_layer_grid x an existing layer's data width
# =================================================================================================

## X4-01 — `terrain_generator.paint_layer_grid` x `layer.grid_size()` (the data image's width).
##
## Binding: make_generator's 128 px canvas, one stroke, then `paint_layer_grid = 256` while a
## `paint_resample_requested` listener is connected (the editor's prompt). `_ensure_data()`
## early-returns as long as the FORMAT still matches, so the data keeps its 128 px width and
## `grid_size()` reports 128 while the export reads 256; the two only meet again through
## `resample_pending_paint_layers()`.
## Broken shape: if the paint stage scaled by `paint_layer_grid` instead of the layer's own width,
## the stroke painted at world (8, 8) would be drawn at half that distance (4, 4) and half its
## radius the moment the export moved, before anyone answered the prompt.
func test_x4_01_paint_layer_grid_vs_the_layer_data_width() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.paint_layer_grid = 128)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	var painted := _h(gen, 8, 8)
	t.check_almost_eq(painted, 2.0, "the stroke landed at 2 m", 0.1)

	var requests: Array = []
	gen.paint_resample_requested.connect(func(old_size: float, new_size: float, old_grid: int, new_grid: int) -> void:
		requests.append([old_size, new_size, old_grid, new_grid]))
	gen.paint_layer_grid = 256

	t.check_eq(gen.paint_layer_grid, 256, "the export moved to 256")
	t.check_eq(layer.grid_size(), 128, "the data image kept its 128 px width (format unchanged)")
	t.check_eq(layer.get_data().get_width(), 128, "and the image itself is still 128 px")
	t.check_eq(requests.size(), 1, "the change asked for a resample once")
	t.check(layer.grid_size() != gen.paint_layer_grid, "grid_size() and paint_layer_grid disagree until the answer")

	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 8, 8), painted, "the paint stage scaled by the LAYER's width, so the stroke is still at 8, 8", 0.05)
	t.check_almost_eq(_h(gen, 16, 8), 0.0, "and did not stretch to twice its distance", 0.05)

	gen.resample_pending_paint_layers()
	t.check_eq(layer.grid_size(), 256, "answering the prompt reallocated the canvas to the requested grid")
	t.check_almost_eq(_h(gen, 8, 8), painted, "the stroke keeps its world centre through the resample", 0.15)

# =================================================================================================
# X4-02 — terrain_size change x PaintStage.scale
# =================================================================================================

## X4-02 — `terrain_size` change with painted data x `PaintStage.scale = grid / world.size.x`.
##
## Binding: an 8 m stroke on a 64 m terrain, then `terrain_size = 128` with NO resample listener
## (the tool/headless answer: `_on_sizing_changed` resamples on the spot) and, in a twin, WITH a
## listener and `cancel_paint_resample()` (the editor's Cancel).
## Broken shape: without the resample the same pixel index covers twice the world, so the stroke
## would surface at (16.5, 16.5) instead of (8, 8) - and the Cancel path has to roll back BOTH the
## size and the grid or the doubled size stays with the old pixels.
func test_x4_02_terrain_size_change_vs_the_paint_stage_scale() -> void:
	var gen := make_generator(64, 64.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	var painted := _h(gen, 8, 8)
	t.check_almost_eq(painted, 2.0, "painted before the resize", 0.1)

	gen.terrain_size = 128.0
	gen.rebuild_now()
	t.check_almost_eq(gen.terrain_size, 128.0, "the size changed")
	t.check_eq(layer.grid_size(), 128, "the canvas keeps its grid; only the world per pixel grows")
	t.check_almost_eq(_h(gen, 8, 8), painted, "the stroke stays at its world position through the resample", 0.15)
	t.check_almost_eq(_h(gen, 60, 60), 0.0, "the ground the resize added is clean", 0.01)

	# The editor path: the prompt is open, nothing is resampled yet.
	var twin := make_generator(64, 64.0)
	var tl := _add_paint(twin, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(twin)
	twin.paint_stamps(tl, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	var tpainted := _h(twin, 8, 8)
	var requests: Array = []
	twin.paint_resample_requested.connect(func(old_size: float, new_size: float, old_grid: int, new_grid: int) -> void:
		requests.append([old_size, new_size, old_grid, new_grid]))
	twin.terrain_size = 128.0
	t.check_eq(requests.size(), 1, "the resize asked before touching the pixels")
	t.check_eq(requests[0], [64.0, 128.0, 128, 128], "with the sizing pair the prompt needs")
	twin.rebuild_now()
	t.check_almost_eq(_h(twin, 16, 16), tpainted, "while the prompt is open the same pixels cover twice the world (16, 16)", 0.2)
	t.check_almost_eq(_h(twin, 8, 8), 0.0, "and the old centre is empty - the reason the prompt exists", 0.05)

	twin.cancel_paint_resample()
	twin.rebuild_now()
	t.check_almost_eq(twin.terrain_size, 64.0, "Cancel restores the size")
	t.check_eq(twin.get_paint_layers()[0].grid_size(), 128, "and the grid")
	t.check_almost_eq(_h(twin, 8, 8), tpainted, "so the stroke is back where it was painted", 0.1)
	t.check_almost_eq(_h(twin, 16, 16), 0.0, "and not at the stretched position", 0.05)

# =================================================================================================
# X4-03 — paint_layer_grid x texture_array_size (which plane convention runs)
# =================================================================================================

## X4-03 — `paint_layer_grid` x `texture_array_size`: the claim plane's coordinate convention.
##
## Binding: 64 cells over 64 m (1 m cells, 65 samples), paint grid 64 (1 m paint pixels), a TEXTURE
## stroke somewhere else so `plane_size_for` returns the array cap, a hard 20 m claim box at
## x = 12 (edges at x = 2 and x = 22). `texture_array_size = 64` makes `min(array, samples)` = 64 =
## paint grid -> `on_paint_grid` (pixel centres); `texture_array_size = 128` makes it 65 = samples ->
## composition-grid coordinates (no half-cell offset). The two are pairwise distinct numbers on
## purpose: 64 = paint grid, 65 = samples, 128 = the array.
## Broken shape: a plane built on the paint canvas but read with the grid mapping is half a texel
## off - texel 34 carries 0.5 (a half blend at world 2.5) instead of 0.0 (exactly outside the box at
## world 2.0), so the edge the shader draws sits 0.5 m from the edge the height pass used.
func test_x4_03_paint_layer_grid_vs_texture_array_size_plane_convention() -> void:
	var grass := _texture_layer("grass")
	var rock := _texture_layer("rock")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.texture_layers = [grass, rock]
		g.paint_layer_grid = 64
		g.texture_array_size = 64)
	var claim_field := _hard(2.0, 20.0, Vector3(12, 0, 7))
	_claim_with(claim_field, grass)
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 1
	build(gen, [claim_field])
	# Far from the claim box, so the stroke's own claim cannot contaminate the probes.
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(-28, 0, 28), 3.0, 1.0)])

	var size_paint := _plane_size(gen)
	t.check_eq(size_paint, 64, "array 64 caps the 65-sample grid at 64 = the paint grid (on_paint_grid)")
	t.check_eq(gen.get_grid().samples, 65, "65 samples per side")
	var row_a := _paint_texel_of(gen, size_paint, 12.0, 7.0).y
	t.check_almost_eq(_plane_texel(gen, 0, 34, row_a), 0.5,
		"paint convention: texel 34 samples world 2.5, half inside the box", 0.03)
	var first_a := _first_texel_above(gen, 0, row_a, 0.99)
	t.check_eq(first_a, 35, "first full claim at texel 35")
	var world_a := _paint_texel_world(gen, size_paint, first_a, row_a)
	t.check_almost_eq(world_a.x, 3.5, "which sits at world 3.5 in paint-canvas coordinates", 0.001)
	t.check_eq(_paint_texel_of(gen, size_paint, 2.4, 7.0).x, 34, "a probe at world 2.4 reads texel 34")

	gen.texture_array_size = 128
	gen.rebuild_now()
	var size_grid := _plane_size(gen)
	t.check_eq(size_grid, 65, "array 128 caps at the 65-sample grid, not at the paint grid")
	t.check(size_grid != 64, "so the plane no longer equals paint_layer_grid and the branch flips")
	t.check_almost_eq(_plane_texel(gen, 0, 34, row_a), 0.0,
		"grid convention: texel 34 IS sample 34, world 2.0 - exactly outside the box", 0.01)
	var first_b := _first_texel_above(gen, 0, row_a, 0.99)
	t.check_eq(first_b, 35, "first full claim is still texel 35")
	var world_b := _grid_sample_world(gen, first_b, row_a)
	t.check_almost_eq(world_b.x, 3.0, "but it sits at world 3.0 - half a texel from the paint convention", 0.001)
	t.check_eq(_grid_texel_of(gen, 2.4, 7.0).x, 34, "the same probe at world 2.4 still reads texel 34, now 0.0")
	t.check(absf(world_a.x - world_b.x) > 0.49, "the two conventions place the claim edge 0.5 m apart")

	# The paint itself survives both plane geometries at its own world position.
	var p := _grid_texel_of(gen, -28.0, 28.0)
	t.check_almost_eq(_plane_texel(gen, 1, p.x, p.y), 1.0, "the texture stroke claims layer 1 at its world position", 0.05)

## Helper: make [param field] claim [param layer] through a REPLACE surface contribution.
func _claim_with(field: TerrainFieldNode, layer: TerrainyTextureLayer) -> void:
	var typed: Array[TerrainySurfaceContribution] = [_contribution(layer)]
	field.surface_contributions = typed

# =================================================================================================
# X4-04 — opacity x the HEIGHT_ABSOLUTE coverage channel
# =================================================================================================

## X4-04 — `TerrainPaintLayer.opacity` x the HEIGHT_ABSOLUTE coverage channel.
##
## Binding: one absolute layer, one FLATTEN stamp pinning 10 m, on a 4 m base (whole-terrain field
## so the lerp endpoints differ). Config A: opacity 0.5 with a full-strength stamp (coverage 1.0).
## Config B: opacity 1.0 with strength 0.5 (coverage 0.5). The composed height is
## `lerp(surface, pinned, coverage * opacity)`, so both land on 7.0 while the stored data differ.
## Broken shape: if the stage used opacity OR coverage alone instead of the product, A would read
## 10.0 and B 7.0 (or A 7.0 and B 10.0) - the two would be distinguishable in the height, and a
## half-covered pin would either vanish or fully pin.
func test_x4_04_opacity_vs_the_absolute_coverage_channel() -> void:
	var a := _absolute_pin(0.5, 1.0)
	var b := _absolute_pin(1.0, 0.5)
	var gen_a: TerrainGenerator = a[0]
	var gen_b: TerrainGenerator = b[0]
	var lay_a: TerrainPaintLayer = a[1]
	var lay_b: TerrainPaintLayer = b[1]
	t.check_almost_eq(_h(gen_a, 0, 0), 7.0, "opacity 0.5 with coverage 1.0 lands half way (7 m)", 0.05)
	t.check_almost_eq(_h(gen_b, 0, 0), 7.0, "opacity 1.0 with coverage 0.5 lands at the same 7 m", 0.05)
	var px := _paint_px_of(gen_a, lay_a, 0, 0)
	t.check_almost_eq(_layer_px(lay_a, px.x, px.y, 1), 1.0, "A stores full coverage", 0.01)
	t.check_almost_eq(_layer_px(lay_b, px.x, px.y, 1), 0.5, "B stores half coverage", 0.02)
	t.check_almost_eq(_layer_px(lay_a, px.x, px.y, 0), 10.0, "A pins 10 m", 0.01)
	t.check_almost_eq(_layer_px(lay_b, px.x, px.y, 0), 10.0, "B pins the same 10 m", 0.01)
	# The third combination proves it is a product, not a sum: 0.25 * 1.0 = 0.25 of the way.
	var c := _absolute_pin(0.25, 1.0)
	t.check_almost_eq(_h(c[0], 0, 0), 5.5, "opacity 0.25 with full coverage is a quarter of the way (5.5 m)", 0.05)

## [gen, layer]: absolute layer pinning 10 m over a 4 m base, with [param opacity] and a
## full-flat FLATTEN stamp of [param strength] (=> coverage = strength).
func _absolute_pin(opacity: float, strength: float) -> Array:
	var gen := make_generator(64, 64.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE, "Abs")
	layer.opacity = opacity
	build(gen, [_whole(4.0)])
	var s := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3.ZERO, 6.0, strength)
	s.value = 10.0
	gen.paint_stamps(layer, [s])
	return [gen, layer]

# =================================================================================================
# X4-05 — invert_mask x mask = null
# =================================================================================================

## X4-05 — `TerrainPaintLayer.invert_mask = true` x `mask = null`.
##
## Binding: one HEIGHT_DELTA stroke, flipped twice. `make_snapshot` only touches
## `mask_snap.invert` inside `if mask:` (paint_layer.gd:319-327), so with no mask the flag is inert;
## with a 4 m hard rect mask it flips which half of the stroke survives.
## Broken shape: a snapshot that inverted unconditionally would turn a maskless stroke into
## "1 - weights" (no mask -> zero weights -> nothing applied anywhere), i.e. the flag would silently
## delete the layer.
func test_x4_05_invert_mask_without_a_mask_is_inert() -> void:
	var gen := make_generator(64, 64.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	var plain := _h(gen, 0, 0)
	t.check_almost_eq(plain, 2.0, "painted", 0.1)
	layer.invert_mask = true
	gen.rebuild_now()
	t.check_eq(layer.invert_mask, true, "the flag is on")
	t.check_almost_eq(_h(gen, 0, 0), plain, "with no mask the flag changes nothing", 0.001)
	t.check_almost_eq(_h(gen, 4, 0), 2.0, "and nothing anywhere else on the stroke", 0.001)

	# With a mask the same flag is very much alive: 4 m box, stroke centred in it.
	var m := TerrainMaskRegion.new()
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	m.size = Vector2(4, 4)
	m.offset = Vector2.ZERO
	m.falloff = null
	layer.mask = m
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "inverted (still on) the mask now hides the centre", 0.05)
	t.check_almost_eq(_h(gen, 4, 0), 2.0, "and lets the stroke through outside the box", 0.1)
	layer.invert_mask = false
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "without the flag the box keeps the centre", 0.05)
	t.check_almost_eq(_h(gen, 4, 0), 0.0, "and hides the rim", 0.05)

# =================================================================================================
# X4-06 — TerrainMaskPaint.layer_name x the layer it should resolve
# =================================================================================================

## X4-06 — `TerrainMaskPaint.layer_name` (empty or stale) x the MASK paint layer.
##
## Binding: a painted MASK layer called "Meadow" gating a 3 m field, addressed three ways: the
## default `layer_name = ""`, a stale name, the real name. `PaintController.find` matches name or
## uid only, so the first two resolve to null, `make_snapshot` leaves `texture_data` empty and
## `_paint_at` returns 0 for every sample - the field is silently dead.
## Broken shape: an implementation that fell back to "the first MASK layer" would gate the field
## with the empty/stale names too, and the two broken cases would read 3 m instead of 0 m.
func test_x4_06_mask_paint_layer_name_empty_or_stale_is_dead() -> void:
	var gen := make_generator(64, 64.0)
	var mask_layer := _add_paint(gen, TerrainPaintLayer.PaintKind.MASK, "Meadow")
	var m := TerrainMaskPaint.new()
	var f := _whole(3.0)
	f.mask = m
	build(gen, [f])
	gen.paint_stamps(mask_layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3.ZERO, 8.0, 1.0)])
	gen.rebuild_now()
	t.check_eq(m.layer_name, "", "the default is an empty name")
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "empty layer_name: the mask is dead and the field contributes nothing", 0.001)

	m.layer_name = "NoSuchLayer"
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "a stale name is just as dead", 0.001)
	t.check(mask_layer.has_data(), "even though the layer it meant is painted")

	m.layer_name = "Meadow"
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 3.0, "the real name resolves and the field acts where painted", 0.05)
	t.check_almost_eq(_h(gen, 20, 0), 0.0, "and nowhere else", 0.01)

	m.layer_name = mask_layer.layer_uid
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 3.0, "the uid resolves too", 0.05)

# =================================================================================================
# X4-07 — TerrainMaskPaint x paint_layer_grid / the layer's data width
# =================================================================================================

## X4-07 — `TerrainMaskPaint` x `paint_layer_grid` vs the layer's data width.
##
## Binding: a painted MASK at world (10, 10) on a 64 m terrain, then `terrain_size = 128` with a
## `paint_resample_requested` listener attached, so the export/rect move while the data keeps its
## 128 px width (0.5 m paint pixels). `make_snapshot` takes `paint_grid` from `layer.grid_size()`
## and `paint_origin/paint_size` from the generator rect, i.e. it always describes the SAME image,
## so the mask and `layer.sample_world()` must agree in all three states - they just both describe
## the pre-resize data through the post-resize rect.
## Broken shape: a snapshot that took `paint_grid` from the export would sample 128 px of data as
## if it were 256 and report the mask at twice the distance; a snapshot that mixed export grid with
## data width would put the painted texel at a different sample than `layer.sample_world()`.
func test_x4_07_mask_paint_vs_the_data_width_while_a_resample_is_pending() -> void:
	var gen := make_generator(64, 64.0)
	var mask_layer := _add_paint(gen, TerrainPaintLayer.PaintKind.MASK, "Meadow")
	var m := TerrainMaskPaint.new()
	m.layer_name = "Meadow"
	var f := _whole(4.0)
	f.mask = m
	build(gen, [f])
	gen.paint_stamps(mask_layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3(10, 0, 10), 3.0, 1.0)])
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 10, 10), 4.0, "the mask gates the field at the painted pixel", 0.05)
	t.check_almost_eq(_h(gen, -10, -10), 0.0, "and not 20 m away", 0.001)

	gen.paint_resample_requested.connect(func(_o: float, _n: float, _og: int, _ng: int) -> void: pass)
	gen.terrain_size = 128.0
	gen.rebuild_now()
	t.check_eq(mask_layer.grid_size(), 128, "the data still has 128 px while the prompt is open")
	t.check_eq(gen.paint_layer_grid, 128, "and the export never moved (only terrain_size did)")
	var mask_at_paint := _h(gen, 10, 10) / 4.0
	var layer_at_paint := mask_layer.sample_world(Vector2(10, 10))
	t.check_almost_eq(mask_at_paint, layer_at_paint, "mask weight == layer.sample_world() at the old painted XZ", 0.06)
	t.check_almost_eq(_h(gen, 10, 10), 0.0, "both describe the stretched image: (10, 10) is no longer painted", 0.05)
	# The painted texel now surfaces at world (20.5, 20.5): data px 84 under a 1 m rect from -64.
	t.check_almost_eq(_h(gen, 20.5, 20.5), 4.0, "and the stroke appears at twice its distance while pending", 0.15)
	t.check_almost_eq(mask_layer.sample_world(Vector2(20.5, 20.5)),
		_h(gen, 20.5, 20.5) / 4.0, "the two mappings agree there as well", 0.06)

	gen.resample_pending_paint_layers()
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 10, 10), 4.0, "after the resample the mask is back at the world pixel", 0.1)
	t.check_almost_eq(_h(gen, 20.5, 20.5), 0.0, "and no longer at the stretched one", 0.05)
	t.check_almost_eq(mask_layer.sample_world(Vector2(10, 10)), 1.0, "the layer and the mask still agree", 0.06)

# =================================================================================================
# X4-08 — smooth_radius x cell_size (local repaint vs full rebuild)
# =================================================================================================

## X4-08 — `TerrainPaintLayer.smooth_radius` x `cell_size`.
##
## Binding: a SMOOTH layer (radius 3 m = 3 cells) over a 12 m pyramid apex with noise relief, one
## stroke, then `notify_paint_rect_changed` repaints a REGION whose margin is
## `ceil(radius/cell)*2+1` samples (paint_stage.gd:15-20) while `work.blurred` rounds radius/cell to
## an integer kernel. Same scene, two paths: the stroke's local repaint and a full `rebuild_now()`.
## Broken shape: if the margin were smaller than the blur kernel the region edge would clamp at the
## read rect and a ring of unsmoothed samples would survive inside the stroke - the repaint would
## differ from the rebuild exactly at the rim (and a second stroke next to the first would leave a
## seam).
func test_x4_08_smooth_radius_vs_cell_size_repaint_equals_rebuild() -> void:
	var gen := make_generator(64, 64.0)
	var smooth := _add_paint(gen, TerrainPaintLayer.PaintKind.SMOOTH, "Smooth")
	smooth.smooth_radius = 3.0
	var apex := _ramp(12.0, 30.0, Vector3(16, 0, 16))
	var relief := TerrainReliefSource.new()
	relief.weight = 2.5
	relief.noise.frequency = 0.35
	relief.noise_seed = 11
	apex.relief_layers = [relief] as Array[TerrainReliefSource]
	build(gen, [apex])

	# A twin without the smooth stroke: the smoothing has to be visible against it.
	var twin := make_generator(64, 64.0)
	var apex2 := _ramp(12.0, 30.0, Vector3(16, 0, 16))
	var relief2 := TerrainReliefSource.new()
	relief2.weight = 2.5
	relief2.noise.frequency = 0.35
	relief2.noise_seed = 11
	apex2.relief_layers = [relief2] as Array[TerrainReliefSource]
	build(twin, [apex2])

	var stroke := stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(16, 0, 16), 6.0, 1.0)
	var rect := gen.paint_stamps(smooth, [stroke])
	t.check(rect.size.x > 0, "the smooth stroke touched a paint rect")
	var repaint: PackedFloat32Array = gen.get_final_map().data.duplicate()
	var before_rebuild := _h(gen, 16, 16)
	var unsmoothed := _h(twin, 16, 16)
	t.check(before_rebuild < unsmoothed - 0.05,
		"the stroke lowered the noisy apex (%.4f vs %.4f without it)" % [before_rebuild, unsmoothed])

	gen.force_rebuild()
	gen.rebuild_now()
	var rebuilt: PackedFloat32Array = gen.get_final_map().data
	var differing := 0
	var worst := 0.0
	for i in mini(repaint.size(), rebuilt.size()):
		if repaint[i] != rebuilt[i]:
			differing += 1
			worst = maxf(worst, absf(repaint[i] - rebuilt[i]))
	t.check_eq(repaint.size(), rebuilt.size(), "both maps cover the same samples")
	t.check(differing <= 2, "the local repaint equals the full rebuild (%d of %d samples differ, worst %.6f)"
		% [differing, repaint.size(), worst])
	t.check_almost_eq(_h(gen, 16, 16), before_rebuild, "the rebuild reproduces the same apex height", 1e-4)
	t.check(gen.get_paint_layers()[0].sample_world(Vector2(16, 16)) > 0.0,
		"the layer's own data is non-zero where it was painted")

# =================================================================================================
# X4-09 — paint_section x layer_uid across two generators in one bundle
# =================================================================================================

## X4-09 — `paint_section` x `TerrainPaintLayer.layer_uid`, two generators, one `.tpaint`.
##
## Binding: two generators writing the same bundle file. With distinct sections both survive
## (`set_section` merges); with the SAME section the second `save()` replaces that whole section
## dictionary, so the first generator's records are gone - not merged, not even just the colliding
## uid: the section is rebuilt from the saving generator's own layers.
## Broken shape: a `save()` that merged per uid would keep both strokes in the shared section and
## the reload would show two strokes; a `save()` that overwrote the file instead of the section
## would lose the OTHER section as well.
func test_x4_09_paint_section_vs_layer_uid_in_one_bundle() -> void:
	var path := "user://terrainy_x4_sections.tpaint"
	_rm(path)
	var a := _painted_gen("user://unused.tpaint", "section_a", Vector3(8, 0, 8))
	var b := _painted_gen("user://unused.tpaint", "section_b", Vector3(-8, 0, -8))
	var gen_a: TerrainGenerator = a[0]
	var gen_b: TerrainGenerator = b[0]
	var lay_a: TerrainPaintLayer = a[1]
	var lay_b: TerrainPaintLayer = b[1]
	gen_a.paint_bundle_path = path
	gen_b.paint_bundle_path = path
	t.check_eq(gen_a.save_paint(), OK, "first generator saved")
	t.check_eq(gen_b.save_paint(), OK, "second generator saved into the same file")
	var bundle := TerrainPaintBundle.load_from_file(path)
	t.check_eq(bundle.sections.size(), 2, "both sections are in the file")
	t.check(bundle.get_section("section_a").has(lay_a.layer_uid), "the first section keeps its layer")
	t.check(bundle.get_section("section_b").has(lay_b.layer_uid), "the second section keeps its layer")

	# Now the same section key on two generators.
	var c := _painted_gen("user://unused.tpaint", "shared", Vector3(8, 0, 8))
	var d := _painted_gen("user://unused.tpaint", "shared", Vector3(-8, 0, -8))
	var gen_c: TerrainGenerator = c[0]
	var gen_d: TerrainGenerator = d[0]
	var lay_c: TerrainPaintLayer = c[1]
	var lay_d: TerrainPaintLayer = d[1]
	gen_c.paint_bundle_path = path
	gen_d.paint_bundle_path = path
	t.check_eq(gen_c.save_paint(), OK, "C saved the shared section")
	t.check_eq(gen_d.save_paint(), OK, "D saved the shared section")
	bundle = TerrainPaintBundle.load_from_file(path)
	var shared := bundle.get_section("shared")
	t.check_eq(shared.size(), 1, "the shared section holds one layer, not two")
	t.check(shared.has(lay_d.layer_uid), "D's uid won")
	t.check(not shared.has(lay_c.layer_uid), "C's uid is gone from the section")
	# And C's stroke does not come back from the bundle.
	var reload := make_generator()
	reload.paint_bundle_path = path
	reload.paint_section = "shared"
	var cl := TerrainPaintLayer.new()
	cl.name = "L"
	cl.layer_uid = lay_c.layer_uid
	cl.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	reload.add_child(cl)
	build(reload)
	t.check_almost_eq(_h(reload, 8, 8), 0.0, "C's painted world position is empty after the reload", 0.01)
	t.check(not cl.has_data(), "C's layer carries no data")
	_rm(path)

## [gen, layer]: a 64 m generator with one 2 m stroke at [param at], section [param section].
func _painted_gen(_unused_path: String, section: String, at: Vector3) -> Array:
	var gen := make_generator(64, 64.0)
	gen.paint_section = section
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, at, 5.0, 2.0)])
	return [gen, layer]

# =================================================================================================
# X4-10 — paint_bundle (resource) x paint_bundle_path (string)
# =================================================================================================

## X4-10 — `paint_bundle` (a resource) x `paint_bundle_path` (a string), disagreeing.
##
## Binding: file A holds a stroke at (8, 8) with revision 3; a second bundle resource B (loaded from
## its own file) holds a stroke at (-8, -8) with revision 7. A third generator is given
## `paint_bundle_path = A` AND `paint_bundle = B`. `resolve_bundle_path()` prefers the path, `load()`
## prefers the resource (paint_controller.gd:221-267).
## Broken shape: a `load()` that fell back to the path would show A's stroke at (8, 8) and revision 3
## instead of B's at (-8, -8) with revision 7; a `save()` that preferred the resource would write B's
## file. After a save the resource is `take_over_path`-ed to the path, so save and load stop
## disagreeing - silently, and only in the direction of the path.
func test_x4_10_paint_bundle_resource_vs_paint_bundle_path() -> void:
	var path_a := "user://terrainy_x4_bundle_a.tpaint"
	var path_b := "user://terrainy_x4_bundle_b.tpaint"
	_rm(path_a)
	_rm(path_b)
	var uid := "x4tenthousand0001"
	var section := "s"
	var a := _painted_uid_gen(path_a, section, uid, Vector3(8, 0, 8), 3)
	var b := _painted_uid_gen(path_b, section, uid, Vector3(-8, 0, -8), 7.0)
	var gen_a: TerrainGenerator = a[0]
	var lay_a: TerrainPaintLayer = a[1]
	var gen_b: TerrainGenerator = b[0]
	var lay_b: TerrainPaintLayer = b[1]
	t.check_eq(gen_a.save_paint(), OK, "A written")
	t.check_eq(gen_b.save_paint(), OK, "B written")
	t.check_eq(lay_b.revision, 7, "B's layer carries revision 7")
	t.check(FileAccess.file_exists(path_a) and FileAccess.file_exists(path_b), "both files exist")
	var bundle_b := TerrainPaintBundle.load_from_file(path_b)
	t.check(bundle_b != null, "B loads as a resource")

	var gen := make_generator(64, 64.0)
	gen.paint_section = section
	gen.paint_bundle_path = path_a
	gen.paint_bundle = bundle_b
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	t.check_eq(gen.resolve_paint_bundle_path(), path_a, "the path wins the resolve")
	t.check_almost_eq(_h(gen, -8, -8), 10.0, "load() read the RESOURCE: B's stroke arrived", 0.15)
	t.check_almost_eq(_h(gen, 8, 8), 0.0, "and not A's stroke at the path", 0.05)
	t.check_eq(layer.revision, 7, "with B's revision, not A's 3 + bump")

	var stored_a := TerrainPaintBundle.load_from_file(path_a)
	t.check_eq(int(stored_a.get_section(section)[uid]["revision"]), 3,
		"A's file still holds revision 3 - it was not what got loaded")

	t.check_eq(gen.save_paint(), OK, "save() runs")
	t.check_eq(gen.paint_bundle.resource_path, path_a, "the adopted resource was re-pointed at the PATH")
	var after := TerrainPaintBundle.load_from_file(path_a)
	t.check_eq(int(after.get_section(section)[uid]["revision"]), 7,
		"the path now holds B's data at B's revision 7 (a save does not bump)")
	t.check_almost_eq(_h(_reload_gen(path_a, section, uid)[0], -8, -8), 10.0,
		"so loading from the path alone now shows B's stroke", 0.15)
	var untouched := TerrainPaintBundle.load_from_file(path_b)
	t.check_eq(int(untouched.get_section(section)[uid]["revision"]), 7, "B's own file is untouched")
	_rm(path_a)
	_rm(path_b)

## [gen, layer]: a generator whose layer has a known uid and revision, painted and saved to
## [param path] with section [param section].
func _painted_uid_gen(path: String, section: String, uid: String, at: Vector3, revision: int) -> Array:
	var gen := make_generator(64, 64.0)
	gen.paint_section = section
	gen.paint_bundle_path = path
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, at, 5.0, 10.0)])
	layer.revision = revision
	return [gen, layer]

# =================================================================================================
# X4-11 — paint_bundle_path = "" in a fixture without a scene
# =================================================================================================

## X4-11 — `paint_bundle_path = ""` with no scene x `PaintController.save()` -> ERR_UNCONFIGURED.
##
## Binding: a generator that is in the tree but not part of a saved scene has no
## `scene_file_path`, no owner and no edited scene root, so `resolve_bundle_path()` returns "" and
## `save()` reports ERR_UNCONFIGURED. The DEBOUNCED path used to be where that error went to die:
## `poll()` cleared `_save_due_msec` and dropped `save()`'s return, and `_process` calls
## `save_paint()` without looking either, so a tool that painted before the scene had a path lost
## every stroke of the session without a line of output.
## Required shape: the failure is visible (a sticky `unsaved` flag, one diagnostic naming the missing
## path) but the due stamp is dropped - a scene-less generator must not retry the save every frame,
## and it must not invent a path next to the project either.
func test_x4_11_no_scene_and_no_path_is_a_silent_save() -> void:
	var gen := make_generator(64, 64.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	if not gen.resolve_paint_bundle_path().is_empty():
		t.skip("the fixture resolved a bundle path (%s), so the scene-less case is not reachable here"
			% gen.resolve_paint_bundle_path())
		return
	var controller = paint_of(gen)
	t.check(controller != null, "the paint controller exists")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 5.0, 2.0)])
	t.check(controller.has_pending_save(), "the stroke scheduled a debounced save")
	t.check(controller.unsaved, "and the paint is marked unsaved - it is in memory only")
	t.check(gen.has_unsaved_paint(), "the generator says so too (has_unsaved_paint())")

	# The direct call: the error is returned, and the session keeps the fact that nothing is saved.
	t.check_eq(gen.save_paint(), ERR_UNCONFIGURED, "the direct save reports ERR_UNCONFIGURED")
	t.check(not controller.has_pending_save(), "and clears the pending flag")
	t.check(gen.has_unsaved_paint(), "the data is still unsaved, not forgotten")
	t.check_eq(controller.save_failures, 1, "one failed attempt")
	t.check_eq(controller.save_reports, 1, "reported once")
	t.check(gen.unsaved_paint_path().is_empty(), "and the missing path is recorded as empty")

	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(4, 0, 4), 5.0, 1.0)])
	t.check(controller.has_pending_save(), "a second stroke schedules again")
	var ran: bool = controller.poll(Time.get_ticks_msec() + 10000)
	t.check(not ran, "poll() reports that no save reached a file (was: it returned true)")
	t.check(not controller.has_pending_save(), "and the due stamp is gone - no retry loop")
	t.check(gen.has_unsaved_paint(), "the failure is sticky")
	t.check_eq(controller.save_failures, 2, "second failure counted")
	t.check_eq(controller.save_reports, 1, "but the same cause is reported once, not once per poll")
	t.check_eq(controller.last_save_error, ERR_UNCONFIGURED, "the error is kept for the caller")

	# Polling again changes nothing: no save, no second diagnostic, no lost flag.
	t.check(not controller.poll(Time.get_ticks_msec() + 20000), "a poll with nothing due does nothing")
	t.check_eq(controller.save_failures, 2, "and does not retry the save")
	t.check(gen.resolve_paint_bundle_path().is_empty(), "with no file written anywhere")

	# Give it a path: the strokes go to the disk and the flag clears. That is the whole point of
	# keeping the flag - "Save the scene once and it will be written".
	var path := "user://terrainy_x4_11_unsaved.tpaint"
	_rm(path)
	gen.paint_bundle_path = path
	t.check_eq(gen.save_paint(), OK, "with a path the save succeeds")
	t.check(not gen.has_unsaved_paint(), "and the unsaved flag clears")
	t.check(FileAccess.file_exists(path), "the file exists")
	var stored := TerrainPaintBundle.load_from_file(path)
	var section: String = gen.paint_section
	t.check(stored != null and not (stored.get_section(section) as Dictionary).is_empty(),
		"and it holds this generator's section")
	t.check_almost_eq(_h(_reload_gen(path, section, layer.layer_uid)[0], 4, 4), 1.0,
		"with both strokes in it (the second one read back)", 0.15)
	_rm(path)

# =================================================================================================
# X4-12 — revision x bundle.load()
# =================================================================================================

## X4-12 — `TerrainPaintLayer.revision` x `bundle.load()` (`set_data(..., bump = false)`).
##
## Binding: two strokes (revision 3), saved; a fresh generator with the same section and uid loads
## it. `load()` restores the stored revision and passes `bump = false`, so the layer does not look
## edited; a record WITHOUT a revision key falls back to the layer's own 0 and the next edit starts
## at 1. Saving again after a load must reproduce the same bytes.
## Broken shape: a load that bumped would make opening a scene mark every layer dirty and rewrite
## the bundle on exit (infinite "modified" state); a load that ignored the stored revision would
## restart the signature at 0 and every already-composed terrain would recompose once.
func test_x4_12_revision_vs_bundle_load() -> void:
	var path := "user://terrainy_x4_revision.tpaint"
	_rm(path)
	var uid := "x4revision0000001"
	var gen := make_generator(64, 64.0)
	gen.paint_section = "s"
	gen.paint_bundle_path = path
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-8, 0, -8), 5.0, 1.0)])
	var saved_revision := layer.revision
	t.check_eq(saved_revision, 2, "two strokes took the revision to 2")
	t.check_eq(gen.save_paint(), OK, "saved")
	var bytes_before := FileAccess.get_file_as_bytes(path)
	var record: Dictionary = TerrainPaintBundle.load_from_file(path).get_section("s")[uid]
	t.check_eq(int(record["revision"]), saved_revision, "the record stores the revision")

	var reload := _reload_gen(path, "s", uid)
	var rl: TerrainPaintLayer = reload[1]
	t.check_eq(rl.revision, saved_revision, "the load restored the revision")
	t.check_almost_eq(_h(reload[0], 8, 8), 2.0, "and the data composes", 0.1)
	t.check_eq(reload[0].save_paint(), OK, "a save right after the load")
	var bytes_after := FileAccess.get_file_as_bytes(path)
	t.check(bytes_before == bytes_after, "the bytes are identical: a load is not an edit")
	t.check_eq(rl.revision, saved_revision, "and saving did not bump it either")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(0, 0, 0), 2.0, 1.0)])
	t.check_eq(layer.revision, saved_revision + 1, "one edit after the load starts exactly one revision up")

	# A record written without a revision: the load keeps the layer's own value (0) and the next edit
	# starts at 1.
	var path2 := "user://terrainy_x4_revision_old.tpaint"
	_rm(path2)
	var stripped := TerrainPaintBundle.load_from_file(path)
	var rec: Dictionary = (stripped.get_section("s")[uid] as Dictionary).duplicate()
	rec.erase("revision")
	stripped.set_section("s", {uid: rec})
	t.check_eq(stripped.save_to_file(path2), OK, "a revision-less bundle written")
	var old := _reload_gen(path2, "s", uid)
	t.check_eq((old[1] as TerrainPaintLayer).revision, 0, "a record without a revision loads as the layer's own 0")
	t.check_almost_eq(_h(old[0], 8, 8), 2.0, "its data still composes", 0.1)
	(old[1] as TerrainPaintLayer).commit_data()
	t.check_eq((old[1] as TerrainPaintLayer).revision, 1, "and the next edit starts at 1")
	_rm(path)
	_rm(path2)

## [gen, layer]: a fresh generator of [param resolution] cells over [param size] meters that loads
## [param path]'s section [param section] into a layer with uid [param uid].
func _reload_gen(path: String, section: String, uid: String, resolution: int = 64, size: float = 64.0) -> Array:
	var gen := make_generator(resolution, size)
	gen.paint_section = section
	gen.paint_bundle_path = path
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	return [gen, layer]

## Write [param sections] as a FORMAT-1 bundle - the layout the writer produced before a record
## carried its authoring size: `"T2PB"`, u32 version 1, u32 raw size, u32 compressed size, then the
## zstd'd var payload `{"version": 1, "sections": ...}`. Built here as data so the compatibility
## path is tested against a real old file without shipping one in the repo.
func _write_v1_bundle(path: String, sections: Dictionary) -> void:
	var payload := var_to_bytes({"version": 1, "sections": sections})
	var compressed := payload.compress(FileAccess.COMPRESSION_ZSTD)
	var out := "T2PB".to_ascii_buffer()
	var header := PackedByteArray()
	header.resize(12)
	header.encode_u32(0, 1)
	header.encode_u32(4, payload.size())
	header.encode_u32(8, compressed.size())
	out.append_array(header)
	out.append_array(compressed)
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(out)
	file.close()

# =================================================================================================
# X4-13 — texture_layer_index x texture_layers.size()
# =================================================================================================

## X4-13 — `TerrainPaintLayer.texture_layer_index` x `texture_layers.size()`.
##
## Binding: a one-layer palette and a TEXTURE paint layer with `texture_layer_index = 3`.
## The index is out of range, so the stroke is refused loudly: one reported target, no pixels, no
## revision, and the claim planes stay on the composition grid.
## Broken shape (the pre-fix state, and what a clamp would do): a stroke that lands in the layer's
## data and bumps its revision while nothing allocates a plane for it - silent work that never
## reaches the surface. The other extreme (redirect to slice 0) would repaint the wrong material.
func test_x4_13_texture_layer_index_past_the_palette() -> void:
	var grass := _texture_layer("grass")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 3
	build(gen)
	var before := ((gen.get_weight_planes()["claims"][0]) as Image).get_data()
	var size_before := _plane_size(gen)
	var revision_before := tex.revision
	var rect := gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 6.0, 1.0)])
	t.check_eq(rect, Rect2i(), "the out-of-range stroke is refused")
	t.check_eq(tex.revision, revision_before, "so the revision does not move")
	t.check(not tex.has_data(), "and no pixel was written")
	t.check_eq(paint_of(gen).refused_strokes, 1, "one refusal, counted")
	t.check_eq(paint_of(gen).refused_targets.size(), 1, "one target reported")
	t.check_eq(int(paint_of(gen).refused_targets[0]["index"]), 3, "naming the index that failed")
	t.check_eq(_plane_size(gen), size_before, "the planes stayed where they were")
	t.check_eq(size_before, gen.get_grid().samples, "on the composition grid: no palette layer took part")
	var after := ((gen.get_weight_planes()["claims"][0]) as Image).get_data()
	t.check(before == after, "the claim plane is pixel-identical")
	t.check(not gen.get_weight_planes()["has_claims"], "nothing claims anything")
	# A second refused batch does not spam a second error for the same layer.
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 6.0, 1.0)])
	t.check_eq(paint_of(gen).refused_targets.size(), 1, "the same layer is reported once")
	t.check_eq(paint_of(gen).refused_strokes, 2, "but every refused stroke is counted")

	# The same stroke on a valid index does claim - the refusal above is about the index, not the stroke.
	var gen2 := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var tex2 := _add_paint(gen2, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex2.texture_layer_index = 0
	build(gen2)
	gen2.paint_stamps(tex2, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 6.0, 1.0)])
	var p := _grid_texel_of(gen2, 0.0, 0.0)
	t.check_almost_eq(_plane_texel(gen2, 0, p.x, p.y), 1.0, "index 0 claims layer 0 at the stroke", 0.02)

# =================================================================================================
# X4-14 — kind change x the layer's existing data
# =================================================================================================

## X4-14 — `TerrainPaintLayer.kind` change x the layer's existing data image.
##
## Binding: a painted HEIGHT_DELTA layer (2 m stroke, content rect inside the stroke), then
## `kind = TEXTURE` and back to HEIGHT_DELTA. The setter drops `_data` and reallocates in the new
## format (`paint_layer.gd:28-36`), so the stroke is gone in both directions.
## Broken shape: a setter that kept the buffer would leave a FORMAT_RF image under an R8 kind (the
## stamper would write bytes over floats) or resurrect a stale stroke after the round trip; the
## content rect would keep claiming a footprint no longer backed by pixels.
func test_x4_14_kind_change_discards_the_stored_stroke() -> void:
	var gen := make_generator(64, 64.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "painted", 0.1)
	var content_before := layer.content_rect
	t.check(content_before.size.x > 0, "the content rect covers the stroke")
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_RF, "delta data is FORMAT_RF")

	layer.kind = TerrainPaintLayer.PaintKind.TEXTURE
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_R8, "texture data is FORMAT_R8")
	t.check(not layer.has_data(), "the kind switch dropped the data")
	t.check_eq(layer.content_rect, Rect2i(), "and emptied the content rect")
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "the terrain lost the stroke", 0.01)

	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_RF, "back to FORMAT_RF")
	var mx := _layer_max(layer)
	t.check_almost_eq(mx, 0.0, "and back to an empty image - the round trip does not restore the stroke", 0.0)
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "the terrain stays flat", 0.01)

# =================================================================================================
# X4-15 — min_height/max_height x a stroke that exceeds them
# =================================================================================================

## X4-15 — `min_height`/`max_height` x a stroke that exceeds them.
##
## Binding: `max_height = 2`, `min_height = 0`, a HEIGHT_DELTA stroke raising 10 m. The compose
## clamp runs BEFORE the paint stage and the rebuild clamps the painted map afterwards
## (rebuild_controller.gd:314-333), so the terrain reads 2 m while the layer data still holds 10 m;
## `get_height_at()` and `layer.sample_world()` disagree until something repaints.
## Broken shape: without the post-paint clamp the stroke would lift the terrain to 10 m under a 2 m
## ceiling (the shape this clamp was added for); if the clamp also rewrote the layer data, the raw
## stroke would be destroyed by a limit the author only meant for the surface.
func test_x4_15_min_max_height_vs_a_stroke_that_exceeds_them() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.min_height = 0.0
		g.max_height = 2.0)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 10.0)])
	t.check_almost_eq(_layer_max(layer), 10.0, "the stroke stored 10 m", 0.05)
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "the painted map is clamped to max_height after the paint stage", 0.02)
	t.check_almost_eq(gen.get_height_at(Vector3(0, 0, 0)), 2.0, "the query agrees", 0.02)
	t.check_almost_eq(layer.sample_world(Vector2(0, 0)), 10.0,
		"while the layer's own value is still 10 m - the two disagree until a repaint", 0.1)
	# A local repaint (another stroke) clamps its region too, so the surface cannot drift.
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(12, 0, 12), 3.0, 1.0)])
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "a local repaint keeps the ceiling", 0.02)
	t.check_almost_eq(_h(gen, 12, 12), 1.0, "and the new 1 m stroke composes inside the range", 0.02)

	# The floor half: a stroke pushing below min_height.
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.LOWER, Vector3(-12, 0, -12), 4.0, 10.0)])
	t.check_almost_eq(_h(gen, -12, -12), -0.0, "a lower stroke stops at min_height 0", 0.02)

	# A twin with a loose ceiling shows the paint itself is 10 m, not 2 m.
	var loose := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.min_height = -50.0
		g.max_height = 50.0)
	var ll := _add_paint(loose, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(loose)
	loose.paint_stamps(ll, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 10.0)])
	t.check_almost_eq(_h(loose, 0, 0), 10.0, "with a loose ceiling the same stroke composes to 10 m", 0.05)

# =================================================================================================
# X4-16 — five paint kinds x texture_layer_index x opacity, one scene
# =================================================================================================

## X4-16 — the five paint kinds, `texture_layer_index` and `opacity`, all active in one scene.
##
## Binding: one generator, a two-layer palette, five paint layers painted once each (delta with
## opacity 0.5, absolute pin, smooth, texture on index 1 with opacity 0.5, mask gating a 30 m field)
## plus a 12 m pyramid under the smooth stroke. Every kind has to reach its own stage branch without
## disturbing its siblings.
## Broken shape: a stage that matched on the wrong kind would apply the delta of one layer as a
## texture weight or skip the mask; a shared scratch buffer would make the five strokes interfere;
## an opacity applied to the wrong channel would show up as 2 m instead of 1 m on the delta.
func test_x4_16_five_paint_kinds_texture_index_and_opacity_in_one_scene() -> void:
	var grass := _texture_layer("grass")
	var rock := _texture_layer("rock")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass, rock])
	var base := _whole(2.0)
	var pyramid := _ramp(10.0, 30.0, Vector3(16, 0, 16))
	var m := TerrainMaskPaint.new()
	m.layer_name = "Mask"
	var gated := _hard(30.0, 12.0, Vector3(0, 0, 20))
	gated.mask = m
	var delta := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "Delta")
	delta.opacity = 0.5
	var absolute := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE, "Abs")
	var smooth := _add_paint(gen, TerrainPaintLayer.PaintKind.SMOOTH, "Smooth")
	smooth.smooth_radius = 3.0
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 1
	tex.opacity = 0.5
	var mask_layer := _add_paint(gen, TerrainPaintLayer.PaintKind.MASK, "Mask")
	build(gen, [base, pyramid, gated])

	# The same scene without the two strokes whose effect is a comparison.
	var twin := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass, rock])
	var twin_mask := TerrainMaskPaint.new()
	twin_mask.layer_name = "Mask"
	var twin_gated := _hard(30.0, 12.0, Vector3(0, 0, 20))
	twin_gated.mask = twin_mask
	var twin_mask_layer := _add_paint(twin, TerrainPaintLayer.PaintKind.MASK, "Mask")
	build(twin, [_whole(2.0), _ramp(10.0, 30.0, Vector3(16, 0, 16)), twin_gated])

	t.check_almost_eq(_h(gen, 0, 0), 2.0, "before painting the gated field is dead (unpainted mask)", 0.01)
	t.check_almost_eq(_h(gen, -20, -20), 2.0, "and the base is 2 m", 0.01)

	gen.paint_stamps(delta, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-20, 0, -20), 6.0, 2.0)])
	var pin := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(-20, 0, 20), 6.0, 1.0)
	pin.value = 9.0
	gen.paint_stamps(absolute, [pin])
	gen.paint_stamps(smooth, [stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(16, 0, 16), 5.0, 1.0)])
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(16, 0, -16), 6.0, 1.0)])
	gen.paint_stamps(mask_layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3(0, 0, 20), 6.0, 1.0)])
	gen.rebuild_now()

	t.check_almost_eq(_h(gen, -20, -20), 3.0, "HEIGHT_DELTA at opacity 0.5 adds 1 m to the 2 m base", 0.05)
	t.check_almost_eq(_h(gen, 20, -20), 2.0, "and nowhere else", 0.02)
	t.check_almost_eq(_h(gen, -20, 20), 9.0, "HEIGHT_ABSOLUTE pinned its own corner at 9 m", 0.05)
	t.check_almost_eq(_h(gen, 24, -24), 2.0, "and left the far corner (outside every footprint) at the base", 0.02)
	var tp := _grid_texel_of(gen, 16.0, -16.0)
	t.check_almost_eq(_plane_texel(gen, 1, tp.x, tp.y), 0.5,
		"TEXTURE index 1 with opacity 0.5 claims layer 1 at half weight", 0.02)
	t.check_almost_eq(_plane_texel(gen, 0, tp.x, tp.y), 0.0, "and nothing on layer 0", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, _grid_texel_of(gen, -16.0, 16.0).x, _grid_texel_of(gen, -16.0, 16.0).y),
		0.0, "rock claims nothing on the far side", 0.01)

	var smoothed := _h(gen, 16, 16)
	var raw_apex := _h(twin, 16, 16)
	t.check(smoothed < raw_apex - 0.05,
		"SMOOTH lowered the 12 m apex (%.4f vs %.4f untouched)" % [smoothed, raw_apex])
	t.check_almost_eq(_h(gen, 0, 20), _h(twin, 0, 20) + 30.0,
		"MASK lets the 30 m field act where the mask layer was painted", 0.1)

# =================================================================================================
# X4-17 — HEIGHT_ABSOLUTE x a REPLACE field x min_height/max_height
# =================================================================================================

## X4-17 — HEIGHT_ABSOLUTE stroke x a REPLACE-blended field below it x `min_height`/`max_height`.
##
## Binding: a REPLACE field pins the procedural surface at 4 m; the compose clamp pulls that to 2 m
## (`max_height = 2`, `min_height = 0`) before the paint stage ever runs. Two absolute strokes then
## paint 10 m at (0, 0) and -8 m at (16, 0); the painted map is clamped after the stage.
## Broken shape: clamping BEFORE the paint (the pre-fix order) leaves 10 m under a 2 m ceiling and
## -8 m under a 0 m floor; clamping the stroke's own value would store 2 m/-0 m instead of 10 m/-8 m,
## so answering the same question with a looser ceiling could not recover the author's value.
func test_x4_17_absolute_stroke_over_a_replace_field_and_the_clamp_pair() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.min_height = 0.0
		g.max_height = 2.0)
	var replace := _whole(4.0, TerrainTypes.BlendMode.REPLACE)
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE, "Abs")
	build(gen, [replace])
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "the REPLACE surface is 4 m and the compose clamp pulls it to 2 m", 0.02)
	var high := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(0, 0, 0), 6.0, 1.0)
	high.value = 10.0
	gen.paint_stamps(layer, [high])
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "the 10 m absolute stroke is clamped back to 2 m after the paint stage", 0.02)
	var lp := _paint_px_of(gen, layer, 0, 0)
	t.check_almost_eq(_layer_px(layer, lp.x, lp.y, 0), 10.0, "the layer keeps the raw 10 m", 0.02)
	t.check_almost_eq(_layer_px(layer, lp.x, lp.y, 1), 1.0, "with full coverage", 0.01)

	var low := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(16, 0, 0), 6.0, 1.0)
	low.value = -8.0
	gen.paint_stamps(layer, [low])
	t.check_almost_eq(_h(gen, 16, 0), 0.0, "an absolute -8 m stroke stops at min_height 0", 0.02)
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "and the high stroke is still capped", 0.02)

	# The same two strokes under a loose pair: the paint values are what the author typed.
	var loose := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.min_height = -50.0
		g.max_height = 50.0)
	var lreplace := _whole(4.0, TerrainTypes.BlendMode.REPLACE)
	var ll := _add_paint(loose, TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE, "Abs")
	build(loose, [lreplace])
	var h1 := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(0, 0, 0), 6.0, 1.0)
	h1.value = 10.0
	var h2 := stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(16, 0, 0), 6.0, 1.0)
	h2.value = -8.0
	loose.paint_stamps(ll, [h1, h2])
	t.check_almost_eq(_h(loose, 0, 0), 10.0, "loose pair: the high stroke composes to 10 m", 0.05)
	t.check_almost_eq(_h(loose, 16, 0), -8.0, "loose pair: the low stroke composes to -8 m", 0.05)

# =================================================================================================
# X4-18 — TEXTURE paint x texture_array_size BELOW grid.samples (binding cap)
# =================================================================================================

## X4-18 — TEXTURE paint x `texture_array_size` 64 BELOW the 129-sample grid, x `paint_layer_grid` 64.
##
## Binding: 128 cells over 64 m (0.5 m cells, 129 samples), paint grid 64 (1 m paint pixels), array
## size 64. `plane_size_for` returns `min(64, 129) = 64`, which equals the paint grid, so the plane is
## built on the PAINT CANVAS: texel (44, 12) covers world (12.5, -19.5). A 1 m stroke at (12, -20) is
## a 2x2 texel block there. 64 (array), 64 (paint grid) and 129 (samples) are pairwise distinct from
## each other in role; the equality that matters is array == paint grid, which is what flips the
## branch - the 129-sample grid is strictly larger, so the cap binds.
## Broken shape: a plane built at the 129-sample grid (the pre-fix reading of the array argument)
## would place texel 44 at world (-10, -4.5) - a 22 m error - so the painted texel would be found
## nowhere near where the brush went, and a plane built at the array as a size override would report
## 129 px or 64 px with the wrong mapping.
func test_x4_18_texture_paint_under_an_array_cap_below_the_grid() -> void:
	var grass := _texture_layer("grass")
	var gen := make_generator(128, 64.0, func(g: TerrainGenerator):
		g.texture_layers = [grass]
		g.paint_layer_grid = 64
		g.texture_array_size = 64)
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 0
	build(gen)
	t.check_eq(gen.get_grid().samples, 129, "129 samples per side")
	t.check_eq(tex.grid_size(), 64, "the canvas is 64 px over 64 m (1 m paint pixels)")

	# The stroke is centred on the texel it is measured at (world 12.5 / -19.5, the centre of texel
	# 44/12): a radius-1 m disc on 1 m paint pixels deposits its footprint mean (IX28), so a stroke on
	# the texel CORNER would put 0.79 of the claim in each of four texels and this row could not tell
	# a mapping error from a sub-pixel deposit.
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(12.5, 0, -19.5), 1.0, 1.0)])
	var size := _plane_size(gen)
	t.check_eq(size, 64, "the 64 px array caps the 129-sample grid (the cap binds)")
	t.check(size < gen.get_grid().samples, "the plane is smaller than the composition grid")
	t.check_eq(size, gen.paint_layer_grid, "and equals the paint grid, so the paint-canvas branch ran")

	var texel := _paint_texel_of(gen, size, 12.0, -20.0)
	t.check_eq(texel, Vector2i(44, 12), "world (12, -20) -> paint texel (44, 12)")
	t.check_almost_eq(_plane_texel(gen, 0, texel.x, texel.y), 1.0,
		"the painted texel carries the claim at its WORLD position", 0.02)
	var world := _paint_texel_world(gen, size, texel.x, texel.y)
	t.check_almost_eq(world.x, 12.5, "texel 44 samples world x 12.5", 0.001)
	t.check_almost_eq(world.y, -19.5, "and world z -19.5", 0.001)
	t.check_almost_eq(_plane_texel(gen, 0, texel.x + 4, texel.y), 0.0,
		"four texels (4 m) away is empty", 0.01)
	t.check_almost_eq(_plane_texel(gen, 0, texel.x - 2, texel.y), 0.0,
		"two texels left (world 10.5) is outside the 1 m brush", 0.01)
	# Where a 129-sample plane would have put that texel: a mapping error of 22 m, not a rounding one.
	var grid = gen.get_grid()
	var wrong: Vector2 = grid.world_of(texel.x, texel.y)
	t.check_almost_eq(wrong.x, -10.0, "a composition-grid plane would put texel 44 at world -10", 0.001)

# =================================================================================================
# X4-19 — TEXTURE paint x a layer mask (elevation / slope gate)
# =================================================================================================

## X4-19 — TEXTURE paint x `TerrainPaintLayer.mask` (elevation and slope gate).
##
## Binding: a 12 m hard plateau over x in (1, 31); an elevation mask min 5 / max 50, softness 0, on a
## TEXTURE layer; one stroke on the plateau and one on the 0 m ground. Then a pyramid with a slope
## mask 0..5 deg: a stroke on the flat apex and one on the 31 deg flank.
## `ControlMaps.build` evaluates the gate with `height_slope_deg_at` of the composed map at the
## texel's own world position (control_maps.gd:130-135); both halves must follow the real height and
## the real slope of that texel.
## Broken shape: the pre-fix gate was evaluated with the constants (0.0, 0.0), so the min-5 elevation
## mask never opened (both strokes empty) and a 0..5 deg slope mask opened EVERYWHERE (a flat map
## reads 0 deg) - the exact inverse of what the author drew.
func test_x4_19_texture_paint_gate_uses_the_real_height_and_slope() -> void:
	var grass := _texture_layer("grass")
	var elev := TerrainMaskElevation.new()
	elev.min_height = 5.0
	elev.max_height = 50.0
	elev.softness = 0.0
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.mask = elev
	build(gen, [_hard(12.0, 30.0, Vector3(16, 0, 0))])
	t.check_almost_eq(_h(gen, 16, 0), 12.0, "the plateau is 12 m and the gate's floor is 5 m", 0.02)
	t.check_almost_eq(_h(gen, -16, 0), 0.0, "the low ground is 0 m", 0.02)
	gen.paint_stamps(tex, [
		stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(16, 0, 0), 6.0, 1.0),
		stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(-16, 0, 0), 6.0, 1.0)])
	var high := _grid_texel_of(gen, 16.0, 0.0)
	var low := _grid_texel_of(gen, -16.0, 0.0)
	t.check_almost_eq(_plane_texel(gen, 0, high.x, high.y), 1.0,
		"the stroke on the 12 m plateau passes the min-5 m gate", 0.02)
	t.check_almost_eq(_plane_texel(gen, 0, low.x, low.y), 0.0,
		"the stroke on the 0 m ground is gated off", 0.01)
	t.check(_layer_max(tex) > 0.5, "both strokes are in the layer data - only the gate drops one")

	# Slope gate: flat apex in, 31 deg flank out.
	var slope_mask := TerrainMaskSlope.new()
	slope_mask.min_degrees = 0.0
	slope_mask.max_degrees = 5.0
	slope_mask.softness_degrees = 0.0
	var gen2 := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var tex2 := _add_paint(gen2, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex2.mask = slope_mask
	build(gen2, [_ramp(12.0, 40.0, Vector3.ZERO)])
	var apex_slope := _gate_slope(gen2, 0.0, 0.0)
	var flank_slope := _gate_slope(gen2, 12.0, 0.0)
	t.check(apex_slope < 1.0, "the apex is flat (%.3f deg)" % apex_slope)
	t.check(flank_slope > 5.0, "the flank is steeper than the gate (%.3f deg)" % flank_slope)
	gen2.paint_stamps(tex2, [
		stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(0, 0, 0), 3.0, 1.0),
		stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(12, 0, 0), 3.0, 1.0)])
	var flat_px := _grid_texel_of(gen2, 0.0, 0.0)
	var steep_px := _grid_texel_of(gen2, 12.0, 0.0)
	t.check_almost_eq(_plane_texel(gen2, 0, flat_px.x, flat_px.y), 1.0, "the flat apex passes", 0.02)
	t.check_almost_eq(_plane_texel(gen2, 0, steep_px.x, steep_px.y), 0.0, "the steep flank does not", 0.01)

# =================================================================================================
# X4-20 — paint over a REPLACE contribution x two competing claims
# =================================================================================================

## X4-20 — paint over a REPLACE surface contribution x two competing claims.
##
## Binding: two overlapping 40 m REPLACE fields claiming "grass" (layer 0) and "sand" (layer 1);
## `_normalize_total` scales a saturating pair proportionally, so the overlap reads 0.5 / 0.5. One
## TEXTURE stroke on layer 0 inside the overlap then scales every claim by (1 - p) and adds p to
## layer 0 (control_maps.gd:113-142).
## Broken shape: if paint were applied BEFORE the contributions (or the normalization ran after it)
## the painted texel would be pushed back to 0.67 / 0.33; if paint only added without scaling, the
## pair would read 1.5 / 0.5 and the material contract `sum <= 1` would break.
func test_x4_20_paint_over_two_competing_replace_claims() -> void:
	var grass := _texture_layer("grass")
	var sand := _texture_layer("sand")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass, sand])
	var field_a := _hard(2.0, 40.0, Vector3.ZERO)
	var typed_a: Array[TerrainySurfaceContribution] = [_contribution(grass)]
	field_a.surface_contributions = typed_a
	var field_b := _hard(0.0, 40.0, Vector3(12, 0, 0))
	var typed_b: Array[TerrainySurfaceContribution] = [_contribution(sand)]
	field_b.surface_contributions = typed_b
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 0
	build(gen, [field_a, field_b])

	var overlap := _grid_texel_of(gen, 4.0, 0.0)
	var only_b := _grid_texel_of(gen, 26.0, 0.0)
	t.check_almost_eq(_plane_texel(gen, 0, overlap.x, overlap.y), 0.5, "the overlap is normalized to 0.5 grass", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, overlap.x, overlap.y), 0.5, "and 0.5 sand", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, only_b.x, only_b.y), 1.0, "outside the first field only sand is claimed", 0.02)
	t.check_almost_eq(_plane_texel(gen, 0, only_b.x, only_b.y), 0.0, "and grass claims nothing", 0.02)

	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(4, 0, 0), 4.0, 1.0)])
	t.check_almost_eq(_plane_texel(gen, 0, overlap.x, overlap.y), 1.0, "where painted grass takes the whole texel", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, overlap.x, overlap.y), 0.0, "and the competing sand claim is scaled away", 0.02)
	var outside := _grid_texel_of(gen, 9.0, 9.0)
	t.check_almost_eq(_plane_texel(gen, 0, outside.x, outside.y), 0.5, "a texel outside the stroke keeps 0.5 / 0.5", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, outside.x, outside.y), 0.5, "on both layers", 0.02)
	t.check_almost_eq(_plane_texel(gen, 1, only_b.x, only_b.y), 1.0, "and the single-claim area is untouched", 0.02)

# =================================================================================================
# X4-21 — bundle save -> load -> revision/uid across a size change and a resample
# =================================================================================================

## X4-21 — bundle save -> load -> revision/uid survival x `terrain_size` change x resample.
##
## Binding: a stroke at (8, 8), saved; `terrain_size` 64 -> 128 with a listener attached, so
## `paint_resample_requested` fires and the data is NOT resampled yet; then the pending resample is
## confirmed (`resample_pending_paint_layers()`), which reallocates the image and therefore bumps the
## revision; then saved and loaded into a fresh generator with the same section and uid.
## Broken shape: a resample that reallocated without a revision bump would keep the old signature and
## the compose would reuse a map built from the stretched data; a resample that invented a new
## `layer_uid` would orphan the record in the bundle and the load would silently find nothing.
func test_x4_21_bundle_across_a_terrain_size_change_and_resample() -> void:
	var path := "user://terrainy_x4_size.tpaint"
	_rm(path)
	var uid := "x4sizechange000001"
	var gen := make_generator(64, 64.0)
	gen.paint_section = "s"
	gen.paint_bundle_path = path
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	var painted := _h(gen, 8, 8)
	var revision_after_stroke := layer.revision
	t.check_eq(gen.save_paint(), OK, "saved before the resize")

	var requests: Array = []
	gen.paint_resample_requested.connect(func(old_size: float, new_size: float, old_grid: int, new_grid: int) -> void:
		requests.append([old_size, new_size, old_grid, new_grid]))
	gen.terrain_size = 128.0
	t.check_eq(requests.size(), 1, "the resize asked via paint_resample_requested")
	t.check_eq(requests[0], [64.0, 128.0, 128, 128], "with (old size, new size, old grid, new grid)")
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 16, 16), painted, "the un-resampled data covers twice the world while pending", 0.2)
	t.check_eq(layer.revision, revision_after_stroke, "a pending prompt does not touch the data")

	gen.resample_pending_paint_layers()
	gen.rebuild_now()
	t.check_eq(layer.grid_size(), 128, "the resample kept the 128 px canvas")
	t.check_almost_eq(_h(gen, 8, 8), painted, "and put the stroke back on its world position", 0.15)
	t.check_eq(layer.layer_uid, uid, "the uid survived the resample")
	t.check(layer.revision > revision_after_stroke, "the resample bumped the revision (%d -> %d)"
		% [revision_after_stroke, layer.revision])
	var revision_after_resample := layer.revision
	t.check_eq(gen.save_paint(), OK, "saved after the resample")
	var saved_record: Dictionary = TerrainPaintBundle.load_from_file(path).get_section("s").get(uid, {})
	t.check_almost_eq(float(saved_record.get("terrain_size", 0.0)), 128.0,
		"the record declares the terrain size it was authored at", 0.001)
	t.check_eq(int(saved_record.get("paint_grid", 0)), 128, "and the paint grid")

	var relaod := _reload_gen(path, "s", uid, 128, 128.0)
	var rl: TerrainPaintLayer = relaod[1]
	t.check_eq(rl.layer_uid, uid, "the bundle record is still keyed by the original uid")
	t.check_eq(rl.revision, revision_after_resample, "the stored revision survived the round trip")
	t.check_almost_eq(_h(relaod[0], 8, 8), painted, "and the stroke loads at its world position", 0.15)
	t.check_almost_eq(_h(relaod[0], 60, 60), 0.0, "the resized ground is clean", 0.01)
	t.check_eq(relaod[0]._paint.resampled_bundles, 0, "a matching authoring size resamples nothing")

	# The same bundle in a 64 m scene with the same 128 px canvas: the record now says it was
	# authored at 128 m, so the load resamples the pixels onto the new footprint instead of
	# restoring a content rect that the stage will scale to half the world size.
	var small := _reload_gen(path, "s", uid, 64, 64.0)
	var sl: TerrainPaintLayer = small[1]
	t.check_eq(small[0]._paint.resampled_bundles, 1, "the load resampled the record once")
	t.check_eq(sl.grid_size(), 128, "the canvas is still the 128 px grid")
	t.check_almost_eq(_layer_px(sl, _paint_px_of(small[0], sl, 8.0, 8.0).x,
		_paint_px_of(small[0], sl, 8.0, 8.0).y), 2.0,
		"the pixel data holds the stroke at world 8 in the new frame", 0.05)
	t.check_almost_eq(_h(small[0], 8, 8), painted, "so the stroke stays at world 8", 0.15)
	t.check_almost_eq(_h(small[0], 4, 4), _h(relaod[0], 4, 4),
		"and it reads the same as the 128 m scene 4 m out", 0.15)
	t.check_almost_eq(_h(small[0], 0, 0), 0.0, "the 4 m offset it used to land on is empty", 0.01)
	var footprint: Rect2 = sl.get_content_world_rect()
	t.check_almost_eq(footprint.position.x, 3.0, "the content footprint kept its world position", 1.1)
	t.check_almost_eq(footprint.size.x, 10.0, "and its world size", 1.1)
	# It is a real resample: saving the small scene again records the size it now lives at, and a
	# reload into the same size is a plain restore.
	t.check_eq(small[0].save_paint(), OK, "the resampled scene saves")
	var resaved: Dictionary = TerrainPaintBundle.load_from_file(path).get_section("s").get(uid, {})
	t.check_almost_eq(float(resaved.get("terrain_size", 0.0)), 64.0,
		"the resave records the 64 m authoring size", 0.001)
	var again := _reload_gen(path, "s", uid, 64, 64.0)
	t.check_eq(again[0]._paint.resampled_bundles, 0, "a second load at 64 m resamples nothing")
	t.check_almost_eq(_h(again[0], 8, 8), painted, "and the stroke is still there", 0.15)

	# A bundle written BEFORE the authoring header existed (format v1, no `terrain_size` /
	# `paint_grid`): it still loads, keeps today's rect-verbatim behaviour, and is announced once.
	# The fixture is built here as data - no old file is shipped in the repo.
	var v1_path := "user://terrainy_x4_size_v1.tpaint"
	_rm(v1_path)
	var v1_image: Image = rl.get_data()
	var v1_record := {
		"name": "L", "kind": int(TerrainPaintLayer.PaintKind.HEIGHT_DELTA),
		"revision": revision_after_resample, "width": v1_image.get_width(),
		"height": v1_image.get_height(), "format": v1_image.get_format(),
		"data": v1_image.get_data(), "content_rect": rl.content_rect,
		"params": {"opacity": 1.0, "texture_layer_index": 0, "smooth_radius": 3.0},
	}
	t.check(not v1_record.has("terrain_size"), "the v1 fixture really has no authoring size")
	_write_v1_bundle(v1_path, {"s": {uid: v1_record}})
	var legacy_bundle := TerrainPaintBundle.from_bytes(FileAccess.get_file_as_bytes(v1_path))
	t.check(legacy_bundle != null, "a format-1 bundle still parses")
	var old := _reload_gen(v1_path, "s", uid, 64, 64.0)
	var ol: TerrainPaintLayer = old[1]
	t.check_eq(old[0]._paint.legacy_bundles, 1, "and the load reports it as a legacy record")
	t.check_eq(old[0]._paint.resampled_bundles, 0, "legacy records are not resampled")
	t.check_eq(ol.content_rect, rl.content_rect, "the content rect is restored verbatim")
	t.check_almost_eq(_h(old[0], 4, 4), 2.0, "so the stroke lands 4 m from where it was painted", 0.1)
	t.check_almost_eq(_h(old[0], 8, 8), 0.0, "and world 8 reads nothing", 0.01)
	_rm(v1_path)
	_rm(path)

# =================================================================================================
# X4-22 — a stroke during an in-flight rebuild
# =================================================================================================

## X4-22 — a stroke during an in-flight rebuild.
##
## Binding: a built generator, a field edit that starts a threaded rebuild, one `_process` so the
## compose is genuinely in flight (`is_rebuilding()`), THEN a height and a texture stroke while it
## runs. `notify_paint_rect_changed` repaints the touched region locally and bumps the paint epoch;
## `apply_composition` drops the in-flight job whose `paint_epoch` no longer matches and composes
## again (terrain_generator.gd:982-987).
## Broken shape: if the stale job were committed it would overwrite the local repaint (the stroke
## vanishes until the next edit); if the epoch bump did not also invalidate the paint signature the
## planes would stay those of the pre-stroke compose.
func test_x4_22_stroke_during_an_in_flight_rebuild() -> void:
	var grass := _texture_layer("grass")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 0
	var field := _whole(3.0)
	build(gen, [field])
	t.check_almost_eq(_h(gen, 0, 0), 3.0, "the first rebuild landed", 0.01)

	field.profile_height = 6.0
	step(gen)
	t.check(gen.is_rebuilding(), "a rebuild is in flight")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, -8), 5.0, 2.0)])
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(-8, 0, 8), 5.0, 1.0)])
	t.check(gen.is_rebuilding(), "and still in flight while the strokes land")
	t.check(settle(gen), "settled")
	t.check_almost_eq(_h(gen, 8, -8), 8.0, "the stroke survived the rebuild it raced against (6 m field + 2 m)", 0.1)
	t.check_almost_eq(_h(gen, 0, 0), 6.0, "and the field edit that started it also landed", 0.05)
	var p := _grid_texel_of(gen, -8.0, 8.0)
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 1.0,
		"the planes belong to the post-stroke compose, not the one the stroke raced", 0.03)

	# A fresh full rebuild reproduces the same state: the local repaint and the compose agree.
	gen.force_rebuild()
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 8, -8), 8.0, "a full rebuild keeps the stroke", 0.05)
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 1.0, "and the claim", 0.03)

# =================================================================================================
# X4-23 — undo/redo of a stroke x revision x plane content
# =================================================================================================

## X4-23 — undo/redo of a stroke x `revision` x the claim plane.
##
## Binding: a TEXTURE stroke, then the undo path the editor uses - `copy_rect` before the stroke,
## `paste_rect` to undo, `paste_rect` again to redo (paint_layer.gd:354-372). Each paste goes through
## `commit_data()` (revision +1) and `notify_paint_rect_changed`, which for a TEXTURE layer rebuilds
## the planes for the touched region.
## Broken shape: an undo that restored the pixels without committing would keep the old signature and
## the plane would keep the stroke until the next full rebuild; a redo that pasted the image without
## the stored content rect would leave `has_data()` false and the layer would drop out of the paint
## stage entirely.
func test_x4_23_undo_redo_of_a_stroke_revision_and_plane() -> void:
	var grass := _texture_layer("grass")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [grass])
	var tex := _add_paint(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	tex.texture_layer_index = 0
	build(gen)
	var full := Rect2i(Vector2i.ZERO, tex.get_data().get_size())
	var before := tex.copy_rect(full)
	var content_before := tex.content_rect
	var revision_before := tex.revision
	var p := _grid_texel_of(gen, 4.0, 4.0)

	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(4, 0, 4), 5.0, 1.0)])
	var after := tex.copy_rect(full)
	var content_after := tex.content_rect
	t.check_eq(tex.revision, revision_before + 1, "the stroke bumped the revision")
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 1.0, "the stroke claims the texel", 0.02)

	tex.paste_rect(before, Vector2i.ZERO, content_before)
	t.check_eq(tex.revision, revision_before + 2, "undo committed one revision")
	t.check(not tex.has_data(), "undo emptied the content rect")
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 0.0, "and the plane texel is empty again", 0.01)

	tex.paste_rect(after, Vector2i.ZERO, content_after)
	t.check_eq(tex.revision, revision_before + 3, "redo committed the third revision")
	t.check_eq(tex.content_rect, content_after, "redo restored the content rect")
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 1.0, "and the claim is back", 0.02)
	gen.rebuild_now()
	t.check_almost_eq(_plane_texel(gen, 0, p.x, p.y), 1.0, "a full rebuild agrees with the redone plane", 0.02)

# =================================================================================================
# X4-24 — a stroke across a chunk border x a LOD change afterwards
# =================================================================================================

## X4-24 — a stroke across a chunk border x a LOD level change afterwards.
##
## Binding: 64 cells over 64 m with `chunk_size = 32`, so four chunks meet at the world origin; a
## 6 m raise centred on that corner covers all four. The stroke's local repaint is a single grid rect
## that spans the border, so the border samples must carry one continuous value, and a LOD 1 rebuild of
## two chunks afterwards must still take its heights from the same (painted) map.
## Broken shape: a repaint that recomposed per chunk (or clipped the region at the chunk border) would
## leave a step exactly at x = 0 / z = 0 - a 2 m stroke with a 0 m neighbour on the other side; a mesh
## built from a stale heightmap would show the pre-stroke terrain at the border after the LOD change.
func test_x4_24_stroke_across_a_chunk_border_then_a_lod_change() -> void:
	var gen := make_generator(64, 64.0)
	gen.chunk_size = 32
	var layer := _add_paint(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "L")
	build(gen)
	t.check_eq(gen.get_chunk_manager().chunks.size(), 4, "four 32 m chunks")
	var rect := gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	var world_rect := PaintStage.paint_rect_to_world(rect, layer.grid_size(), gen.get_terrain_world_rect())
	t.check(world_rect.position.x < 0.0 and world_rect.end.x > 0.0, "the stroke rect crosses x = 0")
	t.check(world_rect.position.y < 0.0 and world_rect.end.y > 0.0, "and z = 0")

	# Continuity across the corner: the flat stroke covers a 6 m disc, so every sample within 5 m of
	# the origin is 2 m on BOTH sides of x = 0 and z = 0, with no step at the border.
	var worst_step := 0.0
	for i in range(-4, 5):
		worst_step = maxf(worst_step, absf(_h(gen, 0.0, float(i)) - _h(gen, 1.0, float(i))))
		worst_step = maxf(worst_step, absf(_h(gen, float(i), 0.0) - _h(gen, float(i), 1.0)))
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "the corner sample took the full stroke", 0.1)
	t.check(worst_step < 1e-6, "no step between the samples either side of a chunk border (worst %.8f)" % worst_step)
	t.check_almost_eq(_h(gen, -1, -1), 2.0, "and the far side of the corner is painted too", 0.1)
	t.check_almost_eq(_h(gen, -7, 0), 0.0, "outside the brush the terrain is untouched", 0.01)

	# LOD change after the stroke: two chunks coarsen, the map must not move.
	var coarse := []
	for key in [Vector2i(0, 0), Vector2i(1, 0)]:
		var chunk = gen.get_chunk_manager().chunks[key]
		chunk.lod_level = 1
		gen.get_chunk_manager().mark_dirty(chunk)
		coarse.append(key)
	gen.rebuild_now()
	t.check_eq(gen.get_chunk_manager().chunks[Vector2i(0, 0)].lod_level, 1, "one chunk is at LOD 1")
	t.check_eq(gen.get_chunk_manager().chunks[Vector2i(1, 1)].lod_level, 0, "its diagonal neighbour is still LOD 0")
	t.check_almost_eq(_h(gen, 0, 0), 2.0, "the composed map did not move through the LOD change", 0.1)

	# And the coarse mesh carries the painted heights at the shared border.
	var border := 0
	var worst := 0.0
	for key in coarse:
		var chunk = gen.get_chunk_manager().chunks[key]
		var mesh: ArrayMesh = chunk.mesh_instance.mesh
		if mesh == null:
			continue
		var arrays: Array = mesh.surface_get_arrays(0)
		var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var origin: Vector3 = chunk.root.position
		for i in vertices.size():
			var world: Vector3 = origin + vertices[i]
			if absf(world.x) > 0.001:
				continue
			border += 1
			worst = maxf(worst, absf(world.y - _h(gen, 0.0, world.z)))
	t.check(border > 0, "the LOD 1 mesh has vertices on the border (%d)" % border)
	t.check(worst < 0.02, "and their heights match the painted map (worst %.4f m)" % worst)
