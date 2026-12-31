extends "res://addons/terrainy/tests/framework/test_case.gd"

## Core evaluation building blocks: grid, maps, LUTs, corridor raster fast path, blend math.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const FieldSnapshot = preload("res://addons/terrainy/gen/eval/field_snapshot.gd")

func test_grid_defaults_give_one_meter_cells() -> void:
	var gen := TerrainGenerator.new()
	t.check_eq(gen.terrain_resolution, 256, "default resolution")
	t.check_almost_eq(gen.terrain_size, 256.0, "default size")
	t.check_eq(gen.chunk_size, 128, "default chunk size")
	var grid := TerrainGrid.new(gen.terrain_resolution, gen.terrain_size, Vector2.ZERO)
	t.check_almost_eq(grid.cell, 1.0, "1 m cells")
	t.check_eq(grid.samples, 257, "samples = cells + 1")
	t.check(grid.world_of(0, 0).is_equal_approx(Vector2(-128, -128)), "corner at -size/2")
	gen.free()

func test_grid_rect_for_world_clamps() -> void:
	var grid := TerrainGrid.new(64, 64.0, Vector2.ZERO)
	var r := grid.rect_for_world(Rect2(-10, -10, 20, 20), 0)
	t.check_eq(r, Rect2i(22, 22, 21, 21), "world rect -> samples")
	t.check_eq(grid.rect_for_world(Rect2(1000, 1000, 5, 5)), Rect2i(), "outside -> empty")
	t.check_eq(grid.rect_for_world(Rect2(-100, -100, 400, 400)), grid.full_rect(), "clamped to grid")

func test_hmap_extract_and_paste_round_trip() -> void:
	var m := HMap.new(Rect2i(0, 0, 8, 8))
	for i in m.data.size():
		m.data[i] = float(i)
	var sub = m.extract(Rect2i(2, 3, 3, 2))
	t.check_eq(sub.data.size(), 6, "extract size")
	t.check_almost_eq(sub.data[0], 3.0 * 8 + 2, "extract first value")
	for i in sub.data.size():
		sub.data[i] = -1.0
	m.paste(sub)
	t.check_almost_eq(m.get_at(2, 3), -1.0, "paste wrote inside")
	t.check_almost_eq(m.get_at(1, 3), 3.0 * 8 + 1, "paste kept outside")
	t.check_eq(m.data.size(), 64, "paste keeps size")
	t.check_almost_eq(m.get_at(7, 7), 63.0, "paste keeps tail")

func test_default_falloff_matches_07_analytic_falloff() -> void:
	var curve := CurveLut.default_falloff()
	var lut := CurveLut.bake(curve)
	var worst := 0.0
	for i in 101:
		var e := float(i) / 100.0
		worst = maxf(worst, absf(CurveLut.sample(lut, e) - CurveLut.analytic_falloff(e)))
	t.check(worst < 0.01, "default falloff curve within 0.01 of 0.7 smoothstep falloff (worst %.4f)" % worst)

func test_corridor_raster_matches_reference() -> void:
	var grid := TerrainGrid.new(48, 48.0, Vector2.ZERO)
	var pts := PackedVector3Array([Vector3(-20, 1, -10), Vector3(0, 3, 5), Vector3(18, 0, 12)])
	var rect := grid.full_rect()
	var raster := Raster.rasterize_polyline(pts, 6.0, grid, rect)
	var dist: PackedFloat32Array = raster["dist"]
	var elev: PackedFloat32Array = raster["elev"]
	var mismatches := 0
	for y in rect.size.y:
		for x in rect.size.x:
			var w: Vector2 = grid.world_of(x, y)
			var ref := Raster.polyline_nearest(pts, w.x, w.y)
			var i := y * rect.size.x + x
			if ref.x < 6.0:
				if absf(dist[i] - ref.x) > 1e-4 or absf(elev[i] - ref.y) > 1e-4:
					mismatches += 1
			elif dist[i] < 6.0:
				mismatches += 1
	t.check_eq(mismatches, 0, "fast corridor raster equals per-sample reference")

func test_blend_modes_match_07_formulas() -> void:
	t.check_almost_eq(Composer.blend_value(2.0, 3.0, 0.5, TerrainTypes.BlendMode.ADD), 3.5, "add")
	t.check_almost_eq(Composer.blend_value(2.0, 3.0, 0.5, TerrainTypes.BlendMode.SUBTRACT), 0.5, "subtract")
	t.check_almost_eq(Composer.blend_value(2.0, 3.0, 0.5, TerrainTypes.BlendMode.MULTIPLY), 2.0 * 2.5, "multiply")
	t.check_almost_eq(Composer.blend_value(2.0, 4.0, 0.5, TerrainTypes.BlendMode.REPLACE), 3.0, "replace")
	t.check_almost_eq(Composer.blend_value(2.0, 4.0, 1.0, TerrainTypes.BlendMode.MAX), 4.0, "max full weight")
	t.check_almost_eq(Composer.blend_value(5.0, 4.0, 1.0, TerrainTypes.BlendMode.MAX), 5.0, "max keeps higher")
	t.check_almost_eq(Composer.blend_value(5.0, 4.0, 1.0, TerrainTypes.BlendMode.MIN), 4.0, "min")
	t.check_almost_eq(Composer.blend_value(2.0, 4.0, 1.0, TerrainTypes.BlendMode.AVERAGE), 3.0, "average")
	t.check_almost_eq(Composer.blend_value(2.0, 4.0, 0.0001, TerrainTypes.BlendMode.AVERAGE), 2.0, "average continuous at edge", 0.001)

