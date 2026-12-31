extends "res://addons/terrainy/tests/framework/test_case.gd"

## Deep regression: the paint stack (`TerrainPaintLayer`, brush ops) and the `.tpaint` bundle.
##
## Every claim here is asserted through an observable effect (composed height, weight-plane
## texels, layer image bytes, bundle file bytes, revision/uid values) - never by writing a
## property and reading it back.

const PaintStamper = preload("res://addons/terrainy/gen/paint/paint_stamper.gd")
const PaintController = preload("res://addons/terrainy/gen/paint/paint_controller.gd")
const ControlMaps = preload("res://addons/terrainy/gen/build/control_maps.gd")

# --- helpers -------------------------------------------------------------------------------

func _gen_with_layer(kind: int, children: Array = [], configure: Callable = Callable()) -> Array:
	var gen := make_generator(64, 64.0, configure)
	var layer := TerrainPaintLayer.new()
	layer.name = "L"
	layer.kind = kind
	gen.add_child(layer)
	build(gen, children)
	return [gen, layer]

func _layer(name: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = name
	return l

## Claim-plane texel (R channel) at a world XZ.
func _plane_value(gen: TerrainGenerator, index: int, x: float, z: float) -> float:
	var planes := gen.get_weight_planes()
	if planes.is_empty():
		return -1.0
	var img: Image = planes["claims"][index]
	var w := gen.get_terrain_world_rect()
	var s := img.get_size()
	var px := Vector2i(
		clampi(int((x - w.position.x) / w.size.x * s.x), 0, s.x - 1),
		clampi(int((z - w.position.y) / w.size.y * s.y), 0, s.y - 1))
	return img.get_pixelv(px).r

func _plane_size(gen: TerrainGenerator) -> int:
	var planes := gen.get_weight_planes()
	if planes.is_empty() or (planes["claims"] as Array).is_empty():
		return -1
	return (planes["claims"][0] as Image).get_width()

## Max |value| of a paint layer's data image.
func _layer_max(layer: TerrainPaintLayer) -> float:
	var mx := 0.0
	for v in layer.get_float_data():
		mx = maxf(mx, absf(v))
	return mx

func _rm(path: String) -> void:
	var abs := ProjectSettings.globalize_path(path)
	if FileAccess.file_exists(abs):
		DirAccess.remove_absolute(abs)

# --- kind / enabled / opacity / mask ---------------------------------------------------------

## `kind` decides the data format and which stage-5 branch consumes the layer. Switching it
## reallocates the image (`_data = null` + `_ensure_data()`), so the old stroke cannot survive -
## assert the format and the terrain, not the member.
func test_kind_switch_reallocates_the_data_and_drops_the_stroke() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_RF, "delta layers are FORMAT_RF")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 3.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "stroke applied", 0.1)
	layer.kind = TerrainPaintLayer.PaintKind.TEXTURE
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_R8, "texture layers are FORMAT_R8")
	t.check(not layer.has_data(), "kind switch drops the stored stroke")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the dropped stroke no longer shapes the terrain", 0.01)
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_RGF, "absolute layers are FORMAT_RGF")
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	t.check_eq(layer.get_data().get_format(), Image.FORMAT_RF, "back to RF")

## `enabled = false` excludes the layer from the snapshot set (`terrain_generator.gd:835`), so a
## rebuild composes without it and the stroke disappears from the surface - the data survives.
func test_disabled_layer_is_excluded_from_the_compose() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "painted", 0.1)
	layer.enabled = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "disabled layer contributes nothing", 0.01)
	t.check(layer.has_data(), "the pixel data is kept while disabled")
	layer.enabled = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "re-enabling restores the stroke", 0.1)

## `opacity` is clamped to 0..1 by its setter and `PaintStage._apply_layer` early-returns at
## `opacity <= 0`, so 0 and 1 are the two ends of a lerp against the procedural height.
func test_opacity_clamps_and_zero_disables_the_layer() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	layer.opacity = 5.0
	t.check_eq(layer.opacity, 1.0, "opacity clamps to 1")
	layer.opacity = -2.0
	t.check_eq(layer.opacity, 0.0, "opacity clamps to 0")
	layer.opacity = 1.0
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "full opacity adds the whole stroke", 0.1)
	layer.opacity = 0.25
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.5, "quarter opacity adds a quarter of the stroke", 0.05)
	layer.opacity = 0.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "opacity 0 removes the layer's contribution", 0.01)

## `mask` multiplies the per-pixel blend weight (`paint_stage.gd:83`); `invert_mask` flips it in
## `make_snapshot`. Two strokes, one inside and one outside a rectangle mask.
func test_mask_gates_the_stroke_and_invert_mask_flips_it() -> void:
	var mask := TerrainMaskRegion.new()
	mask.shape = 2  # Rectangle
	mask.size = Vector2(16, 64)
	mask.offset = Vector2(-8, 0)  # covers x in [-16, 0]
	mask.falloff = null
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	layer.mask = mask
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-8, 0, 0), 4.0, 2.0)])
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 0), 4.0, 2.0)])
	t.check_almost_eq(h_at(gen, -8, 0), 2.0, "stroke inside the mask applied", 0.15)
	t.check_almost_eq(h_at(gen, 8, 0), 0.0, "stroke outside the mask is gated out", 0.05)
	layer.invert_mask = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -8, 0), 0.0, "inverted mask drops the inside stroke", 0.05)
	t.check_almost_eq(h_at(gen, 8, 0), 2.0, "inverted mask lets the outside stroke through", 0.15)

