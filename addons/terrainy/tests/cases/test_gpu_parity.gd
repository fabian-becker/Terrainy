extends "res://addons/terrainy/tests/framework/test_case.gd"

## CPU <-> GPU parity (tested contract; skips without a RenderingDevice, i.e. in headless CI).
## Run locally/nightly without --headless:
##     godot --path . --script res://addons/terrainy/tests/run_tests.gd -- --filter=gpu

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const GpuPaint = preload("res://addons/terrainy/gen/build/gpu/gpu_paint.gd")
const PaintStamper = preload("res://addons/terrainy/gen/paint/paint_stamper.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")

func _max_diff(a: PackedFloat32Array, b: PackedFloat32Array) -> float:
	if a.size() != b.size():
		return INF
	var worst := 0.0
	for i in a.size():
		worst = maxf(worst, absf(a[i] - b[i]))
	return worst

func test_cpu_fallback_when_gpu_is_unavailable() -> void:
	# Always runs: GPU paint on must never break a build (silent CPU fallback).
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.use_gpu_paint = true
		g.use_multithreading = false)
	var layer := TerrainPaintLayer.new()
	gen.add_child(layer)
	build(gen, [make_field(4.0, Vector2(20, 20))])
	t.check_almost_eq(h_at(gen, 0, 0), 4.0, "composed with GPU paint on")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3.ZERO, 4.0, 1.0)])
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "painted with GPU paint on", 0.01)

func test_paint_kernel_matches_cpu_for_all_ops() -> void:
	if not has_rendering_device() or not GpuPaint.is_available():
		t.skip(gpu_skip_reason())
		return
	var world := Rect2(-32, -32, 64, 64)
	var noise := FastNoiseLite.new()
	for kind in 5:
		for op in 8:
			var rect := Rect2i(20, 20, 24, 24)
			var n := rect.size.x * rect.size.y
			var value := PackedFloat32Array()
			var coverage := PackedFloat32Array()
			var surface := PackedFloat32Array()
			var avg := PackedFloat32Array()
			var nz := PackedFloat32Array()
			for i in n:
				value.append(0.3 + 0.2 * sin(i * 0.1) if kind > 1 else sin(i * 0.1))
				coverage.append(0.5 if kind == 1 and i % 3 != 0 else 0.0)
				surface.append(2.0 + cos(i * 0.05))
				avg.append(2.0)
				nz.append(noise.get_noise_1d(i))
			var s1 = stamp(op, Vector3(-4, 0, -2), 6.0, 0.7, 1.5, false)
			var s2 = stamp(op, Vector3(-1, 0, -3), 5.0, 0.4, 0.5, false)
			s2.erase = true
			var packed := PaintStamper.pack([s1, s2])
			var cv := value.duplicate()
			var cc := coverage.duplicate()
			PaintStamper.apply_buffers(kind, rect, world, 128, 0.8, cv, cc, surface, avg, nz, packed["stamps"], packed["luts"])
			var gv := value.duplicate()
			var gc := coverage.duplicate()
			t.check(GpuPaint.apply_buffers(kind, rect, world, 128, 0.8, gv, gc, surface, avg, nz, packed["stamps"], packed["luts"]), "GPU paint path taken")
			t.check(_max_diff(cv, gv) < 1e-4 and _max_diff(cc, gc) < 1e-4, "paint parity kind %d op %d" % [kind, op])

	# The footprint quadrature is part of the kernel contract too (IX28): below 3 px of radius the
	# falloff is the mean over an 8x8 subsample grid of the pixel, so the shader has to agree with the
	# CPU twin about that as well - not only about the op maths. 0.5 m pixels: 0.2 m is 0.4 px.
	for radius in [0.2, 0.45, 1.2]:
		var rect := Rect2i(60, 60, 4, 4)
		var n := rect.size.x * rect.size.y
		var value := PackedFloat32Array()
		var coverage := PackedFloat32Array()
		var surface := PackedFloat32Array()
		var avg := PackedFloat32Array()
		var nz := PackedFloat32Array()
		value.resize(n)
		coverage.resize(n)
		surface.resize(n)
		avg.resize(n)
		nz.resize(n)
		var sub = stamp(BrushStamp.StrokeOp.RAISE, Vector3(-0.1, 0, 0.05), radius, 1.0, 0.0, true)
		var packed := PaintStamper.pack([sub])
		var cv := value.duplicate()
		var cc := coverage.duplicate()
		PaintStamper.apply_buffers(0, rect, world, 128, 1.0, cv, cc, surface, avg, nz, packed["stamps"], packed["luts"])
		var gv := value.duplicate()
		var gc := coverage.duplicate()
		t.check(GpuPaint.apply_buffers(0, rect, world, 128, 1.0, gv, gc, surface, avg, nz, packed["stamps"], packed["luts"]),
			"GPU sub-pixel path taken (radius %.2f m)" % radius)
		var peak := 0.0
		for v in cv:
			peak = maxf(peak, v)
		t.check(peak > 0.0, "the sub-pixel stamp deposited something (%.4f)" % peak)
		t.check(_max_diff(cv, gv) < 1e-4,
			"sub-pixel footprint parity at radius %.2f m (worst %s)" % [radius, str(_max_diff(cv, gv))])

