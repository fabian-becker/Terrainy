@tool
extends RefCounted

## Immutable, worker-safe snapshot of a [TerrainModifier]. [method apply] modifies a map in place:
## the owner's own map (Local), a group composite (Group) or the terrain composite (Global).
## Every op is `h = lerp(h, op(h), strength * mask)`. For the noise op `op(h)` is `h + relief`, so
## it adds `relief * strength * mask`.

const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const HeightRange = preload("res://addons/terrainy/gen/eval/height_range.gd")

enum Op { SMOOTH, TERRACE, CLAMP, REMAP, FLATTEN, NOISE }

var op: int = Op.SMOOTH
var strength: float = 1.0
var mask = null  # MaskSnapshot or null

# Smooth
var radius: float = 2.0
var iterations: int = 1
# Terrace
var step_height: float = 5.0
var smoothness: float = 0.2
var terrace_offset: float = 0.0
# Clamp
var use_min: bool = true
var use_max: bool = true
var clamp_min: float = 0.0
var clamp_max: float = 50.0
## Set once per snapshot when the clamp rows read a swapped pair: the typo belongs to the author, so
## it is named once and not once per band.
var _warned_inverted_clamp: bool = false
# Remap
var in_min: float = 0.0
var in_max: float = 50.0
var out_min: float = 0.0
var out_max: float = 50.0
var remap_lut: PackedFloat32Array = PackedFloat32Array()
var clamp_input: bool = true
# Flatten
var target_height: float = 0.0
## World XZ of the modifier, the point where [method apply] reads the map's datum.
var center: Vector2 = Vector2.ZERO
var inv_xform: Transform3D = Transform3D.IDENTITY
var shape: int = 0
var half: Vector2 = Vector2.ONE
var falloff_lut: PackedFloat32Array = PackedFloat32Array()
var bounds: Rect2 = Rect2()
var has_bounds: bool = false
# Noise: the relief stack of a [TerrainNoiseModifier], flattened into parallel arrays exactly like
# [FieldSnapshot]'s (one entry per enabled layer; the doubles stay doubles). It is sampled in the
# node's local XZ through [member inv_xform], on the horizontal plane at [member noise_y].
var relief_noise: Array[FastNoiseLite] = []
var relief_cos: PackedFloat64Array = PackedFloat64Array()
var relief_sin: PackedFloat64Array = PackedFloat64Array()
var relief_sx: PackedFloat64Array = PackedFloat64Array()
var relief_sy: PackedFloat64Array = PackedFloat64Array()
## ±1 per axis: a negative `scale` axis mirrors its local coordinate before the lookup.
var relief_mx: PackedFloat64Array = PackedFloat64Array()
var relief_my: PackedFloat64Array = PackedFloat64Array()
var relief_weight: PackedFloat64Array = PackedFloat64Array()
var relief_offset: PackedFloat64Array = PackedFloat64Array()
## 1 when the layer multiplies what the layers before it added, else 0.
var relief_mul: PackedByteArray = PackedByteArray()
## World height of the modifier node.
var noise_y: float = 0.0

var signature: String = ""

func uses_target_height() -> bool:
	return op == Op.FLATTEN

## True when the op reads a sample's neighbours (the blur), so a pass clipped to a sub rectangle
## would read its own edge instead of the map beyond it.
func reads_neighbours() -> bool:
	return op == Op.SMOOTH