# --- texture_layer_index --------------------------------------------------------------------

## `texture_layer_index` is append-only: a painted layer keeps its palette index when a layer is
## appended to the palette (the documented "append new layers, never insert" rule).
func test_texture_layer_index_survives_appending_a_palette_layer() -> void:
	var a := _layer("a")
	var b := _layer("b")
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [a, b])
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	paint.texture_layer_index = 1
	gen.add_child(paint)
	build(gen)
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 1.0)])
	t.check_almost_eq(_plane_value(gen, 1, 0, 0), 1.0, "paint landed on palette layer 1", 0.01)
	var c := _layer("c")
	gen.texture_layers = [a, b, c]
	gen.rebuild_now()
	t.check_eq(gen.get_palette().size(), 3, "palette grew to 3")
	t.check_almost_eq(_plane_value(gen, 1, 0, 0), 1.0, "index 1 still holds the paint", 0.01)
	t.check_almost_eq(_plane_value(gen, 0, 0, 0), 0.0, "layer 0 untouched")
	t.check_almost_eq(_plane_value(gen, 2, 0, 0), 0.0, "the appended layer is untouched")
	# The stroke follows the layer resource it was painted for, not the slot: inserting in front
	# moves the index and leaves the paint on `b`.
	t.check(gen.get_palette()[1] == b, "palette index 1 is layer b")
	t.check(paint.texture_layer == b, "the paint layer is bound to b")
	gen.texture_layers = [c, a, b]
	gen.rebuild_now()
	t.check(gen.get_palette()[1] == a, "inserting at the front shifts the palette")
	t.check_eq(paint.resolved_texture_index(), 2, "b moved to slot 2")
	t.check_almost_eq(_plane_value(gen, 2, 0, 0), 1.0, "so the paint is still on b (slot 2)", 0.01)
	t.check_almost_eq(_plane_value(gen, 1, 0, 0), 0.0, "and layer a, which took slot 1, is clean", 0.01)

## An index past the palette is refused at stroke time: one error, no pixels, no revision.
func test_texture_layer_index_past_the_palette_is_refused() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [_layer("only")])
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	paint.texture_layer_index = 5
	gen.add_child(paint)
	build(gen)
	var revision := paint.revision
	var rect := gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 1.0)])
	t.check_eq(rect, Rect2i(), "the stroke is refused (no touched rect)")
	t.check_eq(paint.revision, revision, "and it did not commit a revision")
	t.check(not paint.has_data(), "nothing was painted into the layer")
	t.check_eq(paint_of(gen).refused_strokes, 1, "the refusal is counted once")
	t.check_eq(_plane_size(gen), gen.get_grid().samples, "planes stay on the composition grid")
	t.check_almost_eq(_plane_value(gen, 0, 0, 0), 0.0, "the only palette layer stays unpainted")

# --- smooth_radius --------------------------------------------------------------------------

## `smooth_radius` is the blur radius in metres: a wide radius pulls height across the cliff
## from further away than a narrow one. Probes sit 3 m outside the cliff, inside the stroke.
func test_smooth_radius_widens_the_smoothed_band() -> void:
	var narrow := _smooth_cliff_probe(0.6)
	var wide := _smooth_cliff_probe(10.0)
	t.check(narrow < 0.6, "narrow radius leaves the 3 m probe near the cliff value (%.2f)" % narrow)
	t.check(wide > 2.0, "wide radius pulls height across 3 m (%.2f)" % wide)
	t.check(wide > narrow + 1.0, "a larger smooth_radius smooths a wider band")

func _smooth_cliff_probe(radius_m: float) -> float:
	var cliff := make_field(10.0, Vector2(30, 30))
	cliff.region_shape = TerrainTypes.RegionShape.RECTANGLE
	cliff.domain_falloff = null
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.SMOOTH, [cliff])
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	layer.smooth_radius = radius_m
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(15, 0, 0), 14.0, 1.0)])
	return h_at(gen, 18, 0)

# --- layer_uid / revision -------------------------------------------------------------------

## `layer_uid` is the bundle key: generated once per layer, unique, and storage-only (hidden in
## the editor but serialized with the scene).
func test_layer_uid_is_generated_unique_and_storage_only() -> void:
	var a := TerrainPaintLayer.new()
	var b := TerrainPaintLayer.new()
	t.check(not a.layer_uid.is_empty(), "uid generated on construction")
	t.check_eq(a.layer_uid.length(), 16, "uid is 16 hex chars")
	t.check(a.layer_uid != b.layer_uid, "two layers get different uids")
	var usage := -1
	for p in a.get_property_list():
		if p["name"] == "layer_uid":
			usage = int(p["usage"])
	t.check(usage >= 0, "layer_uid is an exported property")
	t.check((usage & PROPERTY_USAGE_STORAGE) != 0, "layer_uid is stored")
	t.check((usage & PROPERTY_USAGE_EDITOR) == 0, "layer_uid is hidden from the inspector")
	a.free()
	b.free()

