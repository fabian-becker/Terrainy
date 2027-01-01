@tool
extends EditorPlugin

## The editor side: the Terrain menu in the 3D toolbar, the draw tools, the gizmos, and clicking on
## the ground to select what made it.

const DrawTool = preload("res://addons/terrainy_live/editor/draw_tool.gd")
const Placement = preload("res://addons/terrainy_live/editor/placement.gd")
const Picking = preload("res://addons/terrainy_live/editor/picking.gd")
const Gizmos = preload("res://addons/terrainy_live/editor/gizmos.gd")
const StyleGrid = preload("res://addons/terrainy_live/editor/style_grid.gd")

## In menu order. Alt + 1 adds the first one, and so on.
static var _effects := {
	"Raise": TerrainRaise,
	"Level": TerrainLevel,
	"Roughen": TerrainRoughen,
	"Smooth": TerrainSmooth,
	"Surface": TerrainSurface,
}

## Menu ids. Draw tools and effects count on from theirs.
enum Item { CREATE, DRAW = 10, EFFECT = 100 }

var _menu: MenuButton
var _gizmos: Gizmos
var _style_grid: StyleGrid
var _tool: DrawTool
var _camera: Camera3D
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
	_style_grid = StyleGrid.new()
	add_inspector_plugin(_style_grid)
	set_input_event_forwarding_always_enabled()
	set_force_draw_over_forwarding_enabled()
	EditorInterface.get_selection().selection_changed.connect(_on_selection_changed)
	scene_changed.connect(_on_scene_changed)
	scene_saved.connect(_on_scene_saved)

func _exit_tree() -> void:
	stop_drawing()
	EditorInterface.get_selection().selection_changed.disconnect(_on_selection_changed)
	remove_node_3d_gizmo_plugin(_gizmos)
	remove_inspector_plugin(_style_grid)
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
	for kind: DrawTool.Kind in DrawTool.TOOLS:
		var row: Dictionary = DrawTool.TOOLS[kind]
		var route: bool = row["gesture"] == DrawTool.Gesture.ROUTE
		popup.add_icon_item(load("res://addons/terrainy_live/icons/%s.svg" % ("path" if route else "area")), row["name"], Item.DRAW + kind)
		popup.set_item_accelerator(-1, KEY_MASK_SHIFT | row["key"])
		popup.set_item_disabled(-1, missing)
	var parent := _effect_parent()
	popup.add_separator("Add to %s" % parent.name if parent != null else "Add to an area, a path or the terrain")
	for i in _effects.size():
		popup.add_icon_item(load("res://addons/terrainy_live/icons/%s.svg" % _effects.keys()[i].to_lower()), _effects.keys()[i], Item.EFFECT + i)
		popup.set_item_accelerator(-1, KEY_MASK_ALT | (KEY_1 + i))
		popup.set_item_disabled(-1, parent == null)

func _on_menu(id: int) -> void:
	if id >= Item.EFFECT:
		add_effect(_effects.keys()[id - Item.EFFECT])
	elif id >= Item.DRAW:
		start_drawing((id - Item.DRAW) as DrawTool.Kind)
	else:
		create_terrain()

## Every key comes through here, so that it works wherever in the 3D editor the focus is: an area is as
## often selected in the scene tree as in the viewport. Shift + number draws, Alt + number adds an
## effect. Godot itself uses Alt with letters and the number pad only.
func _shortcut_input(event: InputEvent) -> void:
	if event is InputEventKey and _menu.is_visible_in_tree() and (_tool_key(event) or _draw_key(event) or _effect_key(event)):
		get_viewport().set_input_as_handled()
		update_overlays()

## Which number key goes down together with exactly [param modifier]; 0 for none. The physical key: on
## many layouts Shift + 1 is not a digit.
static func _number(event: InputEventKey, modifier: int) -> Key:
	if not event.pressed or event.echo or event.get_modifiers_mask() != modifier:
		return KEY_NONE
	var key: Key = event.physical_keycode if event.physical_keycode != KEY_NONE else event.keycode
	return key if key >= KEY_0 and key <= KEY_9 else KEY_NONE