## The shared enums live exactly once, in terrain_types.gd. They used to be declared twice — on
## the node and on the snapshot/composer mirroring it — coupled only by ordinal, and a reordered
## member on one side would have silently reinterpreted saved scenes, snapshot payloads and the
## GPU buffer contract. A second local declaration would reintroduce exactly that, so pin the
## count rather than the values.
func test_shared_enums_are_declared_once() -> void:
	for name in ["BlendMode", "DomainKind", "RegionShape", "ElevationOrigin", "Space", "Scope"]:
		t.check_eq(_enum_declarations(name), 1, "enum %s is declared exactly once" % name)

## The whole-terrain field body is specialised: `e` is 1.0 at every sample of that domain, so its two
## curve reads are band constants instead of per-sample work (measured 3.04 -> 1.69 us/sample on the
## demo's 16.8 M px field). This pins the specialised body against the general one it replaced --
## byte for byte, for a non-constant falloff and profile, two relief layers (one mirrored, one
## multiplying) and a non-zero row offset -- so a future edit to either cannot drift silently.
func test_whole_terrain_field_matches_the_general_body() -> void:
	var grid := TerrainGrid.new(48, 48.0, Vector2.ZERO)
	var field := TerrainFieldNode.new()
	field.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	field.profile_height = 12.5
	field.profile_offset = 3.25
	field.strength = 0.8
	# Deliberately not flat: a curve that is constant would hide a read of the wrong LUT index.
	field.domain_falloff = _wave_curve()
	field.profile = _wave_curve(0.35)
	var ridge := TerrainReliefSource.new()
	ridge.weight = 4.0
	ridge.offset = 0.75
	ridge.noise_seed = 7
	ridge.rotation = 0.4
	ridge.scale = Vector2(2.0, -1.5)
	var grain := TerrainReliefSource.new()
	grain.weight = -1.5
	grain.noise_seed = 19
	grain.blend = TerrainReliefSource.Blend.MULTIPLY
	grain.follow_profile = true
	field.relief_layers = [ridge, grain]
	var snap = field.make_snapshot({"grid": grid, "generator_xform": Transform3D.IDENTITY})
	var ev: Dictionary = snap.evaluate(grid)
	var rect: Rect2i = snap.pixel_rect(grid)
	t.check_eq(rect, grid.full_rect(), "a whole-terrain field covers the whole grid")
	var ref := _general_field_body(snap, grid, rect)
	var samples: int = rect.size.x * rect.size.y
	t.check_eq(_diff_count(ev["h"].data, ref["h"]), 0, "heights identical to the general body (%d samples)" % samples)
	t.check_eq(_diff_count(ev["w"].data, ref["w"]), 0, "weights identical to the general body (%d samples)" % samples)
	# The same rows reached through a band split must land on the same samples: the specialised body
	# computes its row's world Z from the absolute row, so y0 is not a free parameter.
	var half := int(rect.size.y / 2)
	var band_h := HMap.new(rect)
	var band_w := HMap.new(rect)
	var bh: PackedFloat32Array = band_h.data
	var bw: PackedFloat32Array = band_w.data
	snap.evaluate_band(grid, rect, 0, half, bh, bw)
	snap.evaluate_band(grid, rect, half, rect.size.y, bh, bw)
	band_h.data = bh
	band_w.data = bw
	t.check_eq(_diff_count(band_h.data, ev["h"].data), 0, "two bands agree with one pass")
	t.check_eq(_diff_count(band_w.data, ev["w"].data), 0, "two bands agree on the weights")
	# A zero strength writes nothing at all, and leaves the caller's block untouched.
	var mute := field.make_snapshot({"grid": grid, "generator_xform": Transform3D.IDENTITY})
	mute.strength = 0.0
	var zero_h := HMap.new(rect)
	var zero_w := HMap.new(rect)
	var zh: PackedFloat32Array = zero_h.data
	var zw: PackedFloat32Array = zero_w.data
	mute.evaluate_band(grid, rect, 0, rect.size.y, zh, zw)
	var untouched := PackedFloat32Array()
	untouched.resize(rect.size.x * rect.size.y)
	t.check_eq(_diff_count(zh, untouched), 0, "no weight writes no height")
	t.check_eq(_diff_count(zw, untouched), 0, "no weight writes no weight")
	field.free()

## Samples that differ between two maps: the one number a byte-level mismatch should report, instead
## of two 57 000-element buffers.
func _diff_count(a: PackedFloat32Array, b: PackedFloat32Array) -> int:
	if a.size() != b.size():
		return -1
	var n := 0
	for i in a.size():
		if a[i] != b[i]:
			n += 1
	return n