## `revision` is the invalidation key: one bump per stroke batch, none for an unrelated rebuild,
## one per parameter commit, and never on a bundle load (which restores the stored revision).
func test_revision_counts_only_real_edits() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	var r0 := layer.revision
	gen.rebuild_now()
	t.check_eq(layer.revision, r0, "an idle rebuild does not bump the revision")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 1.0)])
	t.check_eq(layer.revision, r0 + 1, "one stroke batch is one revision")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 1.0),
		stamp(BrushStamp.StrokeOp.RAISE, Vector3(4, 0, 4), 6.0, 1.0)])
	t.check_eq(layer.revision, r0 + 2, "a two-stamp batch is still one revision")
	layer.opacity = 0.75
	t.check_eq(layer.revision, r0 + 3, "a parameter commit bumps the revision")
	# Conservative invalidation: the setters do not compare, so a no-op assignment still bumps and
	# still changes the compose signature.
	layer.opacity = 0.75
	t.check_eq(layer.revision, r0 + 4, "an identical assignment bumps the revision too")

## `get_float_channels` caches per revision (`paint_layer.gd:185`): data written behind the
## layer's back is invisible until `commit_data()` - which is why every writer must bump.
func test_data_written_without_a_revision_bump_stays_invisible() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 6.0, 2.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "painted", 0.1)
	layer.get_data().fill(Color(0, 0, 0, 0))
	var stale := layer.revision
	gen.rebuild_now()
	t.check_eq(layer.revision, stale, "raw image write bumped nothing")
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "the cached float view still reports the old stroke", 0.1)
	layer.commit_data()
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "bumping the revision makes the edit visible", 0.01)

# --- paint_layer_grid -----------------------------------------------------------------------

## `paint_layer_grid` is the paint canvas: one canvas pixel is the quantum of every painted
## transition. The same radius-6 disc covers 12 canvas pixels on a 4 m canvas (256 m terrain,
## 64 px - the setter clamps to 64..8192) and 112 on a 1 m canvas, and the claim plane ramps the
## edge over one canvas pixel. That is the documented "I can see the cells" artefact, independent
## of the terrain's own cell size (1 m in both runs).
##
## On the 4 m canvas the disc is 1.5 px in radius, so the deposit is the mean of the falloff over
## each canvas pixel's footprint (IX28): the disc carries its area into the 12 pixels it partly
## covers instead of dropping the whole thing into the 4 pixels that happen to contain a centre, and
## the edge ramp is that much wider (6.75 m instead of the 2.x m a centre-sampled block produced).
func test_paint_layer_grid_quantises_the_layer_transition() -> void:
	var coarse := _stripe_disc(256, 256.0, 64)   # 4 m per paint px, 1 m terrain cells
	var fine := _stripe_disc(64, 64.0, 64)       # 1 m per paint px
	var gen_c: TerrainGenerator = coarse[0]
	var gen_f: TerrainGenerator = fine[0]
	t.check_eq(gen_c.get_grid().cell, 1.0, "terrain cell size is 1 m in both runs")
	var px_c := _painted_px(coarse[1])
	var px_f := _painted_px(fine[1])
	t.check_eq(px_c, 12, "4 m canvas: the 6 m disc covers 12 of the 16 canvas pixels' footprints")
	t.check_eq(px_f, 112, "1 m canvas: the same disc covers 112 canvas px (a 6 m circle at 1 m)")
	var ramp_c := _ramp_width(gen_c)
	var ramp_f := _ramp_width(gen_f)
	t.check(ramp_c > 4.0 and ramp_c <= 8.0, "4 m canvas ramps the edge over most of a 4 m block (%.2f m)" % ramp_c)
	t.check(ramp_f > 0.4 and ramp_f <= 1.5, "1 m canvas ramps it over one 1 m pixel (%.2f m)" % ramp_f)
	t.check(ramp_c > ramp_f * 3.0, "the artefact scales with the canvas block (%.2f vs %.2f m)" % [ramp_c, ramp_f])
	t.check_almost_eq(_plane_value(gen_c, 0, 0.5, 0.0), 1.0, "block centre painted", 0.01)
	# The canvas pixel that the disc only clips carries the sliver it covers - the block boundary is
	# the disc's edge, not the pixel centre grid.
	t.check_almost_eq(_plane_value(gen_c, 0, 5.5, 0.0), 0.286,
		"the pixels the disc clips past the block carry the clipped part", 0.02)
	t.check_almost_eq(_plane_value(gen_c, 0, 9.5, 0.0), 0.0, "beyond the disc nothing is painted", 0.01)

## A radius-6 TEXTURE disc on a generator whose paint canvas is `grid_px` wide.
func _stripe_disc(resolution: int, size: float, grid_px: int) -> Array:
	var gen := make_generator(resolution, size, func(g: TerrainGenerator): g.paint_layer_grid = grid_px)
	gen.texture_layers = [_layer("only")]
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen.add_child(paint)
	build(gen)
	t.check_eq(paint.get_data().get_width(), grid_px, "the paint canvas is paint_layer_grid px")
	t.check_almost_eq(gen.get_terrain_world_rect().size.x / float(paint.grid_size()), size / float(grid_px),
		"one paint px covers size/grid metres")
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 6.0, 1.0)])
	return [gen, paint]

## Non-zero pixels of a layer image - the painted footprint in canvas pixels.
func _painted_px(layer: TerrainPaintLayer) -> int:
	var n := 0
	for v in layer.get_float_data():
		if absf(v) > 0.001:
			n += 1
	return n

## Width (m) of the claim-plane transition from full to empty along +X.
func _ramp_width(gen: TerrainGenerator) -> float:
	var first := -1.0
	var last := -1.0
	var x := 0.0
	while x <= 13.0:
		var v := _plane_value(gen, 0, x, 0.0)
		if v < 0.99 and first < 0.0:
			first = x
		if v > 0.01:
			last = x
		x += 0.25
	return last - first

