@tool
extends RefCounted

## Stage 6: folds procedural surface contributions and TEXTURE paint layers into one R8 weight
## plane per palette layer (the documented custom-material contract, see api.md):
##
##     terrainy_weight_planes[i] = claim of palette layer i (0..1), sum over layers <= 1
##
## A claim texel is the weight the height pass spent on the owning field: the unit's own recorded
## weight map (falloff, strength, mask, and the clamp a target-mode blend applies) times the factor
## every enclosing group puts on it -- published by the composer on the map itself
## ([constant HMap.WEIGHT_SCALE_META]) so this stage never re-derives a weight of its own -- times the
## contribution's own strength, saturated to 0..1 (the range of a palette blend factor; the plane is
## R8, so a weight the height pass spent above 1 reads as a full claim).
##
## Order: REPLACE contributions first (stacked like repeated mixes, gated contributions scaled
## by the layer's own height/slope blend), then TEXTURE paint layers in layer order. A paint
## value p for layer k scales every claim by (1 - p) and adds p to layer k, so paint wins over
## contributions where painted. ADD / SUPPRESS contributions go to the RG8 modulation planes.
##
## Plane resolution: the paint grid when a TEXTURE layer holds paint, otherwise the composition
## grid. Worker safe.

const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const HMap = preload("res://addons/terrainy/gen/eval/hmap.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")

const PaintKind = TerrainPaintLayer.PaintKind

## Inputs are captured on the main thread with [method capture_palette].
## [param units]: Array of {node_id, contributions}; [param unit_weights]: node_id -> HMap;
## [param heights]: final full-grid HMap; [param paint]: paint layer snapshots;
## [param palette]: Array of layer param dictionaries (see capture_palette).
## [param size_override] forces the plane size (stroke updates keep the current planes);
## [param region] limits the work to a plane pixel rect: the returned images then cover only
## that rect (`"region"` in the result) and are meant to be blitted into the current planes.
## [param threads] bands the claim and modulation passes (row bands, bit-identical to one thread).
## Resolution the claim/modulation planes are built at.
##
## Painting happens on `paint_grid` (1024 by default), but the planes are sampled per rendered texel:
## at 1024 texels over a 2048 m terrain every layer transition is quantised to a 2 m block, which reads
## as exactly the "I can see the cells" artefact - independent of the terrain's own cell size. They are
## therefore built at [param array_size] (`texture_array_size`, 2048 by default), capped by the
## composition grid so the planes never exceed the height data they describe.
static func plane_size_for(grid, paint: Array, palette_size: int, paint_grid: int, array_size: int = 0) -> int:
	for layer in paint:
		if int(layer["kind"]) == PaintKind.TEXTURE:
			var target: int = int(layer["texture_layer"])
			if target >= 0 and target < palette_size:
				var cr: Rect2i = layer["content_rect"]
				if cr.size.x > 0 and cr.size.y > 0:
					return mini(array_size, grid.samples) if array_size > 0 else paint_grid
	return grid.samples

