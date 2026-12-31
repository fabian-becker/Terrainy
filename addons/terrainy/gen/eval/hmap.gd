@tool
extends RefCounted

## A float map covering a sample rectangle of the composition grid.
##
## Field maps only cover the field's own bounds; group composites and the terrain composite
## cover the full grid. Coordinates passed to [method index_of] are absolute grid samples.

const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")

## Meta key a recorded weight map carries when the composer published the factor every enclosing
## group still applies on top of the unit's own weight (a plain number, 1.0 at the root). Stage 6
## reads it to build the claim from the weight the height pass actually spent, instead of
## recomputing `weight * strength` from the tree a second time (that double bookkeeping is IX01).
const WEIGHT_SCALE_META := "weight_scale"

var rect: Rect2i = Rect2i()
var data: PackedFloat32Array = PackedFloat32Array()

func _init(p_rect: Rect2i = Rect2i(), fill: float = 0.0) -> void:
	rect = p_rect
	data = PackedFloat32Array()
	data.resize(maxi(rect.size.x, 0) * maxi(rect.size.y, 0))
	if fill != 0.0:
		data.fill(fill)

func width() -> int:
	return rect.size.x

func height() -> int:
	return rect.size.y

func is_empty() -> bool:
	return rect.size.x <= 0 or rect.size.y <= 0

func has_sample(x: int, y: int) -> bool:
	return x >= rect.position.x and y >= rect.position.y and x < rect.end.x and y < rect.end.y

func index_of(x: int, y: int) -> int:
	return (y - rect.position.y) * rect.size.x + (x - rect.position.x)

func get_at(x: int, y: int, fallback: float = 0.0) -> float:
	if not has_sample(x, y):
		return fallback
	return data[index_of(x, y)]

func duplicate_map() -> RefCounted:
	var copy = get_script().new(Rect2i())
	copy.rect = rect
	copy.data = data.duplicate()
	return copy

## Copy of the sub rectangle [param sub] (clipped to this map). Row copies are native slices.
func extract(sub: Rect2i) -> RefCounted:
	var clipped := rect.intersection(sub)
	var out = get_script().new(Rect2i())
	out.rect = clipped
	if clipped.size.x <= 0 or clipped.size.y <= 0:
		out.rect = Rect2i(clipped.position, Vector2i.ZERO)
		return out
	var w := rect.size.x
	var ow := clipped.size.x
	if clipped == rect:
		out.data = data.duplicate()
		return out
	var buf := PackedFloat32Array()
	for y in clipped.size.y:
		var src := (clipped.position.y + y - rect.position.y) * w + (clipped.position.x - rect.position.x)
		buf.append_array(data.slice(src, src + ow))
	out.data = buf
	return out

## Write the overlapping part of [param other] into this map (rebuilds rows natively).
func paste(other) -> void:
	var clipped := rect.intersection(other.rect)
	if clipped.size.x <= 0 or clipped.size.y <= 0:
		return
	var w := rect.size.x
	var ow: int = other.rect.size.x
	var buf := PackedFloat32Array()
	var first := (clipped.position.y - rect.position.y) * w
	buf.append_array(data.slice(0, first))
	var left := clipped.position.x - rect.position.x
	var right := left + clipped.size.x
	for y in clipped.size.y:
		var gy := clipped.position.y + y
		var row := (gy - rect.position.y) * w
		var src: int = (gy - other.rect.position.y) * ow + (clipped.position.x - other.rect.position.x)
		buf.append_array(data.slice(row, row + left))
		buf.append_array(other.data.slice(src, src + clipped.size.x))
		buf.append_array(data.slice(row + right, row + w))
	buf.append_array(data.slice((clipped.end.y - rect.position.y) * w))
	data = buf