## Changing `paint_layer_grid` with painted data resamples every layer (`_on_sizing_changed` ->
## `PaintController.resample`) instead of dropping it, so the stroke stays at its world position.
func test_paint_layer_grid_change_resamples_the_stroke() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	t.check_eq(layer.get_data().get_width(), 128, "canvas follows make_generator's 128")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	t.check_almost_eq(h_at(gen, 8, 8), 2.0, "painted", 0.1)
	gen.paint_layer_grid = 256
	gen.rebuild_now()
	t.check_eq(layer.get_data().get_width(), 256, "the canvas was resampled to the new grid")
	t.check_almost_eq(h_at(gen, 8, 8), 2.0, "the stroke keeps its world position", 0.3)
	t.check_almost_eq(h_at(gen, 24, 24), 0.0, "and its extent", 0.05)

## The claim/modulation planes are built at `min(texture_array_size, grid.samples)`
## (`control_maps.gd:41`): the grid caps the default array size, and a small array size caps the
## grid. Both ends are asserted here.
func test_plane_size_is_the_min_of_array_size_and_grid_samples() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.texture_layers = [_layer("only")]
		g.texture_array_size = 256)
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen.add_child(paint)
	build(gen)
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 1.0)])
	var samples: int = gen.get_grid().samples
	t.check_eq(_plane_size(gen), samples, "the composition grid caps a 256 px array on %d samples" % samples)
	gen.texture_array_size = 16
	gen.rebuild_now()
	t.check_eq(_plane_size(gen), 16, "a 16 px array caps the plane size")
	t.check_almost_eq(_plane_value(gen, 0, 0, 0), 1.0, "the paint survives the coarser plane", 0.01)
	t.check_eq(ControlMaps.plane_size_for(gen.get_grid(), gen.composition_context(gen.get_grid())["paint_snapshots"],
			1, gen.paint_layer_grid, 16), 16, "plane_size_for agrees")

## `ControlMaps.plane_size_for` documents min(texture_array_size, grid.samples), and the full
## rebuild path passes the array size (`rebuild_controller.gd:338`). The stroke path
## (`TerrainGenerator._update_planes_region:1385`) calls `ControlMaps.build(...)` without it, and
## `plane_size_for` then falls back to `paint_layer_grid` - so the plane set is re-created at the
## paint canvas size whenever the documented size changes. Both directions are pinned here: finer
## than the contract (array 16 on 65 samples) and coarser (array 100 on 129 samples, paint grid 64,
## which is the demo-scale direction: 2048 array over 4097 samples, 1024 paint grid).
func test_plane_size_after_a_texture_stroke_matches_the_documented_min() -> void:
	var fine := _plane_after_a_stroke(64, 64.0, 16, 128)
	var gen_f: TerrainGenerator = fine[0]
	t.check_eq(fine[3], gen_f.get_grid().samples, "before any texture paint the planes follow the grid")
	t.check_eq(fine[1], 16,
		"the stroke path builds the planes at min(texture_array_size, samples) = 16 px")
	t.check_eq(fine[1], fine[2], "the stroke path and a full rebuild agree")
	var coarse := _plane_after_a_stroke(128, 128.0, 100, 64)
	var gen_c: TerrainGenerator = coarse[0]
	t.check_eq(coarse[3], gen_c.get_grid().samples, "before any texture paint the planes follow the grid")
	t.check_eq(coarse[1], 100,
		"the stroke path uses texture_array_size (100 px), not the 64 px canvas")
	t.check_eq(coarse[1], coarse[2], "the stroke path and a full rebuild agree")
	# The array may also be *larger* than the grid: then the grid is the cap. Passing the array size
	# as `size_override` (the bug this pins) built 256 px planes over 65 samples.
	var capped := _plane_after_a_stroke(64, 64.0, 256, 128)
	var gen_cap: TerrainGenerator = capped[0]
	t.check_eq(capped[3], gen_cap.get_grid().samples, "before the stroke the planes follow the grid")
	t.check_eq(capped[1], gen_cap.get_grid().samples,
		"a 256 px array over %d samples still builds %d px planes" % [
			gen_cap.get_grid().samples, gen_cap.get_grid().samples])
	t.check_eq(capped[1], capped[2], "and matches a full rebuild")

## The claim plane must keep its world position when `texture_array_size` caps the composition grid
## (min(array, samples)): the claim path used the plane pixel index as a grid sample index whenever
## the plane was neither the paint canvas nor the grid, so a 2048 px plane over 4097 samples halved
## every coordinate and the demo's volcano claim landed ~600 m away (or vanished entirely).
func test_claim_planes_keep_their_world_position_when_the_array_caps_the_grid() -> void:
	var rock := _layer("Rock")
	var gen := make_generator(128, 128.0, func(g: TerrainGenerator):
		g.texture_layers = [rock]
		g.texture_array_size = 64
		# 512, not 16: `paint_layer_grid` clamps to 64..8192, and a 64 px canvas would equal the
		# 64 px array and take the *paint grid* branch instead of the buggy one.
		g.paint_layer_grid = 512)
	var field := TerrainFieldNode.new()
	field.profile_height = 10.0
	field.region_size = Vector2(24, 24)
	field.position = Vector3(40, 0, -30)
	field.domain_falloff = null
	var contribution := TerrainySurfaceContribution.new()
	contribution.texture_layer = rock
	contribution.mode = TerrainySurfaceContribution.Mode.REPLACE
	var typed: Array[TerrainySurfaceContribution] = [contribution]
	field.surface_contributions = typed
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen.add_child(paint)
	build(gen, [field])
	# A texture stroke is what makes `plane_size_for` return the array cap (64) instead of the grid.
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(60, 0, 60), 4.0, 1.0)])
	t.check_eq(_plane_size(gen), 64, "the 64 px array caps the %d sample grid" % gen.get_grid().samples)
	t.check_almost_eq(_plane_value(gen, 0, 40.0, -30.0), 1.0,
		"the claim covers the field's own footprint", 0.1)
	t.check_almost_eq(_plane_value(gen, 0, 0.0, 0.0), 0.0,
		"and nothing at the origin, 40 m away", 0.1)