static func build(grid, world: Rect2, heights, units: Array, unit_weights: Dictionary, paint: Array, palette: Array, paint_grid: int, size_override: int = -1, region: Rect2i = Rect2i(), array_size: int = 0, threads: int = 1) -> Dictionary:
	var n := palette.size()
	var texture_layers: Array = []
	for layer in paint:
		if int(layer["kind"]) == PaintKind.TEXTURE:
			var target: int = int(layer["texture_layer"])
			if target >= 0 and target < n:
				var cr: Rect2i = layer["content_rect"]
				if cr.size.x > 0 and cr.size.y > 0:
					texture_layers.append(layer)
	var claim_units: Array = []
	var mod_units: Array = []
	for u in units:
		# A unit that blended nothing (a hole-only or empty group, a field with an empty map) has an
		# empty weight map: the height pass spent no weight there, so there is nothing to claim.
		var owned_weight = unit_weights.get(u["node_id"])
		if owned_weight == null or owned_weight.rect.size.x <= 0 or owned_weight.rect.size.y <= 0:
			continue
		for c in u["contributions"]:
			if int(c["layer"]) >= n:
				continue
			if int(c["mode"]) == 0:
				claim_units.append([u["node_id"], c])
			else:
				mod_units.append([u["node_id"], c])
	var size: int = size_override if size_override > 0 else plane_size_for(grid, paint, n, paint_grid, array_size)
	var full := Rect2i(0, 0, size, size)
	var area: Rect2i = full if region.size.x <= 0 or region.size.y <= 0 else region.intersection(full)
	var aw := area.size.x
	var result := {
		"size": size,
		"region": area,
		"claims": [],
		"modulation": [],
		"has_claims": not (claim_units.is_empty() and texture_layers.is_empty()),
		"has_modulation": not mod_units.is_empty(),
	}
	var claims: Array = []
	for i in n:
		var buf := PackedFloat32Array()
		buf.resize(aw * area.size.y)
		claims.append(buf)
	var px_world := world.size.x / float(size)
	# Sample position of plane pixel p: paint grid = pixel centers, composition grid = samples.
	# Track where `size` came from instead of comparing sizes: when paint_grid happens to equal
	# grid.samples the coordinate conventions still differ by half a cell.
	# Coordinate convention of the source maps: a plane that is *built* on the paint canvas follows it,
	# one that is finer than the canvas is sampled in composition-grid space.
	var on_paint_grid := size == paint_grid
	var hctx := _height_context(heights, grid)
	if not claim_units.is_empty():
		var jobs: Array = []
		for entry in claim_units:
			var wmap = unit_weights.get(entry[0])
			if wmap == null:
				continue
			var c: Dictionary = entry[1]
			var k: int = c["layer"]
			# The weight the height pass spent on this unit: its own recorded weight map (falloff,
			# strength, mask -- and for a target-mode blend the clamp that mode applies) times the
			# factor every enclosing group puts on it, which the composer publishes on the map
			# itself. Nothing is recomputed here; a claim that re-derived the weight from the tree
			# drifted from the height the first time a group had a strength (IX01).
			jobs.append({
				"k": k,
				"strength": float(c["strength"]),
				"gate": bool(c["gate"]),
				"scale": float(wmap.get_meta(HMap.WEIGHT_SCALE_META, 1.0)),
				"data": wmap.data,
				"wrect": wmap.rect,
				"rect": _plane_rect_for(wmap.rect, grid, world, size, on_paint_grid).intersection(area),
				"layer": palette[k],
				"y_offset": float(palette[k].get("y_offset", 0.0)),
			})
		var coord := {
			"on_paint_grid": on_paint_grid,
			"scale": _plane_scale(grid, size),
			"origin": grid.origin if grid != null else Vector2.ZERO,
			"cell": grid.cell if grid != null else 1.0,
			"world_pos": world.position,
			"px_world": px_world,
		}
		var normalize := claim_units.size() > 1
		var band_fn := func(y0: int, y1: int) -> Array:
			return _claim_rows(jobs, n, area, y0, y1, coord, hctx, normalize)
		var slots := BandTask.run_slots(threads, area.size.y, band_fn)
		if slots.has(null):
			# A band was abandoned (script error): redo the whole pass on this thread rather than
			# publish planes with a missing stripe.
			slots = [_claim_rows(jobs, n, area, 0, area.size.y, coord, hctx, normalize)]
		for j in n:
			var parts: Array = []
			for s in slots:
				parts.append(s[j])
			claims[j] = BandTask.stitch_blocks(parts, aw * area.size.y)
	# Texture paint stays on one thread: a PATH mask's `value_at` goes through
	# `Raster.polyline_index`, whose static cache is not safe to mutate from several bands.
	for layer in texture_layers:
		var k: int = layer["texture_layer"]
		var cr: Rect2i = layer["content_rect"]
		var lg: int = layer["grid"]
		var value: PackedFloat32Array = layer["value"]
		var opacity: float = layer["opacity"]
		var mask = layer["mask"]
		var scale := float(size) / float(lg)
		var rect := Rect2i(Vector2i((Vector2(cr.position) * scale).floor()) - Vector2i.ONE,
			Vector2i((Vector2(cr.size) * scale).ceil()) + Vector2i(3, 3)).intersection(area)
		for y in rect.size.y:
			var py := rect.position.y + y
			for x in rect.size.x:
				var pxi := rect.position.x + x
				var p := Raster.sample_buffer(value, Vector2i(lg, lg), (pxi + 0.5) / scale - 0.5, (py + 0.5) / scale - 0.5) * opacity
				if p <= 0.0:
					continue
				if mask != null:
					var wpos := Vector2(world.position.x + (pxi + 0.5) * px_world, world.position.y + (py + 0.5) * px_world)
					var hs: Vector2 = height_slope_deg_at(heights, grid, grid.sample_of(wpos))
					p *= mask.value_at(wpos.x, wpos.y, hs.x, hs.y)
					if p <= 0.0:
						continue
				p = minf(p, 1.0)
				var i := (py - area.position.y) * aw + pxi - area.position.x
				for j in n:
					var b: PackedFloat32Array = claims[j]
					b[i] *= 1.0 - p
				var bk: PackedFloat32Array = claims[k]
				bk[i] += p
	for i in n:
		var buf: PackedFloat32Array = claims[i]
		result["claims"].append(_to_r8(buf, aw, area.size.y))
	if not mod_units.is_empty() and area == full:
		var s: int = grid.samples
		var jobs: Array = []
		var modded := {}
		for entry in mod_units:
			var wmap = unit_weights.get(entry[0])
			if wmap == null:
				continue
			var c: Dictionary = entry[1]
			var k: int = c["layer"]
			modded[k] = true
			jobs.append({
				"k": k,
				"channel": 0 if int(c["mode"]) == 1 else 1,
				"strength": float(c["strength"]),
				"gate": bool(c["gate"]),
				"data": wmap.data,
				"wrect": wmap.rect,
				"layer": palette[k],
				"y_offset": float(palette[k].get("y_offset", 0.0)),
			})
		var layers: Array = modded.keys()
		layers.sort()
		var band_fn := func(y0: int, y1: int) -> Dictionary:
			return _mod_rows(jobs, layers, s, y0, y1, hctx)
		var slots := BandTask.run_slots(threads, s, band_fn)
		if slots.has(null):
			slots = [_mod_rows(jobs, layers, s, 0, s, hctx)]
		for i in n:
			if not modded.has(i):
				# Nothing modulates this layer: the plane is all zeros, which is what an empty RG8 image
				# is -- no `s * s * 2` float buffer (134 MB at 4096) just to convert zeros.
				result["modulation"].append(Image.create_empty(s, s, false, Image.FORMAT_RG8))
				continue
			var parts: Array = []
			for sl in slots:
				parts.append(sl[i])
			result["modulation"].append(_to_rg8(BandTask.stitch_blocks(parts, s * s * 2), s))
	return result

