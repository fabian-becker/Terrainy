extends "res://addons/terrainy/tests/framework/test_case.gd"

## Dirty-rect compose (design §4.1): a local edit recomposes a window and splices it into the
## previous terrain, and the result must be byte-identical to a full recompose of the same plan --
## heights, painted map, image, every unit weight map and the control planes.


var _small: TerrainFieldNode
var _inner: TerrainFieldNode
var _smooth: TerrainSmoothModifier

func _scene() -> TerrainGenerator:
	var big := make_field(4.0, Vector2(256, 256))
	big.domain_falloff = null
	_small = make_field(3.0, Vector2(12, 12), Vector3(-90, 0, -90))
	var group := TerrainFieldGroup.new()
	group.position = Vector3(80, 0, 70)
	_inner = make_field(2.5, Vector2(16, 16))
	group.add_child(_inner)
	_smooth = TerrainSmoothModifier.new()
	_smooth.radius = 2.0
	_smooth.strength = 0.5
	return build(make_generator(256, 256.0), [big, _small, group, _smooth])

func _capture(gen: TerrainGenerator) -> Dictionary:
	var d := {
		"procedural": gen.get_procedural_map().data.to_byte_array(),
		"final": gen.get_final_map().data.to_byte_array(),
		"image": gen.get_final_image().get_data(),
	}
	for id in gen.get_unit_weights():
		var m = gen.get_unit_weights()[id]
		d["w%d" % id] = [m.rect, m.data.to_byte_array(),
			m.get_meta(HMap.WEIGHT_SCALE_META) if m.has_meta(HMap.WEIGHT_SCALE_META) else null]
	var claims: Array = gen.get_planes().get("claims", [])
	for i in claims.size():
		d["claim%d" % i] = (claims[i] as Image).get_data()
	return d

## Rebuild after an edit (dirty rect allowed), then recompose the same plan in full; returns the
## counter of the first rebuild and whether both results are identical.
func _dirty_then_full(gen: TerrainGenerator, edit: Callable) -> Dictionary:
	edit.call()
	gen.use_dirty_rect_compose = true
	gen.rebuild_now()
	var used_dirty: int = diagnostics_of(gen).counter("dirty_rect_composes")
	var a := _capture(gen)
	gen.use_dirty_rect_compose = false
	gen.get_state().compose_signature = ""
	gen.rebuild_now()
	var b := _capture(gen)
	gen.use_dirty_rect_compose = true
	var differing: Array = []
	for k in b:
		if not a.has(k) or a[k] != b[k]:
			differing.append(k)
	for k in a:
		if not b.has(k):
			differing.append(k)
	return {"dirty": used_dirty, "differing": differing}

func test_a_local_field_edit_composes_a_window_identical_to_a_full_compose() -> void:
	var gen := _scene()
	var before := h_at(gen, -90, -90)
	var r := _dirty_then_full(gen, func(): _small.profile_height = 7.0)
	t.check_eq(r["dirty"], 1, "the edit took the dirty-rect path")
	t.check_eq(r["differing"], [], "and matches the full compose byte for byte")
	t.check(h_at(gen, -90, -90) > before + 2.0, "the edit reached the heights (%.2f -> %.2f)" % [before, h_at(gen, -90, -90)])

func test_moving_a_field_inside_a_group_is_identical_to_a_full_compose() -> void:
	var gen := _scene()
	var r := _dirty_then_full(gen, func(): _inner.position += Vector3(6, 0, -4))
	t.check_eq(r["dirty"], 1, "the move took the dirty-rect path")
	t.check_eq(r["differing"], [], "and matches the full compose byte for byte")

func test_removing_and_adding_a_unit_is_identical_to_a_full_compose() -> void:
	var gen := _scene()
	var r := _dirty_then_full(gen, func(): _small.enabled = false)
	t.check_eq(r["dirty"], 1, "the removal took the dirty-rect path")
	t.check_eq(r["differing"], [], "removal matches the full compose")
	r = _dirty_then_full(gen, func(): _small.enabled = true)
	t.check_eq(r["dirty"], 1, "the addition took the dirty-rect path")
	t.check_eq(r["differing"], [], "addition matches the full compose")

func test_an_edit_that_reaches_the_whole_grid_composes_in_full() -> void:
	var gen := _scene()
	var r := _dirty_then_full(gen, func(): _smooth.strength = 0.8)
	t.check_eq(r["dirty"], 0, "an unbounded modifier edit falls back to the full compose")
	t.check_eq(diagnostics_of(gen).counter("full_composes"), 1, "and says so")
	t.check_eq(r["differing"], [], "the results agree either way")

## The blur restarts its sliding sums at absolute grid positions, so a region blurred out of a
## window equals the same region blurred out of the whole map once the window clears the reach.
func test_a_blur_does_not_depend_on_where_its_map_begins() -> void:
	var full := HMap.new(Rect2i(0, 0, 96, 96))
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	for i in full.data.size():
		full.data[i] = rng.randf_range(-20.0, 40.0)
	var region := Rect2i(40, 38, 20, 22)
	for iterations in [1, 2]:
		var reach := HMap.blur_reach(2.0, 1.0, iterations)
		var window = full.extract(region.grow(reach))
		var a: PackedFloat32Array = full.blurred(region, 2.0, 1.0, iterations)
		var b: PackedFloat32Array = window.blurred(region, 2.0, 1.0, iterations)
		t.check_eq(b.to_byte_array(), a.to_byte_array(), "iterations=%d: window blur equals full blur" % iterations)

## A stroke changes the painted map, not the composite: the next rebuild redoes only the stroked
## area (plus the paint stage's reach) and must match a full run of the same paint.
func test_a_stroke_alone_rebuilds_only_its_area_identical_to_a_full_run() -> void:
	var gen := make_generator(256, 256.0)
	var raise := gen.add_paint_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "raise")
	var smooth := gen.add_paint_layer(TerrainPaintLayer.PaintKind.SMOOTH, "smooth")
	var big := make_field(4.0, Vector2(256, 256))
	big.domain_falloff = null
	build(gen, [big])
	var r := _dirty_then_full(gen, func(): gen.paint_stamps(raise, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-40, 0, 30), 6.0, 2.0)]))
	t.check_eq(r["dirty"], 1, "a raise stroke took the dirty-rect path")
	t.check_eq(r["differing"], [], "and matches the full run byte for byte")
	r = _dirty_then_full(gen, func(): gen.paint_stamps(smooth, [stamp(BrushStamp.StrokeOp.SMOOTH, Vector3(-40, 0, 30), 8.0, 1.0)]))
	t.check_eq(r["dirty"], 1, "a smooth stroke took the dirty-rect path")
	t.check_eq(r["differing"], [], "and matches the full run byte for byte (blur reach)")

## Replacing a layer's data announces a revision no stroke rect accounts for: the dirty path must
## not trust the stroke bookkeeping then.
func test_replacing_layer_data_composes_the_paint_in_full() -> void:
	var gen := make_generator(256, 256.0)
	var raise := gen.add_paint_layer(TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "raise")
	build(gen, [make_field(4.0, Vector2(64, 64))])
	gen.paint_stamps(raise, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(0, 0, 0), 4.0, 1.0)])
	var r := _dirty_then_full(gen, func():
		var img := raise.get_data().duplicate()
		img.fill(Color(0.5, 0, 0, 0))
		raise.set_data(img)
		gen.paint_stamps(raise, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(50, 0, 50), 3.0, 1.0)]))
	t.check_eq(r["dirty"], 0, "set_data then a stroke still runs the paint in full")
	t.check_eq(r["differing"], [], "and the result is the full one")
