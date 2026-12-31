@tool
extends RefCounted

## Where a NEW node goes among a generator's children.
##
## The scene tree is the composition: siblings blend in tree order (see plan_builder.gd), so a
## node's place among the generator's children decides what it changes. Appending every new node
## made the terrain depend on the order of drawing: a hill drawn after a road raised the road, a
## Smooth drawn after it blurred it.
##
## A slot is an insert-time default and nothing more. Nothing here sorts, and nothing here moves a
## node that is already placed: once in the tree a node composes where the tree has it, and
## dragging it in the scene dock is how that is changed.

## The stack slots, from the bottom of the stack to its top. A new node goes in front of the first
## sibling of a higher slot, so everything in a higher slot keeps the last word:
## [br]- [constant BASE]: whole-terrain fields, the ground everything else stands on.
## [br]- [constant LANDFORM]: region fields (hills, mountains, a placed heightmap), whatever they
## blend with.
## [br]- [constant SCULPT]: modifiers. They reshape the landforms below them and stay below the
## paths: a road is never blurred, terraced or clamped by a modifier drawn after it.
## [br]- [constant PATH]: corridor fields. Roads, rivers and canyons cut through all of the above.
## [br]- [constant PAD]: Flatten modifiers. They are the one modifier above the paths: a pad
## levels whatever is under it, so it stays flat when a road or a river is drawn across it later,
## and a Smooth drawn later does not round its edges. The price is that a Flatten meant to level
## raw land also levels a road inside its footprint; move it up in the scene dock for that.
## [br]- [constant CUT_PLACE]: holes and scatter. They read the finished terrain and change no
## height, so they are simply kept together at the end.
## [br][constant NONE] is everything else: groups, plain folders, paint layers, cameras. Such a
## sibling is never looked into and never counts as higher; a new node of no slot is appended.
enum Slot { NONE = -1, BASE, LANDFORM, SCULPT, PATH, PAD, CUT_PLACE }

## The slot of [param node], read from its type and, for a field, its domain. A disabled or hidden
## node keeps its slot: it is still where it will compose once it is switched on again.
static func slot_of(node: Node) -> Slot:
	if node is TerrainFieldNode:
		match node.domain_kind:
			TerrainTypes.DomainKind.WHOLE_TERRAIN:
				return Slot.BASE
			TerrainTypes.DomainKind.CORRIDOR:
				return Slot.PATH
		return Slot.LANDFORM
	if node is TerrainFlattenModifier:
		return Slot.PAD
	if node is TerrainModifier:
		return Slot.SCULPT
	if node is TerrainHoleNode or node is TerrainScatterNode:
		return Slot.CUT_PLACE
	return Slot.NONE

## The children of [param parent] a new node is placed among. [param skip] is a child that is
## about to be replaced by that node (the Draw tool's live preview) and is left out.
static func _siblings(parent: Node, skip: Node) -> Array[Node]:
	var siblings := parent.get_children()
	siblings.erase(skip)
	return siblings

## The index a new node of [param slot] gets under [param parent]: in front of the first direct
## child of a higher slot, or at the end. It counts the children without [param skip], so it is
## the same number while a preview sits in the tree and after it is gone.
static func insert_index(parent: Node, slot: Slot, skip: Node = null) -> int:
	var siblings := _siblings(parent, skip)
	if slot != Slot.NONE:
		for i in siblings.size():
			if slot_of(siblings[i]) > slot:
				return i
	return siblings.size()

## The sibling a new node of [param slot] is placed in front of, or null when it goes last.
static func sibling_above(parent: Node, slot: Slot, skip: Node = null) -> Node:
	var siblings := _siblings(parent, skip)
	var index := insert_index(parent, slot, skip)
	return siblings[index] if index < siblings.size() else null

## Move [param node], already a child of [param parent], to the place a new node of [param slot]
## gets. For a node that is not placed yet (a preview); returns true when it moved.
static func seat(parent: Node, node: Node, slot: Slot) -> bool:
	var index := insert_index(parent, slot, node)
	if node.get_index() == index:
		return false
	parent.move_child(node, index)
	return true

## Add [param node] under [param parent] at [param index] as one undo step named [param action],
## owned by [param root] together with its children. Undo removes it again, which leaves every
## other child exactly where it was.
## [param history] is the editor's undo manager. It is not typed: the class cannot be instantiated
## outside the editor, and a test records the same calls into a plain UndoRedo.
static func place(history, parent: Node, node: Node, index: int, root: Node, action: String) -> void:
	history.create_action(action, UndoRedo.MERGE_DISABLE, parent)
	history.add_do_method(parent, "add_child", node, true)
	history.add_do_method(parent, "move_child", node, index)
	history.add_do_property(node, "owner", root)
	for child in node.find_children("*", "", true, false):
		history.add_do_property(child, "owner", root)
	history.add_do_reference(node)
	history.add_undo_method(parent, "remove_child", node)
	history.commit_action()