## Modulation planes for grid rows `[y0, y1)` only, full width: one `samples x rows` RG8 image per
## palette layer (zeros where nothing modulates that layer). This is what a dirty-rect compose blits
## into the previous planes; the rows are [method build]'s full pass, same jobs, same arithmetic.
## `has_modulation` is what [method build] would report for the whole plane.
##
## [param x0] / [param x1] (optional) crop the returned images to those columns: the rows are still
## computed whole, but the commit then blits only the part that can have changed.
static func modulation_rows(grid, heights, units: Array, unit_weights: Dictionary, palette: Array,
		y0: int, y1: int, threads: int = 1, x0: int = -1, x1: int = -1) -> Dictionary:
	var n := palette.size()
	var jobs: Array = []
	var modded := {}
	for u in units:
		var wmap = unit_weights.get(u["node_id"])
		if wmap == null or wmap.rect.size.x <= 0 or wmap.rect.size.y <= 0:
			continue
		for c in u["contributions"]:
			var k: int = int(c["layer"])
			if k >= n or int(c["mode"]) == 0:
				continue
			modded[k] = true
			jobs.append({
				"k": k,
				"channel": 0 if int(c["mode"]) == 1 else 1,
				"strength": float(c["strength"]),
				"gate": bool(c["gate"]),
				"data": wmap.data,
				"wrect": wmap.rect,
				"layer": palette[k],
				"y_offset": float(palette[k].get("y_offset", 0.0)),
			})
	var s: int = grid.samples
	var r0 := clampi(y0, 0, s)
	var r1 := clampi(y1, r0, s)
	var c0 := 0 if x0 < 0 else clampi(x0, 0, s)
	var c1 := s if x1 < 0 else clampi(x1, c0, s)
	var out := {"has_modulation": not jobs.is_empty(), "y0": r0, "rows": r1 - r0, "x0": c0,
		"columns": c1 - c0, "images": []}
	if jobs.is_empty() or r1 <= r0:
		return out
	var layers: Array = modded.keys()
	layers.sort()
	var hctx := _height_context(heights, grid)
	var slots := BandTask.run_slots(threads, r1 - r0, func(a: int, b: int) -> Dictionary:
		return _mod_rows(jobs, layers, s, r0 + a, r0 + b, hctx))
	if slots.has(null):
		slots = [_mod_rows(jobs, layers, s, r0, r1, hctx)]
	for i in n:
		if not modded.has(i):
			# Zeros, like the full build's plane for a layer nothing modulates -- also where a removed
			# contribution used to modulate it, so its rows must be cleared, not skipped.
			out["images"].append(Image.create_empty(c1 - c0, r1 - r0, false, Image.FORMAT_RG8))
			continue
		var parts: Array = []
		for sl in slots:
			parts.append(sl[i])
		var buf := BandTask.stitch_blocks(parts, s * (r1 - r0) * 2)
		var img := Image.create_from_data(s, r1 - r0, false, Image.FORMAT_RGF, buf.to_byte_array())
		img.convert(Image.FORMAT_RG8)
		if c0 > 0 or c1 < s:
			img = img.get_region(Rect2i(c0, 0, c1 - c0, r1 - r0))
		out["images"].append(img)
	return out