## Apply in place. [param target_offset] / [param target_scale] rebase [member target_height]
## when [param dest] is not the terrain composite itself: a group composite and an additive
## field's own map hold deltas over the enclosing composite, so the world height the gizmo
## draws must be converted with `target_height * target_scale + target_offset`.
##
## [param threads] spreads the passes over the worker pool: every pass (mask, flatten, blur,
## merge) writes its own rows of the map, so the bands never touch each other's pixels.
##
## Returns false when a pass did not finish (a band was abandoned): [param dest] is then left
## exactly as it was, because a half-written map must never reach the composite.
func apply(dest, grid, target_offset: float = 0.0, target_scale: float = 1.0, threads: int = 1) -> bool:
	if dest == null or dest.is_empty() or strength <= 0.0:
		return true
	if op == Op.NOISE and relief_noise.is_empty():
		return true
	if op == Op.CLAMP and HeightRange.is_inverted(clamp_min, clamp_max) and not _warned_inverted_clamp:
		# The same sentence the generator's own clamp uses: one typo, one reading, one report. A
		# swapped pair is read as the interval the author meant (see [HeightRange]) instead of
		# flattening the pass to whichever number happens to be in `clamp_max`.
		_warned_inverted_clamp = true
		push_warning(HeightRange.warning_text("clamp modifier", clamp_min, clamp_max))
	var target_level := target_height * target_scale + target_offset
	var rect: Rect2i = dest.rect
	# Bound the pass: a modifier with a footprint, or (when it has none) a mask that is zero outside
	# its own bounds. Without this every unbounded modifier walks the whole grid even when its mask
	# only covers a corridor -- 245k instead of 16.7M samples at 4096 cells.
	#
	# Only a mask that actually restricts itself to its bounds may be used as a bound: with
	# [member MaskSnapshot.invert] the mask is NON-zero outside those bounds (it is 1 there), so
	# clipping the pass to the mask rect would silently drop the modifier's whole effect outside it.
	if has_bounds:
		rect = rect.intersection(grid.rect_for_world(bounds, 1))
	elif mask != null and not mask.invert and mask.bounds.size.x > 0.0 and mask.bounds.size.y > 0.0:
		rect = rect.intersection(grid.rect_for_world(mask.bounds, 1))
	if rect.size.x <= 0 or rect.size.y <= 0:
		return true
	# Without a mask or a flatten shape every sample carries the same weight. The merge then reads
	# that one number instead of a `w * h` buffer of copies (an empty [code]weights[/code] means
	# "uniform [code]wconst[/code]"). The weight goes through a float32 slot exactly like a buffer
	# entry would: 0.4 is 0.4000000059604645 there, and the merge must use the same number.
	var wslot := PackedFloat32Array([clampf(strength, 0.0, 1.0)])
	var wconst: float = wslot[0]
	var uniform := mask == null and op != Op.FLATTEN
	var weights := PackedFloat32Array()
	if not uniform:
		weights.resize(rect.size.x * rect.size.y)
		weights.fill(wconst)
	if mask != null:
		var m: PackedFloat32Array = mask.weights(grid, rect, dest, threads)
		if m.size() != weights.size():
			# The mask pass was abandoned: its weights are not there, so nothing may be applied.
			return false
		var mul := _mul_weights(weights, m, rect.size.x, rect.size.y, threads)
		if mul.is_empty():
			return false
		weights = mul
	if op == Op.FLATTEN:
		var flattened := _flatten_weights(grid, rect, weights, threads)
		if flattened.is_empty():
			return false
		weights = flattened
	var processed := PackedFloat32Array()
	if op == Op.SMOOTH:
		processed = dest.blurred(rect, radius, grid.cell, iterations, threads)
		if processed.size() != rect.size.x * rect.size.y:
			# The blur was abandoned, so there is nothing to merge: a zero-filled buffer would
			# read as "smooth toward 0 m".
			return false
	elif op == Op.NOISE:
		processed = _noise_values(grid, rect, weights, threads)
		if processed.size() != rect.size.x * rect.size.y:
			# A band was abandoned: half a patch of relief must not reach the map.
			return false
	# Group composites track coverage so the group only blends where its children acted. A
	# modifier is not a blend, so it must mark the area it touched itself -- otherwise a group
	# whose only child is a flatten would contribute nothing at all.
	var coverage = dest.get_meta("coverage") if dest.has_meta("coverage") else null
	# Everything the merge pass needs is resolved here, on the calling thread: the bands get plain
	# buffers and integers, never a live object to read properties off.
	var cw: int = coverage.rect.size.x if coverage != null else 0
	var c0: int = (rect.position.y - coverage.rect.position.y) * cw + (rect.position.x - coverage.rect.position.x) if coverage != null else 0
	var source: PackedFloat32Array = dest.data
	var cov_data: PackedFloat32Array = coverage.data if coverage != null else PackedFloat32Array()
	var w := rect.size.x
	var mw: int = dest.rect.size.x
	var dest_pos: Vector2i = dest.rect.position
	# A band never writes into a buffer another band reads: each one fills a private row block that
	# this frame stitches back. That needs the rect to own whole rows of the target and the map to
	# carry no coverage bookkeeping; anything else merges in place on this thread.
	if w != mw or not cov_data.is_empty():
		_merge_rows(source, PackedFloat32Array(), weights, wconst, processed, cov_data, cw, c0, rect,
			dest_pos, mw, target_level, 0, rect.size.y)
		return true
	var bands := BandTask.band_count(rect.size.y, threads, BandTask.MIN_ROWS_PER_BAND)
	if bands <= 1:
		_merge_rows(source, PackedFloat32Array(), weights, wconst, processed, cov_data, cw, c0, rect,
			dest_pos, mw, target_level, 0, rect.size.y)
		return true
	# One slot per band, written by its own band only: no lock is needed, and there is nothing that
	# could be left held if a band were abandoned (a held [Mutex] would hang the compose worker,
	# whose wait_to_finish has no timeout).
	var slots := []
	slots.resize(bands)
	var completed := BandTask.run(threads, bands, func(i: int) -> void:
		var rng := BandTask.band_range(rect.size.y, bands, i)
		var buf := PackedFloat32Array()
		buf.resize(w * (rng.y - rng.x))
		slots[i] = _merge_rows(source, buf, weights, wconst, processed, cov_data, cw, c0, rect, dest_pos,
			mw, target_level, rng.x, rng.y))
	if not completed or not stitch_complete(slots, w * rect.size.y):
		# Fail closed: an unwritten block must not be stitched into the map (that shifts every row
		# after it and publishes garbage heights for the rest of the session).
		push_error("[Terrainy] modifier merge bands did not all finish: keeping the previous map")
		return false
	var out := PackedFloat32Array()
	var start: int = (rect.position.y - dest_pos.y) * mw
	out.append_array(source.slice(0, start))
	for part in slots:
		out.append_array(part)
	out.append_array(source.slice(start + w * rect.size.y, source.size()))
	dest.data = out
	return true