## The general pixel body of a field: the shipped loop including the `e` buffer, the per-sample
## falloff/profile reads and the `is_heightmap` branch. Reference for the specialised whole-terrain
## path above; only the whole-terrain (non-heightmap) rows of it are exercised.
func _general_field_body(snap, grid, rect: Rect2i) -> Dictionary:
	var w: int = rect.size.x
	var rows: int = rect.size.y
	var hd := PackedFloat32Array()
	var wd := PackedFloat32Array()
	hd.resize(w * rows)
	wd.resize(w * rows)
	var e_buf := PackedFloat32Array()
	e_buf.resize(w * rows)
	e_buf.fill(1.0)
	var base: float = snap.profile_offset
	match snap.elevation_origin:
		TerrainTypes.ElevationOrigin.WORLD:
			base += -snap.generator_y
		TerrainTypes.ElevationOrigin.LOCAL:
			base += snap.node_rel_y
		TerrainTypes.ElevationOrigin.CURVE:
			base += snap.node_rel_y
	var src_count: int = snap.relief_noise.size()
	var r_cos: PackedFloat64Array = snap.relief_cos
	var r_sin: PackedFloat64Array = snap.relief_sin
	var r_sx: PackedFloat64Array = snap.relief_sx
	var r_sy: PackedFloat64Array = snap.relief_sy
	var r_mx: PackedFloat64Array = snap.relief_mx
	var r_my: PackedFloat64Array = snap.relief_my
	var r_w: PackedFloat64Array = snap.relief_weight
	var r_off: PackedFloat64Array = snap.relief_offset
	var r_follow: PackedByteArray = snap.relief_follow
	var r_mul: PackedByteArray = snap.relief_mul
	var r_noise: Array[FastNoiseLite] = []
	for k in src_count:
		r_noise.append(snap.relief_noise[k].duplicate())
	var fo_n: int = snap.falloff_lut.size()
	var pr_n: int = snap.profile_lut.size()
	var fo_last := fo_n - 1
	var pr_last := pr_n - 1
	var cell: float = grid.cell
	var ox: float = grid.origin.x
	for y in rows:
		var gz: float = grid.world_z(rect.position.y + y)
		for x in w:
			var bi := y * w + x
			var gx: float = ox + (rect.position.x + x) * cell
			var l := Vector3.ZERO
			var e: float = e_buf[bi]
			if e <= 0.0:
				continue
			var fw := 1.0
			if snap.has_falloff:
				if fo_n == 1:
					fw = snap.falloff_lut[0]
				elif fo_n > 1:
					var ff := clampf(e, 0.0, 1.0) * float(fo_last)
					var fi := int(ff)
					fw = snap.falloff_lut[fo_last] if fi >= fo_last else lerpf(snap.falloff_lut[fi], snap.falloff_lut[fi + 1], ff - fi)
			var weight: float = fw * snap.strength
			if weight <= 0.0:
				continue
			var p := 1.0
			if pr_n == 1:
				p = snap.profile_lut[0]
			elif pr_n > 1:
				var pf := clampf(e, 0.0, 1.0) * float(pr_last)
				var pi := int(pf)
				p = snap.profile_lut[pr_last] if pi >= pr_last else lerpf(snap.profile_lut[pi], snap.profile_lut[pi + 1], pf - pi)
			var s: float = p * snap.profile_height
			if src_count > 0:
				l = snap.inv_xform * Vector3(gx, snap.xform.origin.y, gz)
				for k in src_count:
					var px := l.x * r_mx[k]
					var pz := l.z * r_my[k]
					var u := (px * r_cos[k] - pz * r_sin[k]) / r_sx[k]
					var v := (px * r_sin[k] + pz * r_cos[k]) / r_sy[k]
					var n: float = r_noise[k].get_noise_2d(u, v) * r_w[k] + r_off[k]
					if r_follow[k] == 1:
						n *= p
					if r_mul[k] == 1:
						s *= 1.0 + n
					else:
						s += n
			hd[bi] = base + s
			wd[bi] = weight
	return {"h": hd, "w": wd}

## A curve that is 0 at both ends and not symmetric in between, so a LUT read at the wrong `e`
## cannot pass for the right one.
func _wave_curve(phase: float = 0.0) -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0.0, 0.0))
	c.add_point(Vector2(0.25, 0.6 + phase))
	c.add_point(Vector2(0.6, 0.35 - phase))
	c.add_point(Vector2(1.0, 1.0))
	return c

func _enum_declarations(name: String) -> int:
	var re := RegEx.create_from_string("(?m)^enum\\s+%s\\b" % name)
	var count := 0
	var files: Array = []
	_collect_scripts("res://addons/terrainy", files)
	for path in files:
		count += re.search_all(FileAccess.get_file_as_string(path)).size()
	return count

func _collect_scripts(dir: String, out: Array) -> void:
	for f in DirAccess.get_files_at(dir):
		if f.ends_with(".gd"):
			out.append(dir + "/" + f)
	for d in DirAccess.get_directories_at(dir):
		_collect_scripts(dir + "/" + d, out)