## Plane rows `[y0, y1)` of [param area] (area-relative) for every claim job: one private block per
## palette layer, `(y1 - y0) * area.size.x` wide. Per pixel this is exactly [method _grid_coord],
## [method HMap.sample_bilinear] / [method HMap.get_at] and [method _gate], inlined over packed arrays:
## a call into an object from a band thread serialises on the engine (a trivial method call measured
## 0.14x at 8 threads), so a banded pixel loop must not make one.
static func _claim_rows(jobs: Array, n: int, area: Rect2i, y0: int, y1: int, coord: Dictionary,
		hctx: Dictionary, normalize: bool) -> Array:
	var aw := area.size.x
	var rows := y1 - y0
	var blocks: Array = []
	for j in n:
		blocks.append(BandTask.blank_block(aw, rows))
	var on_paint_grid: bool = coord["on_paint_grid"]
	var pscale: float = coord["scale"]
	var identity := is_equal_approx(pscale, 1.0)
	var g_origin: Vector2 = coord["origin"]
	var g_cell: float = coord["cell"]
	var wpos: Vector2 = coord["world_pos"]
	var px_world: float = coord["px_world"]
	var band_top := area.position.y + y0
	var band_end := area.position.y + y1
	for job in jobs:
		var rect: Rect2i = job["rect"]
		var ry0 := maxi(rect.position.y, band_top)
		var ry1 := mini(rect.end.y, band_end)
		if ry1 <= ry0 or rect.size.x <= 0:
			continue
		var buf: PackedFloat32Array = blocks[int(job["k"])]
		var wd: PackedFloat32Array = job["data"]
		var wr: Rect2i = job["wrect"]
		var wx0 := wr.position.x
		var wy0 := wr.position.y
		var ww := wr.size.x
		var wh := wr.size.y
		var wempty := ww <= 0 or wh <= 0
		var mul: float = job["scale"]
		var strength: float = job["strength"]
		var gate: bool = job["gate"]
		var layer: Dictionary = job["layer"]
		var y_off: float = job["y_offset"]
		for py in range(ry0, ry1):
			var row := (py - band_top) * aw - area.position.x
			for x in rect.size.x:
				var pxi := rect.position.x + x
				var g: Vector2
				if not on_paint_grid:
					g = Vector2(pxi, py) if identity else Vector2(float(pxi) / pscale, float(py) / pscale)
				else:
					var wx := wpos.x + (pxi + 0.5) * px_world
					var wz := wpos.y + (py + 0.5) * px_world
					g = (Vector2(wx, wz) - g_origin) / g_cell
				var v := 0.0
				if on_paint_grid:
					if not wempty:
						var fx := clampf(g.x - wx0, 0.0, float(ww - 1))
						var fy := clampf(g.y - wy0, 0.0, float(wh - 1))
						var x0 := int(fx)
						var yy0 := int(fy)
						var x1 := mini(x0 + 1, ww - 1)
						var yy1 := mini(yy0 + 1, wh - 1)
						var tx := fx - x0
						var a := lerpf(wd[yy0 * ww + x0], wd[yy0 * ww + x1], tx)
						var b := lerpf(wd[yy1 * ww + x0], wd[yy1 * ww + x1], tx)
						v = lerpf(a, b, fy - yy0)
				else:
					var sx := int(g.x)
					var sy := int(g.y)
					if sx >= wx0 and sy >= wy0 and sx < wx0 + ww and sy < wy0 + wh:
						v = wd[(sy - wy0) * ww + (sx - wx0)]
				# The plane is R8 and a palette weight is a 0..1 blend factor, so a weight above
				# 1 saturates here -- the one clamp left in the chain.
				v = clampf(v * mul * strength, 0.0, 1.0)
				if v <= 0.0:
					continue
				if gate:
					v *= _gate_packed(layer, y_off, hctx, g)
				var i := row + pxi
				buf[i] = 1.0 - (1.0 - buf[i]) * (1.0 - v)
	# Claims on several layers saturate at a total of 1 (proportional share). Per pixel, so a band
	# normalises its own rows exactly as the whole-plane pass did.
	if normalize:
		_normalize_total(blocks, aw * rows)
	return blocks

