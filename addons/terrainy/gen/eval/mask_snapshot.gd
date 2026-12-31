@tool
extends RefCounted

## Immutable, worker-safe snapshot of a [TerrainMaskResource].
##
## [method weights] returns the mask value (0..1) for every sample of a grid rectangle. Slope
## and elevation masks read [param dest]: the map the owner is about to modify, i.e. "the
## current heightmap state" at that point of the composition.

const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")

enum Kind { REGION, TEXTURE, PATH, SLOPE, ELEVATION, PAINT }

var kind: int = Kind.REGION
var invert: bool = false
var strength: float = 1.0

# Region / texture
var inv_xform: Transform3D = Transform3D.IDENTITY
var shape: int = 0
var half: Vector2 = Vector2.ONE
var falloff_lut: PackedFloat32Array = PackedFloat32Array()
var bounds: Rect2 = Rect2()
var texture_data: PackedFloat32Array = PackedFloat32Array()
var texture_size: Vector2i = Vector2i.ZERO

# Path
var polyline: PackedVector3Array = PackedVector3Array()
var half_width: float = 1.0

# Slope / elevation
var range_min: float = 0.0
var range_max: float = 1.0
var softness: float = 0.0
var reference_y: float = 0.0

# Paint (paint grid geometry)
var paint_origin: Vector2 = Vector2.ZERO
var paint_size: float = 1.0
var paint_grid: int = 1

var signature: String = ""

## Mask weights over [param rect] (row-major, one value per grid sample). [param threads] > 1
## spreads the pass over the pool -- each band fills a block of its own, stitched here afterwards;
## a buffer several threads write is a copy-on-write race (see [BandTask]).
##
## Returns an EMPTY array when a band did not finish: the caller must then treat the mask as
## unusable rather than as "zero everywhere" (zeros are a legal mask value, and an inverted mask
## would even turn them into full strength).
func weights(grid, rect: Rect2i, dest, threads: int = 1) -> PackedFloat32Array:
	if rect.size.x <= 0 or rect.size.y <= 0:
		return PackedFloat32Array()
	var count := BandTask.band_count(rect.size.y, threads, BandTask.MIN_ROWS_PER_BAND)
	if count <= 1:
		var single := BandTask.blank_block(rect.size.x, rect.size.y)
		_weights_rows(grid, rect, dest, single, 0, rect.size.y)
		return single
	var slots := BandTask.run_slots(threads, rect.size.y, func(y0: int, y1: int) -> PackedFloat32Array:
		var block := BandTask.blank_block(rect.size.x, y1 - y0)
		# The band's own rect, with y0 = 0: world coordinates from the absolute position, row
		# indices from zero inside the block.
		var band := Rect2i(rect.position + Vector2i(0, y0), Vector2i(rect.size.x, y1 - y0))
		_weights_rows(grid, band, dest, block, 0, y1 - y0)
		return block)
	var out := BandTask.stitch_blocks(slots, rect.size.x * rect.size.y)
	if out.is_empty():
		push_error("[Terrainy] mask bands did not all finish: the mask is unusable for this compose")
	return out

## Fill rows `[y0, y1)` of [param out] (laid out like [param rect], row-major).
func _weights_rows(grid, rect: Rect2i, dest, out: PackedFloat32Array, y0: int, y1: int) -> void:
	var rows := y1 - y0
	if rows <= 0:
		return
	var band := Rect2i(rect.position + Vector2i(0, y0), Vector2i(rect.size.x, rows))
	var base := y0 * rect.size.x
	match kind:
		Kind.REGION:
			_region(grid, band, out, base)
		Kind.TEXTURE:
			_texture(grid, band, out, base)
		Kind.PATH:
			_path(grid, band, out, base)
		Kind.SLOPE:
			_slope(grid, band, dest, out, base)
		Kind.ELEVATION:
			_elevation(band, dest, out, base)
		Kind.PAINT:
			_paint(grid, band, out, base)
	if invert or strength != 1.0:
		var i := base
		var last := base + rect.size.x * rows
		while i < last:
			var v := out[i]
			if invert:
				v = 1.0 - v
			out[i] = clampf(v * strength, 0.0, 1.0)
			i += 1


## Mask value at one world position (queries, scatter). [param height] is the generator-local
## terrain height and [param slope_deg] the slope there; only slope/elevation masks use them.
func value_at(wx: float, wz: float, height: float, slope_deg: float) -> float:
	var v := 0.0
	match kind:
		Kind.REGION:
			var l := inv_xform * Vector3(wx, 0.0, wz)
			var d := Raster.shape_distance(shape, l.x, l.z, half)
			v = 0.0 if d >= 1.0 else (CurveLut.sample(falloff_lut, 1.0 - d) if not falloff_lut.is_empty() else 1.0)
		Kind.TEXTURE:
			var l := inv_xform * Vector3(wx, 0.0, wz)
			v = _texture_at(l.x, l.z)
		Kind.PATH:
			# Bucketed index instead of a linear scan: this is the scatter hot path (one call per
			# candidate), and the demo's tree mask is a corridor along a ~300-segment route.
			var n := Raster.polyline_index(polyline, maxf(half_width, 1.0)).nearest(wx, wz)
			v = _path_weight(n.x)
		Kind.SLOPE:
			v = _band(slope_deg)
		Kind.ELEVATION:
			v = _band(height + reference_y)
		Kind.PAINT:
			v = _paint_at(wx, wz)
	if invert:
		v = 1.0 - v
	return clampf(v * strength, 0.0, 1.0)

