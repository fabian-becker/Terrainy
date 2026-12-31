@tool
extends RefCounted

## What "Create Terrain" starts a terrain on: its base.
##
## Flat is the generator alone. Every other base is one more node, named "Base", that covers the
## whole terrain: a whole-terrain field with a noise stack (Gentle, Rolling, Rocky) or a
## whole-terrain heightmap. Both sit in the BASE slot of [StackSlots], the bottom of the stack, so
## whatever is drawn later goes above it.
##
## A base is a plain node and nothing more: its Noise stack in the Inspector is how it is tuned,
## and deleting it leaves a flat terrain. Nothing here is read again once the terrain exists.

const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const StackSlots = preload("res://addons/terrainy/editor/stack_slots.gd")
const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")

const FLAT := "Flat"
const HEIGHTMAP := "Heightmap"
## What a plain "Create Terrain" makes, without a trip to the list of bases.
const DEFAULT := FLAT
## The name of the node a base adds under the generator.
const NODE_NAME := "Base"

## The bases, in menu order. [code]layers[/code] is the noise stack of the Base field, top to
## bottom: each layer is a copy of the relief preset [code]preset[/code], with its amplitude
## ([code]amount[/code], m) and the distance between its features ([code]size[/code], m) changed
## where they are given. The recipes are kept here and not as relief presets of their own: a preset
## file named "rolling" would be listed in every "Add noise" menu next to the Rolling style, and
## would take that name from the presets of a project.
const BASES: Array[Dictionary] = [
	{"name": FLAT,
		"tooltip": "Level ground: the terrain alone, with nothing under it."},
	{"name": "Gentle", "layers": [{"preset": "gentle"}],
		"tooltip": "Soft, wide undulation: up to 3 m, features about 125 m across. Meadows and plains."},
	{"name": "Rolling", "layers": [{"preset": "gentle", "amount": 10.0, "size": 160.0}],
		"tooltip": "Rolling hills: up to 10 m, about 160 m from one to the next."},
	{"name": "Rocky", "layers": [{"preset": "gentle", "amount": 6.0, "size": 160.0}, {"preset": "rocky"}],
		"tooltip": "Uneven ground of up to 6 m, crossed by a network of sharp ridges about 40 m apart and up to 5 m high."},
	{"name": HEIGHTMAP,
		"tooltip": "Choose an image: it becomes the ground of the whole terrain, black at 0 m and white at 64 m."},
]

## The row of [param base] in [constant BASES], or an empty dictionary.
static func base_info(base: String) -> Dictionary:
	for row in BASES:
		if row["name"] == base:
			return row
	return {}

## The bases, in menu order.
static func names() -> Array[String]:
	var out: Array[String] = []
	for row in BASES:
		out.append(row["name"])
	return out

## True for a base that is made from a file, which has to be chosen first.
static func needs_source(base: String) -> bool:
	return base == HEIGHTMAP

## What a menu shows for [param base]: its name, with an ellipsis when a dialog follows.
static func menu_label(base: String) -> String:
	return base + "…" if needs_source(base) else base

## Fill [param popup] with the bases. An item's metadata is its base name: that, not its text,
## identifies it.
static func add_menu_items(popup: PopupMenu) -> void:
	popup.clear()
	for row in BASES:
		if needs_source(row["name"]):
			popup.add_separator()
		popup.add_item(menu_label(row["name"]))
		popup.set_item_metadata(popup.item_count - 1, row["name"])
		popup.set_item_tooltip(popup.item_count - 1, row["tooltip"])

## A noise seed for a new base, from the range the Draw tool gives its shapes: two terrains made
## on the same base are not copies of each other.
static func random_seed() -> int:
	return 1 + randi() % (DrawTool.SEED_RANGE - 1)

## The noise stack of [param base]: one independent layer per entry of its recipe, seeded from
## [param noise_seed] (one apart per layer, so the layers stay distinct). Empty for a base without
## noise.
static func make_layers(base: String, noise_seed: int = 0) -> Array[TerrainReliefSource]:
	var layers: Array[TerrainReliefSource] = []
	for recipe in base_info(base).get("layers", []):
		var layer := TerrainReliefSource.from_preset(recipe["preset"])
		if layer == null:
			layer = TerrainReliefSource.new()
		if recipe.has("amount"):
			layer.weight = recipe["amount"]
		if recipe.has("size") and layer.noise != null:
			layer.noise.frequency = 1.0 / float(recipe["size"])
		# A base has no profile to follow: it is the same everywhere on the terrain.
		layer.follow_profile = false
		layer.noise_seed = noise_seed + layers.size()
		layers.append(layer)
	return layers

## The Base node of [param base], not yet in the tree: a whole-terrain field with the noise stack
## of the base, or a whole-terrain heightmap of the image at [param source]. Null for a base that
## adds no node (Flat, an unknown name, a heightmap without a file).
static func make_base(base: String, noise_seed: int = 0, source: String = "") -> TerrainFieldNode:
	var node: TerrainFieldNode = null
	if needs_source(base):
		if source.is_empty():
			return null
		var heightmap := NodeFactory.create_node("heightmap") as TerrainHeightmapNode
		heightmap.source_path = source
		node = heightmap
	else:
		var layers := make_layers(base, noise_seed)
		if layers.is_empty():
			return null
		node = NodeFactory.create_node("field_global") as TerrainFieldNode
		node.relief_layers = layers
	node.name = NODE_NAME
	return node

## A new generator on [param base], not yet in the tree, with its Base node (if the base has one)
## as its only child. Null for an unknown base and for a heightmap without a file: nothing is made
## by halves.
static func make_terrain(base: String = DEFAULT, noise_seed: int = 0, source: String = "") -> TerrainGenerator:
	if base_info(base).is_empty() or (needs_source(base) and source.is_empty()):
		return null
	var generator := NodeFactory.create_node("generator") as TerrainGenerator
	var ground := make_base(base, noise_seed, source)
	if ground != null:
		generator.add_child(ground)
	return generator

## The base of [param generator]: its first direct child in the BASE slot, or null on flat ground.
static func base_of(generator: Node) -> TerrainFieldNode:
	if generator != null:
		for child in generator.get_children():
			if StackSlots.slot_of(child) == StackSlots.Slot.BASE:
				return child as TerrainFieldNode
	return null

## The name of the undo step that creates a terrain on [param base].
static func action_name(base: String) -> String:
	return "Terrainy: create terrain" if base == FLAT else "Terrainy: create terrain (%s base)" % base.to_lower()

## Add [param generator], which comes from [method make_terrain], as the last child of
## [param parent]: one undo step for the generator and its Base, both owned by [param root]. Undo
## removes the two together.
## [param history] is the editor's undo manager, untyped for the reason given at
## [method StackSlots.place].
static func place(history, parent: Node, generator: TerrainGenerator, root: Node, base: String) -> void:
	StackSlots.place(history, parent, generator, parent.get_child_count(), root, action_name(base))