## [gen, plane size right after the stroke, plane size after a full rebuild, plane size before].
func _plane_after_a_stroke(resolution: int, size: float, array_size: int, grid_px: int) -> Array:
	var gen := make_generator(resolution, size, func(g: TerrainGenerator):
		g.texture_layers = [_layer("only")]
		g.texture_array_size = array_size
		g.paint_layer_grid = grid_px)
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen.add_child(paint)
	build(gen)
	var before := _plane_size(gen)
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 1.0)])
	var after := _plane_size(gen)
	gen.rebuild_now()
	return [gen, after, _plane_size(gen), before]

## The paint canvas belongs to the layer, not to the terrain grid: changing `terrain_resolution`
## must not resize or blur it (`terrain_resolution` never calls `_on_sizing_changed`).
func test_paint_canvas_is_independent_of_terrain_resolution() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(8, 0, 8), 5.0, 2.0)])
	t.check_almost_eq(h_at(gen, 8, 8), 2.0, "painted", 0.1)
	gen.terrain_resolution = 128
	gen.rebuild_now()
	t.check_eq(layer.get_data().get_width(), 128, "the canvas kept its own 128 px")
	t.check_almost_eq(gen.get_grid().cell, 0.5, "the terrain cell is now 0.5 m")
	t.check_almost_eq(h_at(gen, 8, 8), 2.0, "the stroke is unchanged", 0.1)
	# The export hint is 64..8192 and the setter enforces it.
	var fresh := TerrainGenerator.new()
	fresh.paint_layer_grid = 16
	t.check_eq(fresh.paint_layer_grid, 64, "paint_layer_grid clamps up to 64")
	fresh.paint_layer_grid = 100000
	t.check_eq(fresh.paint_layer_grid, 8192, "paint_layer_grid clamps down to 8192")
	fresh.free()

## A stroke commit only schedules the bundle write: nothing is written per stamp, and the write
## happens once the debounce has expired (`PaintController.poll` takes the clock explicitly).
func test_bundle_save_is_debounced_and_never_per_stamp() -> void:
	var path := "user://paint_debounce.tpaint"
	_rm(path)
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_bundle_path = path
	for i in 3:
		gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(i * 3, 0, 0), 3.0, 1.0)])
	t.check(not FileAccess.file_exists(path), "three strokes wrote nothing (never per stamp)")
	# The clock is an argument exactly so a test does not have to sleep.
	var controller = paint_of(gen)
	var due: int = Time.get_ticks_msec() + PaintController.PAINT_SAVE_DEBOUNCE_MS
	t.check(not controller.poll(due - 500), "a poll before the deadline does not save")
	t.check(not FileAccess.file_exists(path), "still no file")
	t.check(controller.poll(due + 1), "the poll after the deadline saves")
	t.check(FileAccess.file_exists(path), "the bundle appeared once the debounce expired")
	var bundle := TerrainPaintBundle.load_from_file(path)
	t.check(bundle != null and bundle.get_section(gen.paint_section).has(layer.layer_uid),
		"and it carries every stroke")
	_rm(path)

# --- bundle path / section ------------------------------------------------------------------

## `paint_bundle` is the resource reference the exporter follows: it supplies the path when
## `paint_bundle_path` is empty, an explicit path wins, and `save()` adopts the written bundle.
func test_paint_bundle_reference_supplies_the_path_and_is_adopted() -> void:
	var bundle := TerrainPaintBundle.new()
	bundle.take_over_path("user://paint_ref.tpaint")
	var gen := TerrainGenerator.new()
	gen.paint_bundle = bundle
	t.check_eq(gen.resolve_paint_bundle_path(), "user://paint_ref.tpaint",
		"the referenced bundle supplies the path")
	gen.paint_bundle_path = "user://paint_override.tpaint"
	t.check_eq(gen.resolve_paint_bundle_path(), "user://paint_override.tpaint",
		"the explicit override wins over the reference")
	gen.free()
	# Adoption: a save with a path but no bundle leaves the bundle reachable as a resource.
	var path := "user://paint_adopt.tpaint"
	_rm(path)
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen2: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen2.paint_bundle_path = path
	gen2.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 4.0, 1.0)])
	t.check_eq(gen2.save_paint(), OK, "bundle saved")
	t.check(gen2.paint_bundle != null, "the generator holds the bundle as a resource")
	if gen2.paint_bundle != null:
		t.check_eq(gen2.paint_bundle.resource_path, path, "with the written path (an export dependency)")
	_rm(path)