func _band(value: float) -> float:
	var s := maxf(softness, 0.0)
	if s <= 0.0:
		return 1.0 if value >= range_min and value <= range_max else 0.0
	return Raster.smoothstep01(range_min - s, range_min, value) * (1.0 - Raster.smoothstep01(range_max, range_max + s, value))

func _region(grid, rect: Rect2i, out: PackedFloat32Array, base: int) -> void:
	var w := rect.size.x
	var has_lut := not falloff_lut.is_empty()
	for y in rect.size.y:
		var gz: float = grid.world_z(rect.position.y + y)
		var row := base + y * w
		for x in w:
			var gx: float = grid.origin.x + (rect.position.x + x) * grid.cell
			var l := inv_xform * Vector3(gx, 0.0, gz)
			var d := Raster.shape_distance(shape, l.x, l.z, half)
			if d >= 1.0:
				continue
			out[row + x] = CurveLut.sample(falloff_lut, 1.0 - d) if has_lut else 1.0

func _texture_at(lx: float, lz: float) -> float:
	if texture_size.x <= 0 or absf(lx) > half.x or absf(lz) > half.y:
		return 0.0
	var u := (lx / half.x) * 0.5 + 0.5
	var v := (lz / half.y) * 0.5 + 0.5
	return Raster.sample_buffer(texture_data, texture_size, u * (texture_size.x - 1), v * (texture_size.y - 1))

func _texture(grid, rect: Rect2i, out: PackedFloat32Array, base: int) -> void:
	var w := rect.size.x
	for y in rect.size.y:
		var gz: float = grid.world_z(rect.position.y + y)
		var row := base + y * w
		for x in w:
			var gx: float = grid.origin.x + (rect.position.x + x) * grid.cell
			var l := inv_xform * Vector3(gx, 0.0, gz)
			out[row + x] = _texture_at(l.x, l.z)

func _path_weight(d: float) -> float:
	if d >= half_width:
		return 0.0
	var e := 1.0 - d / maxf(half_width, 0.0001)
	return CurveLut.sample(falloff_lut, e) if not falloff_lut.is_empty() else 1.0

## Rasterizes its own rows: a polyline segment only visits the samples of its own bounding box,
## so banding the rect does not change any distance value.
func _path(grid, rect: Rect2i, out: PackedFloat32Array, base: int) -> void:
	var raster := Raster.rasterize_polyline(polyline, half_width, grid, rect)
	var dist: PackedFloat32Array = raster["dist"]
	var w := rect.size.x
	# [method _path_weight] and [method CurveLut.sample] inlined, same arithmetic: a method call on
	# this object per corridor sample also serialises the bands on the engine.
	var hw := half_width
	var div := maxf(hw, 0.0001)
	var lut := falloff_lut
	var n := lut.size()
	var flast := float(n - 1)
	var top: float = lut[n - 1] if n > 0 else 1.0
	for i in w * rect.size.y:
		var d: float = dist[i]
		if d < hw:
			var v := 1.0
			if n > 0:
				var f := clampf(1.0 - d / div, 0.0, 1.0) * flast
				var k := int(f)
				v = top if k >= n - 1 else lerpf(lut[k], lut[k + 1], f - k)
			out[base + i] = v

func _slope(grid, rect: Rect2i, dest, out: PackedFloat32Array, base: int) -> void:
	if dest == null:
		return
	var w := rect.size.x
	var inv: float = 1.0 / (2.0 * grid.cell)
	for y in rect.size.y:
		var gy := rect.position.y + y
		var row := base + y * w
		for x in w:
			var gx := rect.position.x + x
			var dx: float = (dest.get_at(gx + 1, gy, dest.get_at(gx, gy)) - dest.get_at(gx - 1, gy, dest.get_at(gx, gy))) * inv
			var dz: float = (dest.get_at(gx, gy + 1, dest.get_at(gx, gy)) - dest.get_at(gx, gy - 1, dest.get_at(gx, gy))) * inv
			out[row + x] = _band(rad_to_deg(atan(sqrt(dx * dx + dz * dz))))

func _elevation(rect: Rect2i, dest, out: PackedFloat32Array, base: int) -> void:
	if dest == null:
		return
	var w := rect.size.x
	for y in rect.size.y:
		var row := base + y * w
		for x in w:
			out[row + x] = _band(dest.get_at(rect.position.x + x, rect.position.y + y) + reference_y)


func _paint_at(wx: float, wz: float) -> float:
	if texture_size.x <= 0:
		return 0.0
	var px := (wx - paint_origin.x) / paint_size * paint_grid - 0.5
	var py := (wz - paint_origin.y) / paint_size * paint_grid - 0.5
	return Raster.sample_buffer(texture_data, texture_size, px, py)

func _paint(grid, rect: Rect2i, out: PackedFloat32Array, base: int) -> void:
	var w := rect.size.x
	for y in rect.size.y:
		var gz: float = grid.world_z(rect.position.y + y)
		var row := base + y * w
		for x in w:
			out[row + x] = _paint_at(grid.origin.x + (rect.position.x + x) * grid.cell, gz)
