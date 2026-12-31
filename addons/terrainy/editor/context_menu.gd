@tool
extends EditorContextMenuPlugin

## Scene tree context menu: "Save as Terrainy Preset…" (the node and its children become a project
## field preset, listed in the More… menu), "Isolate Terrain Preview" (while a node is isolated:
## "Show Whole Terrain") and, for a road or a river,
## "Drape Route on Terrain" and (while the terrain has moved under it) "Keep Route as Laid" (see
## [RouteTool]).

const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const RouteTool = preload("res://addons/terrainy/editor/route_tool.gd")

var undo_redo: EditorUndoRedoManager = null

func _popup_menu(paths: PackedStringArray) -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null or paths.size() != 1:
		return
	var node := root.get_node_or_null(paths[0])
	if node is TerrainComposableNode:
		add_context_menu_item("Save as Terrainy Preset…", _save)
		var gen := _generator_of(node)
		if gen != null and gen.preview_isolate_node != null:
			add_context_menu_item("Show Whole Terrain", _show_all)
		else:
			add_context_menu_item("Isolate Terrain Preview", _isolate)
		if RouteTool.can_drape(node):
			add_context_menu_item(RouteTool.DRAPE, _drape)
			if (node as TerrainFieldNode).route_stale:
				add_context_menu_item(RouteTool.KEEP, _keep)

func _drape(nodes: Array) -> void:
	if not nodes.is_empty():
		RouteTool.drape(undo_redo, nodes[0] as TerrainFieldNode)

func _keep(nodes: Array) -> void:
	if not nodes.is_empty():
		RouteTool.keep(undo_redo, nodes[0] as TerrainFieldNode)

func _save(nodes: Array) -> void:
	if not nodes.is_empty():
		NodeFactory.prompt_save(nodes[0])

func _isolate(nodes: Array) -> void:
	_set_isolated(nodes, true)

func _show_all(nodes: Array) -> void:
	_set_isolated(nodes, false)

func _set_isolated(nodes: Array, on: bool) -> void:
	var gen := _generator_of(nodes[0]) if not nodes.is_empty() else null
	if gen != null:
		gen.preview_isolate_node = nodes[0] if on else null

static func _generator_of(node: Node) -> TerrainGenerator:
	while node != null and not (node is TerrainGenerator):
		node = node.get_parent()
	return node as TerrainGenerator