## Grid rows `[y0, y1)` of the modulation planes: one private `(y1 - y0) * s * 2` block per layer in
## [param layers], keyed by layer index. Same arithmetic as the former whole-plane loop.
static func _mod_rows(jobs: Array, layers: Array, s: int, y0: int, y1: int, hctx: Dictionary) -> Dictionary:
	var blocks := {}
	for k in layers:
		blocks[k] = BandTask.blank_block(s * 2, y1 - y0)
	for job in jobs:
		var r: Rect2i = job["wrect"]
		var ry0 := maxi(r.position.y, y0)
		var ry1 := mini(r.end.y, y1)
		if ry1 <= ry0:
			continue
		var b: PackedFloat32Array = blocks[int(job["k"])]
		var wd: PackedFloat32Array = job["data"]
		var rw := r.size.x
		var rx0 := r.position.x
		var channel: int = job["channel"]
		var strength: float = job["strength"]
		var gate: bool = job["gate"]
		var layer: Dictionary = job["layer"]
		var y_off: float = job["y_offset"]
		for gy in range(ry0, ry1):
			var src := (gy - r.position.y) * rw
			var dst := (gy - y0) * s
			for x in rw:
				var v: float = clampf(wd[src + x] * strength, 0.0, 1.0)
				if v <= 0.0:
					continue
				if gate:
					v *= _gate_packed(layer, y_off, hctx, Vector2(rx0 + x, gy))
				var i := (dst + rx0 + x) * 2 + channel
				b[i] = 1.0 - (1.0 - b[i]) * (1.0 - v)
	return blocks

