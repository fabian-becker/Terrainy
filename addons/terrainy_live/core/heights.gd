extends RefCounted

## The CPU's copy of the ground, for picking, queries and collision. It is as old as the last time
## the terrain settled. All positions are in the terrain's own space.

const CHUNK := 64

var samples := 0
var cell := 1.0
var values := PackedFloat32Array()
## Lowest and highest point of each chunk.
var ranges := PackedVector2Array()

func is_empty() -> bool:
	return values.is_empty()

func half() -> float:
	return (samples - 1) * cell * 0.5

func contains(p: Vector2) -> bool:
	return absf(p.x) <= half() and absf(p.y) <= half()

func height(p: Vector2) -> float:
	if values.is_empty():
		return 0.0
	var g := ((p + Vector2.ONE * half()) / cell).clampf(0.0, samples - 1)
	var x := mini(int(g.x), samples - 2)
	var z := mini(int(g.y), samples - 2)
	var i := z * samples + x
	var fx := g.x - x
	var fz := g.y - z
	# The two triangles the cell is drawn and collided with, not a smooth blend of its corners.
	if fx + fz <= 1.0:
		return values[i] + (values[i + 1] - values[i]) * fx + (values[i + samples] - values[i]) * fz
	var far := values[i + samples + 1]
	return far + (values[i + samples] - far) * (1.0 - fx) + (values[i + 1] - far) * (1.0 - fz)

func normal(p: Vector2) -> Vector3:
	return Vector3(height(p - Vector2(cell, 0)) - height(p + Vector2(cell, 0)), 2.0 * cell,
		height(p - Vector2(0, cell)) - height(p + Vector2(0, cell))).normalized()

## Where a ray first meets the ground from above, or [constant Vector3.INF].
func raycast(from: Vector3, direction: Vector3) -> Vector3:
	if values.is_empty() or direction.is_zero_approx():
		return Vector3.INF
	var d := direction.normalized()
	var low := INF
	var high := -INF
	for r in ranges:
		low = minf(low, r.x)
		high = maxf(high, r.y)
	var h := half()
	var box := AABB(Vector3(-h, low - 0.01, -h), Vector3(2 * h, high - low + 0.02, 2 * h))
	var t := 0.0
	if not box.has_point(from):
		var entry = box.intersects_ray(from, d)
		if entry == null:
			return Vector3.INF
		t = (entry - from).length()
	var t_end := t + box.size.length()
	var flat := Vector2(d.x, d.z).length()
	var side := (samples - 1) / CHUNK
	var last := t
	var above := false
	while t <= t_end:
		var p := from + d * t
		if p.y >= height(Vector2(p.x, p.z)):
			if above and not box.grow(cell).has_point(p):
				return Vector3.INF
			above = true
			last = t
		elif above:
			for i in 16:
				var mid := (last + t) * 0.5
				var q := from + d * mid
				if q.y >= height(Vector2(q.x, q.z)):
					last = mid
				else:
					t = mid
			var hit := from + d * last
			return hit if contains(Vector2(hit.x, hit.z)) else Vector3.INF
		# Over a chunk that is all below the ray here, take the drop to its top in one step.
		var c := ((Vector2(p.x, p.z) + Vector2.ONE * h) / (cell * CHUNK)).floor().clampf(0, side - 1)
		var clear := p.y - ranges[int(c.y) * side + int(c.x)].y
		var step := cell * 0.75
		if clear > 0.0:
			var to_edge := INF
			if flat > 1e-6:
				var local := Vector2(p.x, p.z) + Vector2.ONE * h - c * cell * CHUNK
				if absf(d.x) > 1e-6:
					to_edge = minf(to_edge, ((cell * CHUNK if d.x > 0.0 else 0.0) - local.x) / d.x)
				if absf(d.z) > 1e-6:
					to_edge = minf(to_edge, ((cell * CHUNK if d.z > 0.0 else 0.0) - local.y) / d.z)
			var to_top := clear / -d.y if d.y < -1e-6 else INF
			step = maxf(minf(to_edge, to_top), step) if minf(to_edge, to_top) < INF else step
		t += step
	return Vector3.INF