## One file, one section per generator: `paint_section` selects which section a generator loads,
## even when both sections use the same layer uid.
func test_paint_section_selects_a_subset_of_the_bundle() -> void:
	var path := "user://paint_sections.tpaint"
	_rm(path)
	var shared := "shared_uid_0001"
	var a := _paint_at(path, shared, Vector3(0, 0, 0), 2.0)
	var b := _paint_at(path, shared, Vector3(10, 0, 0), 3.0)
	t.check_eq(TerrainPaintBundle.load_from_file(path).sections.size(), 2, "two sections in one file")
	var from_a := _load_at(path, a.paint_section, shared)
	t.check_almost_eq(h_at(from_a, 0, 0), 2.0, "section A loads its own stroke", 0.1)
	t.check_almost_eq(h_at(from_a, 10, 0), 0.0, "section A does not load section B's stroke", 0.01)
	var from_b := _load_at(path, b.paint_section, shared)
	t.check_almost_eq(h_at(from_b, 10, 0), 3.0, "section B loads its own stroke", 0.1)
	t.check_almost_eq(h_at(from_b, 0, 0), 0.0, "section B does not load section A's stroke", 0.01)
	_rm(path)

func _paint_at(path: String, uid: String, pos: Vector3, amount: float) -> TerrainGenerator:
	var gen := make_generator()
	gen.paint_bundle_path = path
	var layer := TerrainPaintLayer.new()
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	build(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, pos, 4.0, amount)])
	gen.save_paint()
	return gen

func _load_at(path: String, section: String, uid: String) -> TerrainGenerator:
	var gen := make_generator()
	gen.paint_bundle_path = path
	gen.paint_section = section
	var layer := TerrainPaintLayer.new()
	layer.layer_uid = uid
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	gen.add_child(layer)
	spawn(gen)
	gen.rebuild_now()
	return gen

## `sections` is a plain dictionary: a section is one generator's layers, an empty one is erased.
func test_sections_dict_is_keyed_by_uid_and_erases_empty() -> void:
	var bundle := TerrainPaintBundle.new()
	t.check_eq(bundle.sections.size(), 0, "fresh bundle has no sections")
	t.check_eq(bundle.get_section("nope").size(), 0, "unknown section reads as an empty dictionary")
	bundle.set_section("a", {"uid1": {"kind": 0}})
	t.check_eq(bundle.get_section("a").size(), 1, "section stored")
	bundle.set_section("a", {})
	t.check_eq(bundle.sections.size(), 0, "an empty section is erased, not stored empty")

## Save -> load -> save must be byte-identical (the format is a deterministic zstd'd var dict).
func test_bundle_round_trip_is_byte_identical() -> void:
	var path := "user://paint_rt_a.tpaint"
	var path2 := "user://paint_rt_b.tpaint"
	_rm(path)
	_rm(path2)
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_bundle_path = path
	layer.opacity = 0.375
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(4, 0, -4), 5.0, 2.5)])
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.LOWER, Vector3(-6, 0, 6), 3.0, 1.25)])
	t.check_eq(gen.save_paint(), OK, "saved")
	var first := FileAccess.get_file_as_bytes(path)
	var loaded := TerrainPaintBundle.load_from_file(path)
	t.check(loaded != null, "loaded")
	if loaded != null:
		t.check_eq(loaded.save_to_file(path2), OK, "re-saved")
		var second := FileAccess.get_file_as_bytes(path2)
		t.check_eq(first.size(), second.size(), "same byte length")
		t.check(first == second, "save -> load -> save is byte-identical")
		# Parameters and pixels survive, not just the section keys.
		var record: Dictionary = loaded.get_section(gen.paint_section)[layer.layer_uid]
		t.check_eq(int(record["kind"]), int(TerrainPaintLayer.PaintKind.HEIGHT_DELTA), "kind stored")
		t.check_eq(int(record["revision"]), layer.revision, "revision stored")
		t.check_almost_eq(float(record["params"]["opacity"]), 0.375, "opacity stored")
		t.check_eq(TerrainPaintBundle.image_from_record(record).get_data(), layer.get_data().get_data(),
			"pixel bytes survive the round trip")
	_rm(path)
	_rm(path2)

## A bundle written by an older scene may carry records without the newer keys. Missing
## `content_rect` must be recomputed and missing `params` must not abort the load.
func test_legacy_record_without_newer_keys_loads() -> void:
	var path := "user://paint_legacy.tpaint"
	_rm(path)
	var image := Image.create(8, 8, false, Image.FORMAT_RF)
	image.fill(Color(0.5, 0, 0, 1))
	var record := {
		"name": "Old", "kind": int(TerrainPaintLayer.PaintKind.HEIGHT_DELTA), "revision": 7,
		"width": 8, "height": 8, "format": Image.FORMAT_RF, "data": image.get_data(),
	}
	var bundle := TerrainPaintBundle.new()
	bundle.sections = {"legacy_section": {"legacy_uid": record}}
	t.check_eq(bundle.save_to_file(path), OK, "legacy bundle written")
	var loaded := TerrainPaintBundle.load_from_file(path)
	t.check(loaded != null, "legacy bundle parses")
	if loaded != null:
		var back: Dictionary = loaded.get_section("legacy_section").get("legacy_uid", {})
		t.check_eq(back.size(), 7, "record loaded with every stored key")
		t.check(not back.has("params"), "the legacy record really has no params key")
		var img := TerrainPaintBundle.image_from_record(back)
		t.check(img != null and img.get_data() == image.get_data(), "pixel bytes unchanged")
		var gen := make_generator()
		gen.paint_bundle_path = path
		gen.paint_section = "legacy_section"
		var layer := TerrainPaintLayer.new()
		layer.layer_uid = "legacy_uid"
		layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
		gen.add_child(layer)
		spawn(gen)
		gen.rebuild_now()
		t.check(layer.has_data(), "the legacy record loads into the layer")
		t.check_eq(layer.revision, 7, "with its stored revision")
		t.check_almost_eq(h_at(gen, 0, 0), 0.5, "and paints the terrain", 0.01)
	_rm(path)