func _tool_key(event: InputEventKey) -> bool:
	if _tool == null or not is_instance_valid(_tool.terrain) or not event.pressed or event.echo:
		return false
	match event.keycode:
		KEY_ESCAPE:
			if _tool.points.is_empty():
				stop_drawing()
			else:
				_tool.cancel()
		KEY_ENTER, KEY_KP_ENTER:
			if _tool.is_route() and _tool.can_finish():
				_finish()
		KEY_BACKSPACE:
			if _tool.is_route():
				_tool.drop_point()
				_tool.refresh()
		_:
			return false
	return true

func _draw_key(event: InputEventKey) -> bool:
	var key := _number(event, KEY_MASK_SHIFT)
	for kind: DrawTool.Kind in DrawTool.TOOLS:
		if DrawTool.TOOLS[kind]["key"] == key and current_terrain() != null:
			if _tool != null and _tool.kind == kind:
				stop_drawing()
			else:
				start_drawing(kind)
			return true
	return false

func _effect_key(event: InputEventKey) -> bool:
	var i := _number(event, KEY_MASK_ALT) - KEY_1
	if i < 0 or i >= _effects.size() or current_terrain() == null:
		return false
	# In the middle of a shape, or while flying, where Alt slows the camera down.
	if _tool != null and not _tool.points.is_empty() or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
		return false
	if _effect_parent() == null:
		EditorInterface.get_editor_toaster().push_toast("Select one area, path or terrain to add a %s to." % _effects.keys()[i])
	else:
		add_effect(_effects.keys()[i])
	return true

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
	if _tool != null and not is_instance_valid(_tool.terrain):
		_tool = null
	if event is InputEventKey:
		# The viewport leaves the tool's keys alone; they arrive in _shortcut_input().
		return AFTER_GUI_INPUT_STOP if _tool != null and event.keycode in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_BACKSPACE] else AFTER_GUI_INPUT_PASS
	if _tool != null:
		_camera = camera
		var used := _draw_input(camera, event)
		update_overlays()
		return AFTER_GUI_INPUT_STOP if used else AFTER_GUI_INPUT_PASS
	_watch_click(camera, event)
	return AFTER_GUI_INPUT_PASS

## True when the event belongs to the tool. Navigation always goes through to the editor.
func _draw_input(camera: Camera3D, event: InputEvent) -> bool:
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
				_tool.adjust(1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1, event.ctrl_pressed)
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
	var lines := _tool.hint().split("\n")
	var width := 0.0
	for line in lines:
		width = maxf(width, font.get_string_size(line, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x)
	var step := size * 1.4
	var top := overlay.size.y - 20.0 - step * lines.size()
	overlay.draw_rect(Rect2((overlay.size.x - width) * 0.5 - 10.0, top - 4.0, width + 20.0, step * lines.size() + 10.0), Color(0, 0, 0, 0.6))
	for i in lines.size():
		overlay.draw_string(font, Vector2(0.0, top + step * i + size), lines[i], HORIZONTAL_ALIGNMENT_CENTER, overlay.size.x, size)
	var corners := _tool.outline()
	if is_instance_valid(_camera) and not Array(corners).any(_camera.is_position_behind):
		for i in corners.size() - 1:
			overlay.draw_line(_camera.unproject_position(corners[i]), _camera.unproject_position(corners[i + 1]), Color.WHITE, 2.0, true)

# --- Clicking on the ground -----------------------------------------------------------------

## The editor picks first, during the event. Afterwards the ground gets its say, see picking.gd.
func _watch_click(camera: Camera3D, event: InputEvent) -> void:
	if not (event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT):
		return
	if event.pressed:
		_press = Vector2.INF if event.alt_pressed or event.shift_pressed or event.ctrl_pressed else event.position
	elif _press.is_finite() and _press.distance_to(event.position) < 4.0:
		_click.call_deferred(camera.project_ray_origin(event.position), camera.project_ray_normal(event.position))

func _click(from: Vector3, direction: Vector3) -> void:
	var node := Picking.instead_of(EditorInterface.get_selection().get_selected_nodes(), _terrains(), from, direction)
	if node != null:
		select(node)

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
