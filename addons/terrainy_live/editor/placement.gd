@tool
extends RefCounted

## Where new nodes go in the tree, and what they start with.

## The order inside a terrain goes from general to particular: what covers everything, then the
## landforms, then the paths that cut through them. [param node] may already be in the terrain.
static func index_for(node: Node, terrain: Terrain) -> int:
	var at := 0
	for child in terrain.get_children():
		if child == node:
			continue
		if node is TerrainArea or node is TerrainSmooth:
			if _has(child, func(n): return n is TerrainPath):
				return at
		elif node is TerrainEffect:
			if not child is TerrainEffect:
				return at
		at += 1
	return at

static func _has(node: Node, test: Callable) -> bool:
	if test.call(node):
		return true
	return node.get_children().any(func(child): return _has(child, test))

## The material of the last road, so that all roads look the same until told otherwise.
static func road_material(terrain: Terrain) -> TerrainMaterial:
	for path in terrain.find_children("*", "Path3D", true, false):
		if path is TerrainPath:
			for effect in path.get_children():
				if effect is TerrainSurface and effect.material != null:
					return effect.material
	var made := TerrainMaterial.new()
	made.resource_name = "Road"
	made.tint = Color(0.45, 0.36, 0.26)
	return made

## A new effect with values that suit the size of [param parent].
static func make_effect(type: GDScript, parent: Node) -> TerrainEffect:
	var across := 40.0
	if parent is TerrainArea:
		across = minf(parent.size.x, parent.size.y)
	elif parent is TerrainPath:
		across = parent.width
	elif parent is Terrain:
		across = parent.size
	var out: TerrainEffect = type.new()
	if out is TerrainRaise:
		out.height = 5.0 if parent is Terrain else snappedf(across * 0.2, 0.1)
		out.form = TerrainRaise.Form.FLAT if parent is Terrain else TerrainRaise.Form.DOME
	elif out is TerrainRoughen:
		out.feature_size = snappedf(clampf(across * 0.25, 2.0, 60.0), 0.5)
		out.amount = snappedf(out.feature_size * 0.12, 0.1)
		out.noise_seed = randi() % 10000
	elif out is TerrainSurface:
		out.material = TerrainMaterial.new()
		out.material.tint = Color.from_hsv(randf_range(0.05, 0.35), 0.45, 0.5)
	return out
