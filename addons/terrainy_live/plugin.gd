@tool
extends EditorPlugin

## The editor side: the Terrain menu in the 3D toolbar, the draw tools, the gizmos, and clicking on
## the ground to select what made it.

const DrawTool = preload("res://addons/terrainy_live/editor/draw_tool.gd")
const Placement = preload("res://addons/terrainy_live/editor/placement.gd")
const Gizmos = preload("res://addons/terrainy_live/editor/gizmos.gd")

static var _effects := {
	"Raise": TerrainRaise,
	"Level": TerrainLevel,
	"Roughen": TerrainRoughen,
	"Smooth": TerrainSmooth,
	"Surface": TerrainSurface,
}

enum Item { CREATE, HILL, ROAD, EFFECT }

var _menu: MenuButton
var _gizmos: Gizmos
var _tool: DrawTool
var _outlined := []
var _watched: Terrain
var _press := Vector2.INF
var _right_press := Vector2.INF
var _saving_again := false

func _enter_tree() -> void:
	_menu = MenuButton.new()
	_menu.text = "Terrain"
	_menu.icon = preload("res://addons/terrainy_live/icons/terrain.svg")
	_menu.tooltip_text = "Create a terrain, draw on it, or add an effect to the selected area or path"
	# The menu shows the keys, the viewport handles them. Otherwise one press would count twice.
	_menu.set_disable_shortcuts(true)
	_menu.about_to_popup.connect(_fill_menu)
	_menu.get_popup().id_pressed.connect(_on_menu)
	add_control_to_container(CONTAINER_SPATIAL_EDITOR_MENU, _menu)
	_gizmos = Gizmos.new()
	_gizmos.undo = get_undo_redo()
	add_node_3d_gizmo_plugin(_gizmos)
	set_input_event_forwarding_always_enabled()
	set_force_draw_over_forwarding_enabled()
	EditorInterface.get_selection().selection_changed.connect(_on_selection_changed)
	scene_changed.connect(_on_scene_changed)
	scene_saved.connect(_on_scene_saved)

func _exit_tree() -> void:
	stop_drawing()
	EditorInterface.get_selection().selection_changed.disconnect(_on_selection_changed)
	remove_node_3d_gizmo_plugin(_gizmos)
	remove_control_from_container(CONTAINER_SPATIAL_EDITOR_MENU, _menu)
	_menu.queue_free()

# --- Which terrain --------------------------------------------------------------------------

## The terrain of the selection, or else the first one in the scene.
func current_terrain() -> Terrain:
	for node in EditorInterface.get_selection().get_selected_nodes():
		var terrain: Terrain = node if node is Terrain else TerrainEffect.Link.terrain_of(node)
		if terrain != null:
			return terrain
	var all := _terrains()
	return all[0] if not all.is_empty() else null

func _terrains() -> Array[Terrain]:
	var out: Array[Terrain] = []
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return out
	if root is Terrain:
		out.append(root)
	for node in root.find_children("*", "Node3D", true, false):
		if node is Terrain:
			out.append(node)
	return out

## Where a new effect goes: the selected area, path or terrain, or the place of the selected effect.
func _effect_parent() -> Node:
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	if nodes.size() != 1:
		return null
	var node: Node = nodes[0].get_parent() if nodes[0] is TerrainEffect else nodes[0]
	return node if node is Terrain or node is TerrainArea or node is TerrainPath else null

func _on_selection_changed() -> void:
	var now := Gizmos.places_of(EditorInterface.get_selection().get_selected_nodes())
	for place in _outlined + now:
		if is_instance_valid(place):
			place.update_gizmos()
	_outlined = now
	var terrain := current_terrain()
	if terrain == _watched:
		return
	if is_instance_valid(_watched) and _watched.settled.is_connected(_on_settled):
		_watched.settled.disconnect(_on_settled)
	_watched = terrain
	if terrain != null:
		terrain.settled.connect(_on_settled)

## The ground moved: outlines lie on it.
func _on_settled() -> void:
	for place in _outlined:
		if is_instance_valid(place):
			place.update_gizmos()

func _on_scene_changed(_root: Node) -> void:
	stop_drawing()
	_on_selection_changed()

# --- Menu -----------------------------------------------------------------------------------