## True when [param slots] holds one finished row block per band and the blocks add up to
## [param expected] samples. Empty blocks are legal (a band can own no rows); a slot a band never
## filled is not, and is what [method apply] refuses to stitch.
static func stitch_complete(slots: Array, expected: int) -> bool:
	var total := 0
	for part in slots:
		if not (part is PackedFloat32Array):
			return false
		total += (part as PackedFloat32Array).size()
	return total == expected

## `weights *= other` over [param rows] rows of [param width], in bands. Returns the product buffer,
## or an EMPTY array when a band did not finish. Each band works on blocks it owns: a buffer several
## threads write is a copy-on-write race (see [BandTask]).
func _mul_weights(weights: PackedFloat32Array, other: PackedFloat32Array, width: int, rows: int,
		threads: int) -> PackedFloat32Array:
	var bands := BandTask.band_count(rows, threads, BandTask.MIN_ROWS_PER_BAND)
	if bands <= 1:
		_mul_rows(weights, other, width, 0, rows)
		return weights
	var slots := BandTask.run_slots(threads, rows, func(y0: int, y1: int) -> PackedFloat32Array:
		var block := BandTask.slice_block(weights, width, y0, y1)
		_mul_rows(block, BandTask.slice_block(other, width, y0, y1), width, 0, y1 - y0)
		return block)
	return BandTask.stitch_blocks(slots, rows * width)

