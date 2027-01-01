@tool
extends RefCounted

## Where new nodes go in the tree, and what they start with.

## What a node is to the ones around it, from general to particular.
enum Rank { EVERYWHERE, LANDFORM, PAD, ROUTE }

## The order inside a terrain goes from general to particular: what covers everything, then the
## landforms, then the pads on them, then the routes that cut through. [param node] may already be in
## the terrain.
static func index_for(node: Node, terrain: Terrain) -> int:
	var rank := rank_of(node)
	var at := 0
	for child in terrain.get_children():
		if child == node:
			continue
		if not child is TerrainEffect if rank == Rank.EVERYWHERE else rank_of(child) > rank:
			return at
		at += 1
	return at

## The first effect decides: an area that levels first is a pad, a path that raises is a landform.
## Anything else is as particular as the most particular thing in it.
static func rank_of(node: Node) -> Rank:
	var rank := Rank.EVERYWHERE
	var effects := node.get_children().filter(func(n): return n is TerrainEffect)
	var first: TerrainEffect = effects[0] if not effects.is_empty() else null
	if node is TerrainPath:
		rank = Rank.LANDFORM if first is TerrainRaise and first.height > 0.0 else Rank.ROUTE
	elif node is TerrainArea:
		rank = Rank.PAD if first is TerrainLevel else Rank.LANDFORM
	elif node is TerrainSmooth:
		rank = Rank.LANDFORM
	for child in node.get_children():
		if not child is TerrainEffect:
			rank = maxi(rank, rank_of(child)) as Rank
	return rank

## The material of the last road, or river bed, so that they all look the same until told otherwise.
static func path_material(terrain: Terrain, river: bool) -> TerrainMaterial:
	for path in terrain.find_children("*", "Path3D", true, false):
		if not path is TerrainPath:
			continue
		var effects: Array = path.get_children()
		if not effects.any(func(n): return n is TerrainLevel and n.downhill == river):
			continue
		for effect in effects:
			if effect is TerrainSurface and effect.material != null:
				return effect.material
	var made := TerrainMaterial.new()
	made.resource_name = "River bed" if river else "Road"
	made.tint = Color(0.3, 0.29, 0.25) if river else Color(0.45, 0.36, 0.26)
	made.roughness = 0.6 if river else 0.9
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
