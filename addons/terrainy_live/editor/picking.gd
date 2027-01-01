@tool
extends RefCounted

## What a click in the viewport selects when there is ground under the mouse. The editor cannot see
## the ground: it finds the lake behind the hill, or nothing.

## The node to select instead of [param picked], the editor's own choice. Null when that is right:
## it is in front of the ground, or it was picked by an icon or a handle.
static func instead_of(picked: Array, terrains: Array, from: Vector3, direction: Vector3) -> Node:
	var ground := ground_under(terrains, from, direction)
	if ground.is_empty() or picked.size() > 1:
		return null
	if picked.size() == 1:
		var shown := distance_to(picked[0], from, direction)
		if not is_finite(shown) or shown <= from.distance_to(ground["at"]):
			return null
	return what_made(ground["terrain"], ground["at"])

## The nearest ground a ray meets: the "terrain", and "at" which global point. Empty for none.
static func ground_under(terrains: Array, from: Vector3, direction: Vector3) -> Dictionary:
	var out := {}
	for terrain: Terrain in terrains:
		var hit := terrain.raycast(from, direction) if terrain.is_visible_in_tree() else Vector3.INF
		if hit.is_finite() and (out.is_empty() or from.distance_to(hit) < from.distance_to(out["at"])):
			out = {"terrain": terrain, "at": hit}
	return out

## True when something one can click on stands between [param from] and [param at]: a tree, or the
## water of a lake. A MultiMesh does not count, the editor does not pick those either.
static func is_covered(world: World3D, from: Vector3, at: Vector3) -> bool:
	for id in RenderingServer.instances_cull_ray(from, at, world.scenario):
		var shown := instance_from_id(id)
		if (shown is MeshInstance3D or shown is CSGShape3D or shown is SpriteBase3D or shown is Label3D) and shown.is_visible_in_tree() \
				and _distance(shown, from, from.direction_to(at)) < from.distance_to(at):
			return true
	return false

## How far away a ray meets what [param node] and its children show. INF when it does not.
static func distance_to(node: Node, from: Vector3, direction: Vector3) -> float:
	var best := INF
	for shown: Node in [node] + node.find_children("*", "GeometryInstance3D", true, false):
		if shown is GeometryInstance3D and shown.is_visible_in_tree():
			best = minf(best, _distance(shown, from, direction))
	return best

static func _distance(shown: GeometryInstance3D, from: Vector3, direction: Vector3) -> float:
	if is_zero_approx(shown.global_basis.determinant()):
		return INF
	var inv := shown.global_transform.affine_inverse()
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
		var box := shown.get_aabb()
		var entry = local_from if box.has_point(local_from) else box.intersects_ray(local_from, local_direction)
		if entry != null:
			hit = entry
	return from.distance_to(shown.global_transform * hit) if hit.is_finite() else INF

## The area or path that shapes [param terrain] most at a global point, or the terrain itself. Being
## near the middle counts, and so does being small: the edge of a big valley does not win over the hill
## in it, and the edge of a small knoll does not win over the hill next to it.
static func what_made(terrain: Terrain, at: Vector3) -> Node:
	var best: Node = terrain
	var best_score := 0.0
	for node in terrain.find_children("*", "Node3D", true, false):
		if not node.is_visible_in_tree():
			continue
		var middle := middle_of(node, at)
		if middle <= 0.0:
			continue
		var across: float = node.width if node is TerrainPath else 1.0
		if node is TerrainArea:
			var scale: Vector3 = node.global_basis.get_scale()
			across = minf(node.size.x * scale.x, node.size.y * scale.z)
		if middle / across > best_score:
			best = node
			best_score = middle / across
	return best

## How near a global point is to the middle of an area or a path: 1 there, 0 on the edge, and less
## than that beside it or for any other node. Seen from above; heights do not count.
static func middle_of(node: Node, at: Vector3) -> float:
	if node is TerrainArea:
		var p: Vector3 = node.to_local(at)
		var q: Vector2 = Vector2(p.x, p.z).abs() / (node.size * 0.5)
		return 1.0 - (maxf(q.x, q.y) if node.shape == TerrainArea.Shape.RECTANGLE else q.length())
	if node is TerrainPath and node.curve != null and node.curve.point_count > 1:
		var p: Vector3 = node.to_local(at)
		for i in 3:
			# The nearest point in space, then again at its own height: the route may float.
			p.y = node.curve.get_closest_point(p).y
		var on: Vector3 = node.curve.get_closest_point(p)
		return 1.0 - Vector2(on.x - p.x, on.z - p.z).length() / (node.width * 0.5)
	return -1.0

## True when a point on screen belongs to Godot's transform gizmo at [param centre]: the arrow heads,
## the rings, or the squares in the middle. The space between them is free. [param unit] is the
## gizmo's size in pixels, [param turned] which way its arrows point. As a [param trackball] it turns
## from anywhere inside.
static func on_arrows(camera: Camera3D, at: Vector2, centre: Vector3, turned: Basis, unit: float, trackball := false) -> bool:
	if camera.is_position_behind(centre):
		return false
	var middle := camera.unproject_position(centre)
	var away := middle.distance_to(at) / unit
	if away < (1.25 if trackball else 0.45) or absf(away - 1.25) < 0.17:
		return true
	if away > 1.9:
		return false
	# Metres per gizmo unit, so that it looks as large from everywhere.
	var metres := unit / maxf(camera.unproject_position(centre + camera.global_basis.x).distance_to(middle), 0.0001)
	var ring := Geometry3D.segment_intersects_sphere(camera.project_ray_origin(at), camera.project_position(at, camera.far), centre, metres * 1.1)
	for axis: Vector3 in [turned.x.normalized(), turned.y.normalized(), turned.z.normalized()]:
		if camera.unproject_position(centre + axis * metres * 1.5).distance_to(at) < unit * 0.35:
			return true
		if not ring.is_empty() and absf((ring[0] - centre).dot(axis)) < metres * 0.2:
			return true
	return false
