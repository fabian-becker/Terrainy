extends RefCounted

## How the nodes below a [Terrain] find it and tell it about an edit. They have three different
## base classes (Node3D, Path3D, Node), so this is shared code instead of a shared parent.

static func terrain_of(node: Node) -> Terrain:
	var at := node.get_parent()
	while at != null and not at is Terrain:
		at = at.get_parent()
	return at

static func changed(node: Node) -> void:
	if node.is_inside_tree():
		var terrain := terrain_of(node)
		if terrain != null:
			terrain.request_update()

## Call from _enter_tree. The order inside a plain folder counts too, and a folder does not report
## a reordering by itself.
static func entered(node: Node) -> void:
	var folder := node.get_parent()
	if folder != null and folder.get_class() == "Node3D" and folder.get_script() == null \
			and not folder.child_order_changed.is_connected(_folder_changed):
		folder.child_order_changed.connect(_folder_changed.bind(folder))
	changed(node)

## Call from _exit_tree: the node is still below its terrain at that point.
static func left(node: Node) -> void:
	changed(node)

static func _folder_changed(folder: Node) -> void:
	changed(folder)