## The shipped demo bundle is real legacy paint data: it must parse, and nothing here writes it.
func test_shipped_demo_bundle_parses_read_only() -> void:
	var path := "res://addons/terrainy/demo/terrainy_demo_terrainy.tpaint"
	if not FileAccess.file_exists(path):
		t.skip("no shipped demo bundle")
		return
	var before := FileAccess.get_file_as_bytes(path)
	var bundle := TerrainPaintBundle.load_from_file(path)
	t.check(bundle != null, "the shipped .tpaint parses")
	t.check_eq(FileAccess.get_file_as_bytes(path), before, "reading the bundle left the file untouched")
	if bundle != null:
		for key in bundle.sections.keys():
			var section: Dictionary = bundle.sections[key]
			for uid in section.keys():
				var img := TerrainPaintBundle.image_from_record(section[uid])
				t.check(img != null, "record %s decodes to an image" % uid)

## A generator with no path, no bundle and no scene has nowhere to save: the error, not a
## silently dropped stroke, is the contract.
func test_save_without_a_location_is_err_unconfigured() -> void:
	var gen := TerrainGenerator.new()
	t.check_eq(gen.resolve_paint_bundle_path(), "", "no path resolves")
	t.check_eq(gen.save_paint(), ERR_UNCONFIGURED, "saving reports the missing location")
	gen.free()

# --- brush ops ------------------------------------------------------------------------------

## Every height op in `BrushStamp.StrokeOp` moves the composed height in its documented
## direction on a HEIGHT_DELTA layer.
func test_every_height_op_moves_the_height_in_its_direction() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-24, 0, 0), 4.0, 2.0)])
	t.check_almost_eq(h_at(gen, -24, 0), 2.0, "RAISE adds", 0.1)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.LOWER, Vector3(24, 0, 0), 4.0, 2.0)])
	t.check_almost_eq(h_at(gen, 24, 0), -2.0, "LOWER subtracts", 0.1)
	# FLATTEN pulls toward `value` (generator-local metres): v += (target - current).
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.FLATTEN, Vector3(-24, 0, 0), 4.0, 1.0, 5.0)])
	t.check_almost_eq(h_at(gen, -24, 0), 5.0, "FLATTEN moves toward the target", 0.15)
	# SET_VALUE lerps the layer value toward the target (delta value, not the surface).
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.SET_VALUE, Vector3(24, 0, 0), 4.0, 1.0, 1.5)])
	t.check_almost_eq(h_at(gen, 24, 0), 1.5, "SET_VALUE sets the stored value", 0.15)
	# STAMP_NOISE adds world-anchored noise (sign follows `erase`, magnitude |amount * noise|).
	var s = stamp(BrushStamp.StrokeOp.STAMP_NOISE, Vector3(0, 0, 24), 6.0, 1.0)
	var noise := FastNoiseLite.new()
	noise.seed = 7
	noise.frequency = 0.2
	s.noise = noise
	gen.paint_stamps(layer, [s])
	t.check(_layer_max(layer) > 1.5, "STAMP_NOISE wrote data (max %.2f)" % _layer_max(layer))
	t.check(absf(h_at(gen, 0, 24)) > 0.02, "and the surface moved")
	# SMOOTH pulls the pixel toward the local average: it flattens a cliff in a delta layer.
	var cliff := make_field(10.0, Vector2(30, 30))
	cliff.region_shape = TerrainTypes.RegionShape.RECTANGLE
	cliff.domain_falloff = null
	var pair2 := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA, [cliff])
	var gen2: TerrainGenerator = pair2[0]
	var layer2: TerrainPaintLayer = pair2[1]
	var before := absf(h_at(gen2, 14, 0) - h_at(gen2, 15, 0))
	gen2.paint_stamps(layer2, [stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(15, 0, 0), 10.0, 1.0)])
	var after := absf(h_at(gen2, 14, 0) - h_at(gen2, 15, 0))
	t.check(after < before * 0.6, "SMOOTH reduces the cliff step (%.2f -> %.2f, h(14)=%.2f h(15)=%.2f)"
		% [before, after, h_at(gen2, 14, 0), h_at(gen2, 15, 0)])

## The two weight ops fill their own plane and clamp at 1.
func test_every_weight_op_fills_its_plane() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [_layer("only")])
	var tex := TerrainPaintLayer.new()
	tex.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen.add_child(tex)
	var mask_layer := TerrainPaintLayer.new()
	mask_layer.name = "M"
	mask_layer.kind = TerrainPaintLayer.PaintKind.MASK
	gen.add_child(mask_layer)
	build(gen)
	gen.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 1.0)])
	t.check_almost_eq(_plane_value(gen, 0, 0, 0), 1.0, "TEXTURE raises the claim plane", 0.01)
	t.check_almost_eq(_plane_value(gen, 0, 20, 20), 0.0, "and only under the brush")
	gen.paint_stamps(mask_layer, [stamp(BrushStamp.StrokeOp.MASK, Vector3.ZERO, 5.0, 1.0)])
	t.check_eq(mask_layer.get_data().get_format(), Image.FORMAT_R8, "MASK layers are R8 coverage")
	t.check(_layer_max(mask_layer) > 0.9, "MASK raised the coverage image")
	# The MASK layer feeds TerrainMaskPaint: assert the consumer, not the image.
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = 4.0
	var m := TerrainMaskPaint.new()
	m.layer_name = "M"
	f.mask = m
	gen.add_child(f)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 4.0, "the painted mask lets the field act", 0.05)
	t.check_almost_eq(h_at(gen, 20, 20), 0.0, "outside the painted mask the field is gated out", 0.01)