## What [method _gate] reads from `heights` and `grid`, pulled out once so a band never touches
## either object.
static func _height_context(heights, grid) -> Dictionary:
	if heights == null or grid == null:
		return {}
	return {
		"data": heights.data,
		"rect": heights.rect,
		"samples": int(grid.samples),
		"inv": 1.0 / (2.0 * grid.cell),
	}

## [method _gate] over a [method _height_context]: same reads, same fallback (0.0 outside the map),
## same arithmetic.
static func _gate_packed(layer: Dictionary, y_off: float, hctx: Dictionary, g: Vector2) -> float:
	if hctx.is_empty():
		return 1.0
	var hd: PackedFloat32Array = hctx["data"]
	var hr: Rect2i = hctx["rect"]
	var last: int = hctx["samples"] - 1
	var inv: float = hctx["inv"]
	var gx := clampi(int(round(g.x)), 0, last)
	var gy := clampi(int(round(g.y)), 0, last)
	var x0 := hr.position.x
	var y0 := hr.position.y
	var w := hr.size.x
	var xm := maxi(gx - 1, 0)
	var xp := mini(gx + 1, last)
	var ym := maxi(gy - 1, 0)
	var yp := mini(gy + 1, last)
	var inside_c := gx >= x0 and gy >= y0 and gx < hr.end.x and gy < hr.end.y
	var h: float = (hd[(gy - y0) * w + (gx - x0)] if inside_c else 0.0) + y_off
	var h_xp: float = hd[(gy - y0) * w + (xp - x0)] if (xp >= x0 and gy >= y0 and xp < hr.end.x and gy < hr.end.y) else 0.0
	var h_xm: float = hd[(gy - y0) * w + (xm - x0)] if (xm >= x0 and gy >= y0 and xm < hr.end.x and gy < hr.end.y) else 0.0
	var h_yp: float = hd[(yp - y0) * w + (gx - x0)] if (gx >= x0 and yp >= y0 and gx < hr.end.x and yp < hr.end.y) else 0.0
	var h_ym: float = hd[(ym - y0) * w + (gx - x0)] if (gx >= x0 and ym >= y0 and gx < hr.end.x and ym < hr.end.y) else 0.0
	var dx: float = (h_xp - h_xm) * inv
	var dz: float = (h_yp - h_ym) * inv
	var slope := atan(sqrt(dx * dx + dz * dz))
	return MaterialBuilder.layer_weight(layer, h, slope, 0.0)

## The plane is not always the composition grid: `texture_array_size` caps it (min(array, samples),
## 2048 over 4097 at the demo), and the paint canvas is a third size. Only `size == grid.samples`
## makes the plane pixel index equal a grid sample index; every other size has to be scaled, or the
## claim is written at the wrong world position (a 2048 px plane over 4097 samples halved every
## coordinate, so the demo's volcano claim appeared 600 m from the volcano).
static func _plane_scale(grid, size: int) -> float:
	if grid == null or grid.samples <= 0:
		return 1.0
	return float(size) / float(grid.samples)

static func _plane_rect_for(map_rect: Rect2i, grid, world: Rect2, size: int, on_paint_grid: bool) -> Rect2i:
	if not on_paint_grid:
		var scale := _plane_scale(grid, size)
		if is_equal_approx(scale, 1.0):
			return map_rect
		return Rect2i(
			Vector2i(floor(map_rect.position.x * scale), floor(map_rect.position.y * scale)) - Vector2i.ONE,
			Vector2i(ceil(map_rect.size.x * scale), ceil(map_rect.size.y * scale)) + Vector2i(2, 2)
		).intersection(Rect2i(0, 0, size, size))
	var w: Rect2 = grid.world_of_rect(map_rect)
	var px := world.size.x / float(size)
	var x0 := int(floor((w.position.x - world.position.x) / px)) - 1
	var y0 := int(floor((w.position.y - world.position.y) / px)) - 1
	var x1 := int(ceil((w.end.x - world.position.x) / px)) + 1
	var y1 := int(ceil((w.end.y - world.position.y) / px)) + 1
	return Rect2i(x0, y0, x1 - x0, y1 - y0).intersection(Rect2i(0, 0, size, size))

