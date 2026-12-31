@tool
extends RefCounted

## What a click in the viewport selects when there is ground under the mouse. The editor cannot see
## the ground: it finds the lake behind the hill, or nothing.

## The node to select instead of [param picked], the editor's own choice. Null when that is right:
## it is in front of the ground, or it was picked by an icon or a handle.
static func instead_of(picked: Array, terrains: Array, from: Vector3, direction: Vector3) -> Node:
	var ground := INF
	var terrain: Terrain
	var at := Vector3.INF
	for candidate: Terrain in terrains:
		var hit := candidate.raycast(from, direction) if candidate.is_visible_in_tree() else Vector3.INF
		if hit.is_finite() and from.distance_to(hit) < ground:
			ground = from.distance_to(hit)
			terrain = candidate
			at = hit
	if terrain == null or picked.size() > 1:
		return null
	if picked.size() == 1:
		var shown := distance_to(picked[0], from, direction)
		if not is_finite(shown) or shown <= ground:
			return null
	return what_made(terrain, at)

## How far away a ray meets what [param node] and its children show. INF when it does not.
static func distance_to(node: Node, from: Vector3, direction: Vector3) -> float:
	var best := INF
	for shown: Node in [node] + node.find_children("*", "GeometryInstance3D", true, false):
		if not shown is GeometryInstance3D or not shown.is_visible_in_tree() or is_zero_approx(shown.global_basis.determinant()):
			continue
		var inv: Transform3D = shown.global_transform.affine_inverse()
		var local_from := inv * from
		var local_direction := (inv.basis * direction).normalized()
		var hit := Vector3.INF
		if shown is MeshInstance3D:
			var triangles: TriangleMesh = shown.mesh.generate_triangle_mesh() if shown.mesh != null else null
			var found := triangles.intersect_ray(local_from, local_direction) if triangles != null else {}
			if not found.is_empty():
				hit = found["position"]
		else:
			# No triangles to ask: its box is never further away than the thing itself.
			var box: AABB = shown.get_aabb()
			var entry = local_from if box.has_point(local_from) else box.intersects_ray(local_from, local_direction)
			if entry != null:
				hit = entry
		if hit.is_finite():
			best = minf(best, from.distance_to(shown.global_transform * hit))
	return best

## The area or path that shapes [param terrain] most at a global point, or the terrain itself. Being
## near the middle counts, and so does being small: the edge of a big valley does not win over the hill
## in it, and the edge of a small knoll does not win over the hill next to it.
static func what_made(terrain: Terrain, at: Vector3) -> Node:
	var best: Node = terrain
	var best_score := 0.0
	for node in terrain.find_children("*", "Node3D", true, false):
		if not node.is_visible_in_tree():
			continue
		var middle := 0.0
		var across := 1.0
		if node is TerrainArea:
			var p: Vector3 = node.to_local(at)
			var q: Vector2 = Vector2(p.x, p.z).abs() / (node.size * 0.5)
			middle = 1.0 - (maxf(q.x, q.y) if node.shape == TerrainArea.Shape.RECTANGLE else q.length())
			var scale: Vector3 = node.global_basis.get_scale()
			across = minf(node.size.x * scale.x, node.size.y * scale.z)
		elif node is TerrainPath and node.curve != null and node.curve.point_count > 1:
			var p: Vector3 = node.to_local(at)
			for i in 3:
				# The nearest point in space, then again at its own height: the route may float.
				p.y = node.curve.get_closest_point(p).y
			var on: Vector3 = node.curve.get_closest_point(p)
			middle = 1.0 - Vector2(on.x - p.x, on.z - p.z).length() / (node.width * 0.5)
			across = node.width
		if middle > 0.0 and middle / across > best_score:
			best = node
			best_score = middle / across
	return best