## Bilinear sample at fractional grid coordinates, clamped to the map.
func sample_bilinear(gx: float, gy: float) -> float:
	if is_empty():
		return 0.0
	var fx := clampf(gx - rect.position.x, 0.0, float(rect.size.x - 1))
	var fy := clampf(gy - rect.position.y, 0.0, float(rect.size.y - 1))
	var x0 := int(fx)
	var y0 := int(fy)
	var x1 := mini(x0 + 1, rect.size.x - 1)
	var y1 := mini(y0 + 1, rect.size.y - 1)
	var tx := fx - x0
	var ty := fy - y0
	var w := rect.size.x
	var a := lerpf(data[y0 * w + x0], data[y0 * w + x1], tx)
	var b := lerpf(data[y1 * w + x0], data[y1 * w + x1], tx)
	return lerpf(a, b, ty)

## Separable box blur (repeated -> approximately gaussian) of [param region], returned as a
## buffer laid out over that region. [param radius] is in meters, [param cell] the grid cell size.
## The blur reads a margin around the region from the whole map, so the result does not depend on
## how far the region reaches -- which is what lets paint strokes blur a sub-rect and still match
## a full-map smooth.
##
## Translation exact: each pass keeps a sliding window sum, and a running float sum carries its
## rounding from wherever it started. The sum therefore restarts (a direct `2r + 1` sum) at every
## [method blur_block]-th sample in ABSOLUTE grid coordinates, so a sample's bits depend only on the
## input within [method blur_reach] of it -- never on where the read rect happens to begin. That is
## what lets a dirty-rect compose blur a window and match the full compose byte for byte.
##
## Both passes are banded when [param threads] > 1: the horizontal pass owns rows of [param buf],
## the vertical pass owns columns, so neither band reads what another is still writing.
func blurred(region: Rect2i, radius: float, cell: float, iterations: int, threads: int = 1) -> PackedFloat32Array:
	var r := blur_cells(radius, cell)
	var block := blur_block(r)
	var read := rect.intersection(region.grow(r * iterations))
	var rw := read.size.x
	var rh := read.size.y
	if rw <= 0 or rh <= 0:
		return PackedFloat32Array()
	var buf := PackedFloat32Array()
	buf.resize(rw * rh)
	var mw: int = rect.size.x
	for y in rh:
		var src: int = (read.position.y + y - rect.position.y) * mw + (read.position.x - rect.position.x)
		for x in rw:
			buf[y * rw + x] = data[src + x]
	var tmp := PackedFloat32Array()
	tmp.resize(rw * rh)
	var inv := 1.0 / float(2 * r + 1)
	var bands := BandTask.band_count(maxi(rw, rh), threads, BandTask.MIN_ROWS_PER_BAND)
	for _it in maxi(iterations, 1):
		# Horizontal: bands own row ranges, so each one fills a block of its own and this thread
		# stitches them back. Writing [param tmp] from several threads is a copy-on-write race on a
		# packed array with more than one owner (see [BandTask]).
		if bands <= 1:
			_blur_rows(buf, tmp, rw, rh, r, inv, 0, rh, 0, read.position.x, block)
		else:
			var slots := BandTask.run_slots(threads, rh, func(y0: int, y1: int) -> PackedFloat32Array:
				var out_block := BandTask.blank_block(rw, y1 - y0)
				# `-y0 * rw` maps the absolute row index the row body reads with onto the block.
				_blur_rows(buf, out_block, rw, rh, r, inv, y0, y1, -y0 * rw, read.position.x, block)
				return out_block)
			var stitched := BandTask.stitch_blocks(slots, rw * rh)
			if stitched.is_empty():
				# Fail closed: a half-blurred buffer would be blended as if it were the smooth pass.
				push_error("[Terrainy] blur bands did not all finish")
				return PackedFloat32Array()
			tmp = stitched
		# Vertical: one thread, on purpose. The window accumulator slides from row 0, so a sample's
		# value depends on where the accumulation started -- banding the rows would move the blur's
		# last bits (and a row block cannot hold a column band anyway, its bands run over COLUMNS
		# for locality). Single threading an rw x rh pass costs less than the transpose a stitched
		# column split would need; the horizontal pass is where the bands pay off.
		_blur_cols(tmp, buf, rw, rh, r, inv, 0, rw, read.position.y, block)
	var out := PackedFloat32Array()
	out.resize(region.size.x * region.size.y)
	for y in region.size.y:
		var src := (region.position.y + y - read.position.y) * rw + (region.position.x - read.position.x)
		for x in region.size.x:
			out[y * region.size.x + x] = buf[src + x]
	return out