static func _grid_coord(px: int, py: int, grid, world: Rect2, size: int, on_paint_grid: bool, px_world: float) -> Vector2:
	if not on_paint_grid:
		# Plane pixel -> grid sample. Identity only when the plane *is* the composition grid.
		var scale := _plane_scale(grid, size)
		if is_equal_approx(scale, 1.0):
			return Vector2(px, py)
		return Vector2(float(px) / scale, float(py) / scale)
	var wx := world.position.x + (px + 0.5) * px_world
	var wz := world.position.y + (py + 0.5) * px_world
	return grid.sample_of(Vector2(wx, wz))

static func _gate(layer: Dictionary, heights, grid, g: Vector2) -> float:
	if heights == null:
		return 1.0
	var gx := clampi(int(round(g.x)), 0, grid.samples - 1)
	var gy := clampi(int(round(g.y)), 0, grid.samples - 1)
	var h: float = heights.get_at(gx, gy) + float(layer.get("y_offset", 0.0))
	var inv = 1.0 / (2.0 * grid.cell)
	var dx: float = (heights.get_at(mini(gx + 1, grid.samples - 1), gy) - heights.get_at(maxi(gx - 1, 0), gy)) * inv
	var dz: float = (heights.get_at(gx, mini(gy + 1, grid.samples - 1)) - heights.get_at(gx, maxi(gy - 1, 0))) * inv
	var slope := atan(sqrt(dx * dx + dz * dz))
	return MaterialBuilder.layer_weight(layer, h, slope, 0.0)

## Height (generator-local) and slope (DEGREES, the unit `MaskSnapshot.value_at` expects) at a grid
## coordinate. A mask that gates paint used to be evaluated with constants (`0.0, 0.0`), so an
## elevation or slope mask on a texture layer was decided at height 0 / 0 deg - i.e. never.
static func height_slope_deg_at(heights, grid, g: Vector2) -> Vector2:
	if heights == null or grid == null:
		return Vector2.ZERO
	var gx := clampi(int(round(g.x)), 0, grid.samples - 1)
	var gy := clampi(int(round(g.y)), 0, grid.samples - 1)
	var h: float = heights.get_at(gx, gy)
	var inv = 1.0 / (2.0 * maxf(grid.cell, 0.0001))
	var dx: float = (heights.get_at(mini(gx + 1, grid.samples - 1), gy) - heights.get_at(maxi(gx - 1, 0), gy)) * inv
	var dz: float = (heights.get_at(gx, mini(gy + 1, grid.samples - 1)) - heights.get_at(gx, maxi(gy - 1, 0))) * inv
	return Vector2(h, rad_to_deg(atan(sqrt(dx * dx + dz * dz))))

static func _normalize_total(claims: Array, count: int) -> void:
	for i in count:
		var total := 0.0
		for b in claims:
			total += b[i]
		if total > 1.0:
			for b in claims:
				b[i] /= total

static func _to_r8(buf: PackedFloat32Array, w: int, h: int) -> Image:
	var img := Image.create_from_data(w, h, false, Image.FORMAT_RF, buf.to_byte_array())
	img.convert(Image.FORMAT_R8)
	return img

static func _to_rg8(buf: PackedFloat32Array, size: int) -> Image:
	var img := Image.create_from_data(size, size, false, Image.FORMAT_RGF, buf.to_byte_array())
	img.convert(Image.FORMAT_RG8)
	return img