## `erase` inverts the additive ops rather than removing a stroke.
func test_erase_inverts_the_additive_ops() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	var raise_erase = stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 5.0, 2.0)
	raise_erase.erase = true
	gen.paint_stamps(layer, [raise_erase])
	t.check_almost_eq(h_at(gen, 0, 0), -2.0, "erasing RAISE lowers", 0.1)
	var lower_erase = stamp(BrushStamp.StrokeOp.LOWER, Vector3(10, 0, 0), 5.0, 2.0)
	lower_erase.erase = true
	gen.paint_stamps(layer, [lower_erase])
	t.check_almost_eq(h_at(gen, 10, 0), 2.0, "erasing LOWER raises", 0.1)

## The falloff LUT is indexed with x = 1 at the centre and 0 at the rim
## (`paint_stamper.gd:176`); an empty LUT falls back to smoothstep, and the LUT is resampled to
## 64 entries by `pack()`.
func test_brush_falloff_lut_falls_off_from_centre_to_rim() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 10.0, 1.0, 0.0, false)])
	var centre := h_at(gen, 0, 0)
	var quarter := h_at(gen, 2.5, 0)   # 1 - d/r = 0.75 -> smoothstep = 0.844
	var mid := h_at(gen, 5.0, 0)       # 0.5 -> 0.5
	var outer := h_at(gen, 7.5, 0)     # 0.25 -> 0.156
	var rim := h_at(gen, 9.5, 0)       # 0.05 -> 0.007
	t.check_almost_eq(centre, 1.0, "full strength at the centre", 0.05)
	t.check_almost_eq(quarter, 0.844, "smoothstep at 0.75 of the radius", 0.05)
	t.check_almost_eq(mid, 0.5, "half strength at half the radius", 0.05)
	t.check_almost_eq(outer, 0.156, "smoothstep at 0.25 of the radius", 0.05)
	t.check(rim < 0.05, "no effect at the rim (%.3f)" % rim)
	t.check(centre > quarter and quarter > mid and mid > outer and outer > rim, "monotonic in both directions")
	# A flat LUT is a plateau, a 2-sample [0,1] LUT is a linear ramp - both resampled to 64.
	var pair2 := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen2: TerrainGenerator = pair2[0]
	var layer2: TerrainPaintLayer = pair2[1]
	var linear = stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 10.0, 1.0)
	linear.falloff_lut = PackedFloat32Array([0.0, 1.0])
	gen2.paint_stamps(layer2, [linear])
	t.check_almost_eq(h_at(gen2, 0, 0), 1.0, "linear LUT: full at the centre", 0.05)
	t.check_almost_eq(h_at(gen2, 7.5, 0), 0.25, "linear LUT: 0.25 at 0.75 of the radius", 0.05)
	var packed := PaintStamper.pack([linear])
	t.check_eq((packed["luts"] as PackedFloat32Array).size(), PaintStamper.LUT_SIZE, "LUT resampled to 64")
	t.check_almost_eq(PaintStamper.lut_sample(packed["luts"], 0, 0.0), 0.0, "rim endpoint kept")
	t.check_almost_eq(PaintStamper.lut_sample(packed["luts"], 0, 1.0), 1.0, "centre endpoint kept")

## Repeated strokes: HEIGHT_DELTA accumulates, weight kinds clamp at 1 per pixel.
func test_repeated_strokes_accumulate_for_heights_and_clamp_for_weights() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	for i in 5:
		gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 5.0, 1.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "five 1 m strokes accumulate to 5 m", 0.15)
	var gen2 := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [_layer("only")])
	var tex := TerrainPaintLayer.new()
	tex.kind = TerrainPaintLayer.PaintKind.TEXTURE
	gen2.add_child(tex)
	build(gen2)
	for i in 5:
		gen2.paint_stamps(tex, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3.ZERO, 5.0, 3.0)])
	t.check_almost_eq(_plane_value(gen2, 0, 0, 0), 1.0, "weight planes clamp at 1", 0.01)
	t.check_almost_eq(_layer_max(tex), 1.0, "the stored weight clamps too", 0.01)

# --- known gaps -----------------------------------------------------------------------------

## A paint-layer parameter edit bumps the revision, emits `layer_changed`, and the generator now
## subscribes to it (`_watch_paint_layer`), so the compose signature differs and the surface follows
## without an explicit rebuild.
func test_parameter_edits_request_a_rebuild() -> void:
	var pair := _gen_with_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA)
	var gen: TerrainGenerator = pair[0]
	var layer: TerrainPaintLayer = pair[1]
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 5.0, 2.0)])
	settle(gen)
	layer.opacity = 0.5
	t.check(gen.is_rebuilding(), "the opacity edit requested a rebuild")
	t.check(settle(gen), "settled after the opacity edit")
	t.check_almost_eq(h_at(gen, 0, 0), 1.0, "the surface picked up the new opacity", 0.1)