func _fill_menu() -> void:
	var popup := _menu.get_popup()
	popup.clear()
	popup.add_icon_item(preload("res://addons/terrainy_live/icons/terrain.svg"), "Create Terrain", Item.CREATE)
	var missing := current_terrain() == null
	popup.add_separator("Draw")
	popup.add_icon_item(preload("res://addons/terrainy_live/icons/area.svg"), "Hill", Item.HILL)
	popup.set_item_accelerator(-1, KEY_MASK_SHIFT | KEY_1)
	popup.set_item_disabled(-1, missing)
	popup.add_icon_item(preload("res://addons/terrainy_live/icons/path.svg"), "Road", Item.ROAD)
	popup.set_item_accelerator(-1, KEY_MASK_SHIFT | KEY_4)
	popup.set_item_disabled(-1, missing)
	var parent := _effect_parent()
	popup.add_separator("Add to %s" % parent.name if parent != null else "Add to an area, a path or the terrain")
	for i in _effects.size():
		popup.add_icon_item(load("res://addons/terrainy_live/icons/%s.svg" % _effects.keys()[i].to_lower()), _effects.keys()[i], Item.EFFECT + i)
		popup.set_item_disabled(-1, parent == null)

func _on_menu(id: int) -> void:
	match id:
		Item.CREATE:
			create_terrain()
		Item.HILL:
			start_drawing(DrawTool.Kind.HILL)
		Item.ROAD:
			start_drawing(DrawTool.Kind.ROAD)
		_:
			add_effect(_effects.keys()[id - Item.EFFECT])

func create_terrain() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		EditorInterface.get_editor_toaster().push_toast("Create or open a 3D scene first.", EditorToaster.SEVERITY_WARNING)
		return
	var terrain := Terrain.new()
	terrain.name = "Terrain"
	terrain.noise_seed = randi() % 10000
	place(terrain, root, root.get_child_count())

func add_effect(kind: String) -> void:
	var parent := _effect_parent()
	if parent == null:
		return
	var effect := Placement.make_effect(_effects[kind], parent)
	effect.name = kind
	place(effect, parent, Placement.index_for(effect, parent) if parent is Terrain else parent.get_child_count())

## Put [param node] in the tree as one undo step and select it.
func place(node: Node, parent: Node, index: int) -> void:
	var root := EditorInterface.get_edited_scene_root()
	var undo := get_undo_redo()
	undo.create_action("Terrain: add %s" % node.name, UndoRedo.MERGE_DISABLE, root)
	undo.add_do_method(parent, &"add_child", node, true)
	undo.add_do_method(parent, &"move_child", node, index)
	undo.add_do_property(node, &"owner", root)
	for child in node.get_children():
		undo.add_do_property(child, &"owner", root)
	undo.add_do_reference(node)
	undo.add_undo_method(parent, &"remove_child", node)
	undo.commit_action()
	select(node)

func select(node: Node) -> void:
	var selection := EditorInterface.get_selection()
	selection.clear()
	selection.add_node(node)

# --- Drawing --------------------------------------------------------------------------------

func start_drawing(kind: DrawTool.Kind) -> void:
	stop_drawing()
	var terrain := current_terrain()
	if terrain == null:
		return
	_tool = DrawTool.new(kind, terrain)
	update_overlays()

func stop_drawing() -> void:
	if _tool != null and is_instance_valid(_tool.terrain):
		_tool.cancel()
	_tool = null
	_right_press = Vector2.INF
	update_overlays()

func _finish() -> void:
	var terrain := _tool.terrain
	var node := _tool.take()
	if node != null:
		place(node, terrain, Placement.index_for(node, terrain))

func _forward_3d_gui_input(camera: Camera3D, event: InputEvent) -> int:
	if event is InputEventKey and event.pressed and not event.echo and event.shift_pressed and not event.ctrl_pressed and not event.alt_pressed:
		# The physical key: on many layouts Shift + 1 is not a digit.
		var key: Key = event.physical_keycode if event.physical_keycode != KEY_NONE else event.keycode
		if DrawTool.HOTKEYS.has(key) and current_terrain() != null:
			var kind: DrawTool.Kind = DrawTool.HOTKEYS[key]
			if _tool != null and _tool.kind == kind:
				stop_drawing()
			else:
				start_drawing(kind)
			return AFTER_GUI_INPUT_STOP
	if _tool != null and not is_instance_valid(_tool.terrain):
		_tool = null
	if _tool != null:
		var used := _draw_input(camera, event)
		update_overlays()
		return AFTER_GUI_INPUT_STOP if used else AFTER_GUI_INPUT_PASS
	_watch_click(camera, event)
	return AFTER_GUI_INPUT_PASS