func _mul_rows(weights: PackedFloat32Array, other: PackedFloat32Array, width: int, y0: int, y1: int) -> void:
	var i := y0 * width
	var last := y1 * width
	while i < last:
		weights[i] *= other[i]
		i += 1


## The merge pass for rows `[y0, y1)` of [param rect]: `h = lerp(h, op(h), weight)`.
## Results go to [param buf] when it is sized (`w * rows`, a private block), otherwise straight
## back into [param source] -- which is only safe on one thread.
##
## [param weights] empty means every sample weighs [param wconst] (no mask, no flatten shape).
func _merge_rows(source: PackedFloat32Array, buf: PackedFloat32Array,
		weights: PackedFloat32Array, wconst: float, processed: PackedFloat32Array,
		cov_data: PackedFloat32Array, cw: int, c0: int, rect: Rect2i, dest_pos: Vector2i, mw: int,
		target_level: float, y0: int, y1: int) -> PackedFloat32Array:
	var w := rect.size.x
	var rows := mini(y1, rect.size.y) - y0
	if rows <= 0:
		return buf
	var x_off: int = rect.position.x - dest_pos.x
	var in_place := buf.is_empty()
	if in_place:
		buf = source
	else:
		# Seed the block with the rows it replaces: a pixel the weights skip keeps its height.
		# Row by row unless the rect owns whole map rows: a contiguous slice of a narrower rect would
		# seed each row from the end of the one above (the fast paths below write only the samples
		# they change, so the seed must be the real rows).
		var seed_from: int = (rect.position.y + y0 - dest_pos.y) * mw + x_off
		if w == mw:
			buf = source.slice(seed_from, seed_from + w * rows)
		else:
			buf = PackedFloat32Array()
			for y in rows:
				buf.append_array(source.slice(seed_from + y * mw, seed_from + y * mw + w))
	var has_cov := cw > 0 and not cov_data.is_empty()
	var uniform := weights.is_empty()
	# Hoisted out of the pixel loop: member reads per sample cost more than the op itself.
	var op_i := op
	var umin := use_min
	var umax := use_max
	# ONE reading of `[clamp_min, clamp_max]`, the same one the generator's own clamp takes
	# ([HeightRange]): a swapped pair is the interval the author meant, so `use_max` caps at the
	# larger number and `use_min` floors at the smaller one. Resolved once per band, never per sample.
	var limit := HeightRange.normalised(clamp_min, clamp_max)
	var lo := limit.x
	var hi := limit.y
	var imin := in_min
	var span := in_max - in_min
	var in_span_ok := absf(span) > 1e-6
	var omin := out_min
	var out_span := out_max - out_min
	var clamp_in := clamp_input
	var lut := remap_lut
	var lut_n := lut.size()
	var lut_last := lut_n - 1
	# The two ops that touch every pixel of a big terrain (a world floor, a global remap) get loops
	# of their own: per sample, the general loop below spends more on its branches than on the op.
	# Neither needs the coverage bookkeeping a group composite asks for, so that case stays general.
	if not has_cov:
		if op_i == Op.CLAMP:
			_clamp_merge_rows(source, buf, weights, wconst, uniform, rect, dest_pos, mw, x_off,
				in_place, y0, rows, lo if umin else -INF, hi if umax else INF)
			return buf
		if op_i == Op.TERRACE and step_height > 0.0001:
			_terrace_merge_rows(source, buf, weights, wconst, uniform, rect, dest_pos, mw, x_off,
				in_place, y0, rows)
			return buf
		if op_i == Op.REMAP and clamp_in and in_span_ok and lut_n > 0:
			_remap_merge_rows(source, buf, weights, wconst, uniform, rect, dest_pos, mw, x_off,
				in_place, y0, rows, imin, span, omin, out_span, lut, lut_last)
			return buf
	var hot := op_i == Op.REMAP or op_i == Op.CLAMP
	for y in rows:
		var gy := rect.position.y + y0 + y
		var row: int = (gy - dest_pos.y) * mw + x_off
		var crow: int = c0 + (y0 + y) * cw
		var krow: int = (y0 + y) * w
		# Write index: the block is band-local, the in-place pass writes the map itself.
		var wrow: int = row if in_place else y * w
		for x in w:
			var k := krow + x
			var wt: float = wconst if uniform else weights[k]
			if wt <= 0.0:
				continue
			if has_cov:
				# Presence, like every other writer of a group composite: this modifier applied the
				# sample, so the group's own blend must reach it. The strength is in the value.
				cov_data[crow + x] = 1.0
			var h: float = source[row + x]
			var t: float
			if hot:
				if op_i == Op.CLAMP:
					t = h
					if umin:
						t = maxf(t, lo)
					if umax:
						t = minf(t, hi)
				else:
					# _remap() inlined (identical arithmetic, one fewer call per sample).
					var n := (h - imin) / span if in_span_ok else 0.0
					if clamp_in:
						n = clampf(n, 0.0, 1.0)
					if lut_n > 0:
						if clamp_in:
							var cx := clampf(n, 0.0, 1.0) * float(lut_last)
							var ci2 := int(cx)
							n = lut[lut_last] if ci2 >= lut_last else lerpf(lut[ci2], lut[ci2 + 1], cx - ci2)
					t = omin + n * out_span
			else:
				match op_i:
					Op.SMOOTH:
						t = processed[k]
					Op.TERRACE:
						t = _terrace(h)
					Op.NOISE:
						t = h + processed[k]
					_:
						t = target_level
			buf[wrow + x] = h + (t - h) * wt
	return buf