## Sliding-sum restart spacing of a blur of radius [param r] samples: often enough that a sample's
## bits depend on little input, rarely enough that the direct `2r + 1` sum stays a small share.
static func blur_block(r: int) -> int:
	return maxi(16, 4 * r)

## Blur radius in samples, as [method blurred] rounds it.
static func blur_cells(radius: float, cell: float) -> int:
	return maxi(int(round(radius / maxf(cell, 0.0001))), 1)

## Samples within which a [method blurred] result depends on its input, rounding included: per pass
## the restart point can lie [method blur_block] samples back and the window reaches `r` further.
static func blur_reach(radius: float, cell: float, iterations: int) -> int:
	var r := blur_cells(radius, cell)
	return maxi(iterations, 1) * (r + blur_block(r)) + 1

## Horizontal blur of rows `[y0, y1)` from [param buf] into [param dst]. [param dst_base] is added to
## the write index, so a band can hand in a block that starts at row [param y0] (`-y0 * rw`) while
## still reading [param buf] at its absolute rows. [param x_abs0] is the grid column of buffer column
## 0: the window sum restarts where `(x_abs0 + x) % block == 0` (see [method blurred]).
func _blur_rows(buf: PackedFloat32Array, dst: PackedFloat32Array, rw: int, rh: int, r: int,
		inv: float, y0: int, y1: int, dst_base: int = 0, x_abs0: int = 0, block: int = 16) -> void:
	for y in range(y0, mini(y1, rh)):
		var row := y * rw
		var x := 0
		while x < rw:
			var seg_end := mini(rw, x + block - posmod(x_abs0 + x, block))
			var acc := 0.0
			for k in range(x - r, x + r + 1):
				acc += buf[row + clampi(k, 0, rw - 1)]
			for xx in range(x, seg_end):
				dst[dst_base + row + xx] = acc * inv
				acc += buf[row + mini(xx + r + 1, rw - 1)] - buf[row + maxi(xx - r, 0)]
			x = seg_end

## Vertical twin of [method _blur_rows]; [param y_abs0] is the grid row of buffer row 0.
func _blur_cols(tmp: PackedFloat32Array, buf: PackedFloat32Array, rw: int, rh: int, r: int,
		inv: float, x0: int, x1: int, y_abs0: int = 0, block: int = 16) -> void:
	for x in range(x0, mini(x1, rw)):
		var y := 0
		while y < rh:
			var seg_end := mini(rh, y + block - posmod(y_abs0 + y, block))
			var acc := 0.0
			for k in range(y - r, y + r + 1):
				acc += tmp[clampi(k, 0, rh - 1) * rw + x]
			for yy in range(y, seg_end):
				buf[yy * rw + x] = acc * inv
				acc += tmp[mini(yy + r + 1, rh - 1) * rw + x] - tmp[maxi(yy - r, 0) * rw + x]
			y = seg_end


func to_image() -> Image:
	if is_empty():
		return null
	return Image.create_from_data(rect.size.x, rect.size.y, false, Image.FORMAT_RF, data.to_byte_array())

static func from_image(image: Image, at: Vector2i = Vector2i.ZERO) -> RefCounted:
	var map = load("res://addons/terrainy/gen/eval/hmap.gd").new(Rect2i(at, image.get_size()))
	var copy := image
	if image.get_format() != Image.FORMAT_RF:
		copy = image.duplicate()
		copy.convert(Image.FORMAT_RF)
	map.data = copy.get_data().to_float32_array()
	return map

func min_max() -> Vector2:
	if data.is_empty():
		return Vector2.ZERO
	var lo := INF
	var hi := -INF
	for v in data:
		lo = minf(lo, v)
		hi = maxf(hi, v)
	return Vector2(lo, hi)