## True when the event belongs to the tool. Navigation always goes through to the editor.
func _draw_input(camera: Camera3D, event: InputEvent) -> bool:
	if event is InputEventKey:
		if not event.pressed or event.echo:
			return false
		match event.keycode:
			KEY_ESCAPE:
				if _tool.points.is_empty():
					stop_drawing()
				else:
					_tool.cancel()
				return true
			KEY_ENTER, KEY_KP_ENTER:
				if _tool.is_route() and _tool.can_finish():
					_finish()
				return true
			KEY_BACKSPACE:
				if _tool.is_route():
					_tool.drop_point()
					_tool.refresh()
				return true
		return false
	if event is InputEventMouseMotion:
		_tool.aim(camera, event.position)
		_tool.refresh()
		return not _tool.is_route() and not _tool.points.is_empty()
	if not event is InputEventMouseButton:
		return false
	match event.button_index:
		MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN:
			if not event.shift_pressed:
				return false
			if event.pressed:
				_tool.adjust(1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)
				_tool.refresh()
			return true
		MOUSE_BUTTON_RIGHT:
			# A right-click finishes or cancels. A right-drag is the editor's free look and passes.
			if event.pressed:
				_right_press = event.position
			elif _right_press.is_finite() and _right_press.distance_to(event.position) < 5.0:
				if _tool.is_route() and _tool.can_finish():
					_finish()
				elif not _tool.points.is_empty():
					_tool.cancel()
				else:
					stop_drawing()
			return false
		MOUSE_BUTTON_LEFT:
			if event.alt_pressed and _tool.points.is_empty():
				return false
			_tool.aim(camera, event.position)
			if event.pressed:
				if event.double_click and _tool.is_route():
					if _tool.can_finish():
						_finish()
				else:
					_tool.add_point()
					_tool.refresh()
			elif not _tool.is_route():
				if _tool.can_finish():
					_finish()
				else:
					_tool.cancel()
			return true
	return false

func _forward_3d_force_draw_over_viewport(overlay: Control) -> void:
	if _tool == null:
		return
	var font := overlay.get_theme_default_font()
	var size := overlay.get_theme_default_font_size()
	var text := _tool.hint()
	var width := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x
	var at := Vector2((overlay.size.x - width) * 0.5, overlay.size.y - 24.0)
	overlay.draw_rect(Rect2(at - Vector2(10, size + 4), Vector2(width + 20, size + 14)), Color(0, 0, 0, 0.6))
	overlay.draw_string(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, size)

# --- Clicking on the ground -----------------------------------------------------------------

## A click the editor finds nothing under may still be on the ground. Then the smallest area or path
## there gets selected.
func _watch_click(camera: Camera3D, event: InputEvent) -> void:
	if not (event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT):
		return
	if event.pressed:
		_press = Vector2.INF if event.alt_pressed or event.shift_pressed or event.ctrl_pressed else event.position
	elif _press.is_finite() and _press.distance_to(event.position) < 4.0:
		_click.call_deferred(camera.project_ray_origin(event.position), camera.project_ray_normal(event.position))

func _click(from: Vector3, direction: Vector3) -> void:
	if not EditorInterface.get_selection().get_selected_nodes().is_empty():
		return
	for terrain in _terrains():
		var hit := terrain.raycast(from, direction) if terrain.is_visible_in_tree() else Vector3.INF
		if hit.is_finite():
			select(what_made(terrain, hit))
			return

## The smallest area or path of [param terrain] at a global point, or the terrain itself.
static func what_made(terrain: Terrain, at: Vector3) -> Node:
	var best: Node = terrain
	var best_size := INF
	for node in terrain.find_children("*", "Node3D", true, false):
		if not node.is_visible_in_tree():
			continue
		var size := INF
		if node is TerrainArea:
			var p: Vector3 = node.to_local(at)
			var q: Vector2 = Vector2(p.x, p.z).abs() / (node.size * 0.5)
			if (maxf(q.x, q.y) if node.shape == TerrainArea.Shape.RECTANGLE else q.length()) < 1.0:
				size = node.size.x * node.size.y * absf(node.global_basis.determinant())
		elif node is TerrainPath and node.curve != null and node.curve.point_count > 1:
			var p: Vector3 = node.to_local(at)
			for i in 3:
				# The nearest point in space, then again at its own height: the route may float.
				p.y = node.curve.get_closest_point(p).y
			var on: Vector3 = node.curve.get_closest_point(p)
			if Vector2(on.x - p.x, on.z - p.z).length() < node.width * 0.5:
				size = node.width * node.width
		if size < best_size:
			best = node
			best_size = size
	return best

# --- Saving ---------------------------------------------------------------------------------

## A terrain writes its ground next to the scene just before the scene is saved. A scene saved for
## the first time, or under a new name, only now has the name for that file: write it, and save the
## scene once more so that it refers to it.
func _on_scene_saved(_path: String) -> void:
	_store_ground.call_deferred()

func _store_ground() -> void:
	var again := false
	for terrain in _terrains():
		if terrain.data_path().is_empty() or terrain.owner == null and terrain != EditorInterface.get_edited_scene_root():
			continue
		if terrain.data == null or terrain.data.resource_path != terrain.data_path():
			again = terrain.save_data() == OK or again
		if terrain.data != null:
			EditorInterface.get_resource_filesystem().update_file(terrain.data.resource_path)
	if again and not _saving_again:
		_saving_again = true
		EditorInterface.save_scene()
		_saving_again = false