## CLAMP rows of [method _merge_rows], same result per sample: `h + (clamp(h) - h) * wt`.
## [param lo] / [param hi] are `-INF` / `INF` for an unused side (`maxf(h, -INF)` is `h`).
##
## A sample inside `[lo, hi]` merges to `h + 0 * wt`, which is `h` itself -- except for `-0.0`,
## which that sum turns into `+0.0`. Such samples are left as they are (the block is seeded with
## them), so only a sample outside the band, or a zero, is written: on a world floor that is a
## sliver of the map, and the rest of the pass is one read and two compares per sample.
func _clamp_merge_rows(source: PackedFloat32Array, buf: PackedFloat32Array,
		weights: PackedFloat32Array, wconst: float, uniform: bool, rect: Rect2i, dest_pos: Vector2i,
		mw: int, x_off: int, in_place: bool, y0: int, rows: int, lo: float, hi: float) -> void:
	var w := rect.size.x
	for y in rows:
		var row: int = (rect.position.y + y0 + y - dest_pos.y) * mw + x_off
		var wrow: int = row if in_place else y * w
		if uniform:
			if wconst <= 0.0:
				return
			for x in w:
				var h: float = source[row + x]
				if h < lo or h > hi or h == 0.0:
					buf[wrow + x] = h + (minf(maxf(h, lo), hi) - h) * wconst
		else:
			var krow: int = (y0 + y) * w
			for x in w:
				var wt: float = weights[krow + x]
				if wt <= 0.0:
					continue
				var h: float = source[row + x]
				if h < lo or h > hi or h == 0.0:
					buf[wrow + x] = h + (minf(maxf(h, lo), hi) - h) * wt

## TERRACE rows of [method _merge_rows]: [method _terrace] and [method Raster.smoothstep01] inlined,
## same arithmetic in the same order. Per sample the general loop called [method _terrace] -- a
## method on this object, which also serialises the bands on the engine.
func _terrace_merge_rows(source: PackedFloat32Array, buf: PackedFloat32Array,
		weights: PackedFloat32Array, wconst: float, uniform: bool, rect: Rect2i, dest_pos: Vector2i,
		mw: int, x_off: int, in_place: bool, y0: int, rows: int) -> void:
	var w := rect.size.x
	var sh := step_height
	var off := terrace_offset
	var smooth := smoothness > 0.0001
	# smoothstep01(1 - smoothness, 1, frac): e0 and (e1 - e0) are band constants.
	var e0 := 1.0 - smoothness
	var den := 1.0 - e0
	for y in rows:
		var row: int = (rect.position.y + y0 + y - dest_pos.y) * mw + x_off
		var wrow: int = row if in_place else y * w
		var krow: int = (y0 + y) * w
		for x in w:
			var wt: float = wconst if uniform else weights[krow + x]
			if wt <= 0.0:
				continue
			var h: float = source[row + x]
			var n := (h - off) / sh
			var level := floorf(n)
			var q := level
			if smooth:
				var tt := clampf((n - level - e0) / den, 0.0, 1.0)
				q += tt * tt * (3.0 - 2.0 * tt)
			buf[wrow + x] = h + (q * sh + off - h) * wt

## REMAP rows of [method _merge_rows] for the common shape (input clamped, a curve, a non-empty
## input span): the general loop's arithmetic, without its per-sample branches. `clampf(n, 0, 1)`
## of an already clamped `n` is `n`, so the curve index reads `n` directly.
func _remap_merge_rows(source: PackedFloat32Array, buf: PackedFloat32Array,
		weights: PackedFloat32Array, wconst: float, uniform: bool, rect: Rect2i, dest_pos: Vector2i,
		mw: int, x_off: int, in_place: bool, y0: int, rows: int, imin: float, span: float,
		omin: float, out_span: float, lut: PackedFloat32Array, lut_last: int) -> void:
	var w := rect.size.x
	var flast := float(lut_last)
	var top: float = lut[lut_last]
	for y in rows:
		var row: int = (rect.position.y + y0 + y - dest_pos.y) * mw + x_off
		var wrow: int = row if in_place else y * w
		var krow: int = (y0 + y) * w
		for x in w:
			var wt: float = wconst if uniform else weights[krow + x]
			if wt <= 0.0:
				continue
			var h: float = source[row + x]
			var cx := clampf((h - imin) / span, 0.0, 1.0) * flast
			var ci := int(cx)
			var n: float = top if ci >= lut_last else lerpf(lut[ci], lut[ci + 1], cx - ci)
			buf[wrow + x] = h + (omin + n * out_span - h) * wt

func _terrace(h: float) -> float:
	if step_height <= 0.0001:
		return h
	var n := (h - terrace_offset) / step_height
	var level := floorf(n)
	var frac := n - level
	var q := level
	if smoothness > 0.0001:
		q += Raster.smoothstep01(1.0 - smoothness, 1.0, frac)
	return q * step_height + terrace_offset

func _remap(h: float) -> float:
	var span := in_max - in_min
	var n := (h - in_min) / span if absf(span) > 1e-6 else 0.0
	if clamp_input:
		n = clampf(n, 0.0, 1.0)
	if not remap_lut.is_empty():
		n = CurveLut.sample(remap_lut, clampf(n, 0.0, 1.0)) if clamp_input else n
	return out_min + n * (out_max - out_min)

## The relief of the noise op over [param rect], one value in metres per sample, in bands. Returns
## an EMPTY array when a band did not finish. [param weights] is laid out like [param rect]; empty
## means every sample is used.
func _noise_values(grid, rect: Rect2i, weights: PackedFloat32Array, threads: int = 1) -> PackedFloat32Array:
	var slots := BandTask.run_slots(threads, rect.size.y, func(y0: int, y1: int) -> PackedFloat32Array:
		return _noise_rows(grid, rect, weights, y0, y1))
	return BandTask.stitch_blocks(slots, rect.size.x * rect.size.y)

## Rows `[y0, y1)` of [method _noise_values], as a block the band owns.
##
## The same lookup as a field's relief ([method FieldSnapshot.evaluate_band]): the sample's world
## position comes from its absolute column and row (never accumulated, never relative to
## [param rect]) and goes into the node's local space, so a sample gets the same relief whichever
## window or band computes it. A sample the mask leaves out is not looked up at all.
func _noise_rows(grid, rect: Rect2i, weights: PackedFloat32Array, y0: int, y1: int) -> PackedFloat32Array:
	var w := rect.size.x
	var rows := mini(y1, rect.size.y) - y0
	var out := BandTask.blank_block(w, rows)
	if out.is_empty():
		return out
	# FastNoiseLite locks each lookup: private instances keep the bands from serialising each other.
	var r_noise: Array[FastNoiseLite] = []
	for noise in relief_noise:
		r_noise.append(noise.duplicate())
	var count := r_noise.size()
	var r_cos := relief_cos
	var r_sin := relief_sin
	var r_sx := relief_sx
	var r_sy := relief_sy
	var r_mx := relief_mx
	var r_my := relief_my
	var r_w := relief_weight
	var r_off := relief_offset
	var r_mul := relief_mul
	var every := weights.is_empty()
	var cell: float = grid.cell
	var ox: float = grid.origin.x
	var bx: float = rect.position.x
	var bmat := inv_xform.basis
	var ovec := inv_xform.origin
	var ny := noise_y
	for y in rows:
		var gz: float = grid.world_z(rect.position.y + y0 + y)
		var krow := (y0 + y) * w
		var orow := y * w
		for x in w:
			if not every and weights[krow + x] <= 0.0:
				continue
			var gx: float = ox + (bx + x) * cell
			var l := bmat * Vector3(gx, ny, gz) + ovec
			var s := 0.0
			for k in count:
				var px := l.x * r_mx[k]
				var pz := l.z * r_my[k]
				var u := (px * r_cos[k] - pz * r_sin[k]) / r_sx[k]
				var v := (px * r_sin[k] + pz * r_cos[k]) / r_sy[k]
				var n: float = r_noise[k].get_noise_2d(u, v) * r_w[k] + r_off[k]
				if r_mul[k] == 1:
					s *= 1.0 + n
				else:
					s += n
			out[orow + x] = s
	return out

## Scale [param weights] by the flatten shape over [param rect], in bands. Returns the new weights,
## or an EMPTY array when a band did not finish. Blocks again: each band writes its own rows (see
## [BandTask]), and the band rect is passed with `y0 = 0` so the row indices start at zero inside
## the block while [method _flatten_rows] still reads the absolute world Z from the rect.
func _flatten_weights(grid, rect: Rect2i, weights: PackedFloat32Array, threads: int = 1) -> PackedFloat32Array:
	var bands := BandTask.band_count(rect.size.y, threads, BandTask.MIN_ROWS_PER_BAND)
	if bands <= 1:
		_flatten_rows(grid, rect, weights, 0, rect.size.y)
		return weights
	var slots := BandTask.run_slots(threads, rect.size.y, func(y0: int, y1: int) -> PackedFloat32Array:
		var block := BandTask.slice_block(weights, rect.size.x, y0, y1)
		var band := Rect2i(rect.position + Vector2i(0, y0), Vector2i(rect.size.x, y1 - y0))
		_flatten_rows(grid, band, block, 0, y1 - y0)
		return block)
	return BandTask.stitch_blocks(slots, rect.size.x * rect.size.y)

func _flatten_rows(grid, rect: Rect2i, weights: PackedFloat32Array, y0: int, y1: int) -> void:
	var w := rect.size.x
	for y in range(y0, mini(y1, rect.size.y)):
		var gz: float = grid.world_z(rect.position.y + y)
		var row := y * w
		for x in w:
			var k := row + x
			if weights[k] <= 0.0:
				continue
			var gx: float = grid.origin.x + (rect.position.x + x) * grid.cell
			var l := inv_xform * Vector3(gx, 0.0, gz)
			var d := Raster.shape_distance(shape, l.x, l.z, half)
			if d >= 1.0:
				weights[k] = 0.0
				continue
			if not falloff_lut.is_empty():
				weights[k] *= CurveLut.sample(falloff_lut, 1.0 - d)
