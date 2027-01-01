@tool
extends EditorPlugin

## The editor side: the Terrain menu in the 3D toolbar, the draw tools, the gizmos, and pointing at the
## ground: a click selects what made it, a drag moves what is selected.

const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")
const Placement = preload("res://addons/terrainy/editor/placement.gd")
const Picking = preload("res://addons/terrainy/editor/picking.gd")
const Gizmos = preload("res://addons/terrainy/editor/gizmos.gd")
const Slide = preload("res://addons/terrainy/editor/slide.gd")
const StyleGrid = preload("res://addons/terrainy/editor/style_grid.gd")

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

## Buttons of Godot's toolbars that matter here. In the first three a drag over the ground is free for
## us, the next two change what its arrows take up, and the last ones belong to a selected path.
const DRAG_MODES: Array[StringName] = [&"tool_transform", &"tool_move", &"tool_select"]
const GIZMO_MODES: Array[StringName] = [&"local_coords", &"trackball"]
const PATH_MODES: Array[StringName] = [&"CurveCurve", &"CurveTilt", &"CurveCreate", &"CurveDelete"]

var _menu: MenuButton
var _gizmos: Gizmos
var _style_grid: StyleGrid
var _tool: DrawTool
var _camera: Camera3D
var _outlined := []
## What the labels on screen were drawn for.
var _labelled := []
var _watched: Terrain
var _slide: Slide
## Mode -> its buttons.
var _toolbar := {}
## The viewports' surfaces, for the mouse pointer.
var _surfaces: Array[Control] = []
## Camera and mouse position to look at in this frame.
var _pointed := []
var _press := Vector2.INF
var _right_press := Vector2.INF
var _saving_again := false

func _enter_tree() -> void:
	_menu = MenuButton.new()
	_menu.text = "Terrain"
	_menu.icon = preload("res://addons/terrainy/icons/terrain.svg")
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
	_end_slide(false)
	_unhover()
	for surface in _surfaces:
		if is_instance_valid(surface):
			surface.mouse_exited.disconnect(_unhover)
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
	if now.any(func(place: Node) -> bool: return place is Terrain):
		# The borders of the others show as well.
		for other in _terrains():
			if not now.has(other):
				now.append(other)
	for place in _outlined + now:
		if is_instance_valid(place):
			place.update_gizmos()
	_outlined = now
	var label := now.any(func(place: Node) -> bool: return place is Terrain)
	if label or is_processing():
		update_overlays()
	set_process(label)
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
	_end_slide(false)
	_unhover()
	_on_selection_changed()

# --- Menu -----------------------------------------------------------------------------------

func _fill_menu() -> void:
	var popup := _menu.get_popup()
	popup.clear()
	popup.add_icon_item(preload("res://addons/terrainy/icons/terrain.svg"), "Create Terrain", Item.CREATE)
	var missing := current_terrain() == null
	popup.add_separator("Draw")
	for kind: DrawTool.Kind in DrawTool.TOOLS:
		var row: Dictionary = DrawTool.TOOLS[kind]
		var route: bool = row["gesture"] == DrawTool.Gesture.ROUTE
		popup.add_icon_item(load("res://addons/terrainy/icons/%s.svg" % ("path" if route else "area")), row["name"], Item.DRAW + kind)
		popup.set_item_accelerator(-1, KEY_MASK_SHIFT | row["key"])
		popup.set_item_disabled(-1, missing)
	var parent := _effect_parent()
	popup.add_separator("Add to %s" % parent.name if parent != null else "Add to an area, a path or the terrain")
	for i in _effects.size():
		popup.add_icon_item(load("res://addons/terrainy/icons/%s.svg" % _effects.keys()[i].to_lower()), _effects.keys()[i], Item.EFFECT + i)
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
	if event is InputEventKey and _menu.is_visible_in_tree() and (_slide_key(event) or _tool_key(event) or _draw_key(event) or _effect_key(event)):
		get_viewport().set_input_as_handled()
		update_overlays()

## Which number key goes down together with exactly [param modifier]; 0 for none. The physical key: on
## many layouts Shift + 1 is not a digit.
static func _number(event: InputEventKey, modifier: int) -> Key:
	if not event.pressed or event.get_modifiers_mask() != modifier:
		return KEY_NONE
	var key: Key = event.physical_keycode if event.physical_keycode != KEY_NONE else event.keycode
	return key if key >= KEY_0 and key <= KEY_9 else KEY_NONE

func _slide_key(event: InputEventKey) -> bool:
	if _slide == null or not event.pressed or event.keycode != KEY_ESCAPE:
		return false
	_end_slide(false)
	return true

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
	if event.echo:
		return false
	var key := _number(event, KEY_MASK_SHIFT)
	for kind: DrawTool.Kind in DrawTool.TOOLS:
		if DrawTool.TOOLS[kind]["key"] == key and current_terrain() != null:
			if _tool != null and _tool.kind == kind:
				stop_drawing()
			else:
				start_drawing(kind)
			return true
	return false

## Which effect the key adds; -1 when it is not ours. A key held down stays ours.
func _effect_of(event: InputEventKey) -> int:
	var i := _number(event, KEY_MASK_ALT) - KEY_1
	if i < 0 or i >= _effects.size() or current_terrain() == null:
		return -1
	# In the middle of a shape, or while flying, where Alt slows the camera down.
	if _tool != null and not _tool.points.is_empty() or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
		return -1
	return i

func _effect_key(event: InputEventKey) -> bool:
	var i := _effect_of(event)
	if i < 0:
		return false
	if event.echo:
		return true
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
	_unhover()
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
		# The viewport leaves our keys alone; they arrive in _shortcut_input(). With Emulate Numpad on it
		# would take Alt + 1 and Alt + 3 for the rear and the left view.
		var ours: bool = event.keycode in [KEY_ESCAPE, KEY_ENTER, KEY_KP_ENTER, KEY_BACKSPACE] if _tool != null else _slide != null and event.keycode == KEY_ESCAPE
		ours = ours or _effect_of(event) >= 0
		return AFTER_GUI_INPUT_STOP if ours else AFTER_GUI_INPUT_PASS
	if _tool != null:
		_camera = camera
		var used := _draw_input(camera, event)
		update_overlays()
		return AFTER_GUI_INPUT_STOP if used else AFTER_GUI_INPUT_PASS
	if event is InputEventMouse and _slide_input(camera, event):
		return AFTER_GUI_INPUT_STOP
	if event is InputEventMouseMotion:
		_point(camera, event)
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

## Text on a dark plate, line by line. [param bottom] is the middle of its lower edge.
func _write(overlay: Control, text: String, bottom: Vector2) -> void:
	var font := overlay.get_theme_default_font()
	var size := overlay.get_theme_default_font_size()
	var lines := text.split("\n")
	var width := 0.0
	for line in lines:
		width = maxf(width, font.get_string_size(line, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x)
	var step := size * 1.4
	var corner := bottom - Vector2(width * 0.5, step * lines.size())
	overlay.draw_rect(Rect2(corner - Vector2(10.0, 4.0), Vector2(width + 20.0, step * lines.size() + 10.0)), Color(0, 0, 0, 0.6))
	for i in lines.size():
		overlay.draw_string(font, corner + Vector2(0.0, step * i + size), lines[i], HORIZONTAL_ALIGNMENT_CENTER, width, size)

## The selected terrains, each with its size and that of its cells.
func _write_sizes(overlay: Control) -> void:
	for i in 4:
		var view := EditorInterface.get_editor_viewport_3d(i)
		if view.get_parent().get_parent() != overlay.get_parent():
			continue
		for terrain in _outlined:
			if is_instance_valid(terrain) and terrain is Terrain and terrain.is_visible_in_tree():
				var at := _gizmos.label_place(terrain, view.get_camera_3d())
				if at.is_finite():
					_write(overlay, "%s m, cells of %s m" % [Terrain.short(terrain.size), Terrain.short(terrain.size / terrain.cells())], at - Vector2(0, 24))

## Only while a terrain is selected: its label stays with it when the camera moves.
func _process(_delta: float) -> void:
	var now := []
	for i in 4:
		now.append(EditorInterface.get_editor_viewport_3d(i).get_camera_3d().global_transform)
	for terrain in _outlined:
		if is_instance_valid(terrain) and terrain is Terrain and terrain.is_inside_tree():
			now.append_array([terrain.global_transform, terrain.size, terrain.cells()])
	if now != _labelled:
		_labelled = now
		update_overlays()

func _forward_3d_force_draw_over_viewport(overlay: Control) -> void:
	if not _surfaces.has(overlay):
		_surfaces.append(overlay)
		overlay.mouse_exited.connect(_unhover)
	if _tool == null:
		_write_sizes(overlay)
		return
	_write(overlay, _tool.hint(), Vector2(overlay.size.x * 0.5, overlay.size.y - 20.0))
	var corners := _tool.outline()
	if is_instance_valid(_camera) and not Array(corners).any(_camera.is_position_behind):
		for i in corners.size() - 1:
			overlay.draw_line(_camera.unproject_position(corners[i]), _camera.unproject_position(corners[i + 1]), Color.WHITE, 2.0, true)

# --- Pointing at the ground -----------------------------------------------------------------

## Mice report far more often than there are frames, so look once per frame.
func _point(camera: Camera3D, event: InputEventMouseMotion) -> void:
	if event.button_mask != 0:
		_unhover()
		return
	if _pointed.is_empty():
		_look.call_deferred()
	_pointed = [camera, event.position]

func _look() -> void:
	if _pointed.is_empty() or not is_instance_valid(_pointed[0]):
		return
	var camera: Camera3D = _pointed[0]
	var at: Vector2 = _pointed[1]
	_pointed = []
	var icon := _icon_at(camera, at)
	var ground := _ground_at(camera, at) if icon == null else {}
	var found := icon if ground.is_empty() else Picking.what_made(ground["terrain"], ground["at"])
	_gizmos.hovered = found if found is TerrainArea or found is TerrainPath else null
	_show_pointer(Control.CURSOR_MOVE if not _places_at(camera, at, ground).is_empty() else Control.CURSOR_ARROW)

func _unhover() -> void:
	_pointed = []
	_gizmos.hovered = null
	_show_pointer(Control.CURSOR_ARROW)

func _show_pointer(shape: Control.CursorShape) -> void:
	for surface in _surfaces:
		if is_instance_valid(surface) and surface.mouse_default_cursor_shape != shape:
			surface.mouse_default_cursor_shape = shape

## The ground under the mouse, as in [method Picking.ground_under]. Empty when something else is in
## front of it.
func _ground_at(camera: Camera3D, at: Vector2) -> Dictionary:
	var from := camera.project_ray_origin(at)
	var ground := Picking.ground_under(_terrains(), from, camera.project_ray_normal(at))
	return {} if ground.is_empty() or Picking.is_covered(ground["terrain"].get_world_3d(), from, ground["at"]) else ground

## The node whose icon is under the mouse: an area that is not selected, a light, a sound...
func _icon_at(camera: Camera3D, at: Vector2) -> Node:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		return null
	var selected := Gizmos.places_of(EditorInterface.get_selection().get_selected_nodes())
	var reach := Gizmos.ICON * camera.get_viewport().get_visible_rect().size.y * 0.5 \
		/ (tan(deg_to_rad(camera.fov * 0.5)) if camera.projection == Camera3D.PROJECTION_PERSPECTIVE else 1.0)
	var best: Node
	var nearest := INF
	for node: Node3D in root.find_children("*", "Node3D", true, false):
		if not (node is TerrainArea and not selected.has(node) or node is Light3D or node is Camera3D or node is AudioStreamPlayer3D
				or node is GPUParticles3D or node is CPUParticles3D or node is Decal or node is ReflectionProbe or node is FogVolume):
			continue
		var p := node.global_position
		if not node.is_visible_in_tree() or camera.is_position_behind(p):
			continue
		var off := (camera.unproject_position(p) - at).abs()
		if maxf(off.x, off.y) <= reach and p.distance_to(camera.global_position) < nearest:
			nearest = p.distance_to(camera.global_position)
			best = node
	return best

# --- Dragging what is selected --------------------------------------------------------------

## What a drag from here would move: the selection, when it is about places only and one of them is
## under the mouse. Everywhere else a drag stays Godot's, which selects with a box.
func _places_at(camera: Camera3D, at: Vector2, ground: Dictionary) -> Array:
	if ground.is_empty() or _is_godots() or _handle_at(camera, at):
		return []
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	var places := Gizmos.places_of(nodes)
	for node in nodes:
		if not (node is TerrainEffect or places.has(node)):
			return []
	var out := Slide.movable(places)
	return out if out.size() == places.size() and Slide.on_one_of(out, ground["at"]) else []

## True when a press here is for a handle: one of ours, Godot's arrows, or a point of a route.
func _handle_at(camera: Camera3D, at: Vector2) -> bool:
	if _gizmos.handle_near(camera, at):
		return true
	var near := func(p: Vector3, reach: float) -> bool:
		return not camera.is_position_behind(p) and camera.unproject_position(p).distance_to(at) < reach
	var middle := Vector3.ZERO
	var nodes := EditorInterface.get_selection().get_selected_nodes().filter(func(node: Node) -> bool: return node is Node3D)
	for node: Node3D in nodes:
		middle += node.global_position / nodes.size()
		if node is TerrainPath and node.curve != null:
			for i in node.curve.point_count:
				var p: Vector3 = node.curve.get_point_position(i)
				for offset: Vector3 in [Vector3.ZERO, node.curve.get_point_in(i), node.curve.get_point_out(i)]:
					if near.call(node.to_global(p + offset), Gizmos.REACH):
						return true
	if nodes.is_empty() or _is_on(&"tool_select"):
		return false
	var unit: float = EditorInterface.get_editor_settings().get_setting("editors/3d/manipulator_gizmo_size") * EditorInterface.get_editor_scale() \
		* minf(camera.get_viewport().get_visible_rect().size.y / 400.0, 1.0)
	return Picking.on_arrows(camera, at, middle, nodes[0].global_basis if _is_on(&"local_coords") else Basis(), unit, _is_on(&"trackball"))

## True while a drag in the viewport is for one of Godot's tools: Rotate, Scale, the ruler, or adding
## a point to a route.
func _is_godots() -> bool:
	return PATH_MODES.any(_is_on) or not DRAG_MODES.any(_is_on)

## Whether a button of Godot's 3D toolbars is pressed, see [constant DRAG_MODES] and the others.
func _is_on(mode: StringName) -> bool:
	if _toolbar.is_empty():
		_find_toolbar()
	return _toolbar.get(mode, []).any(func(button: Button) -> bool: return button.button_pressed and button.is_visible_in_tree())

## The buttons have no names. Most have a shortcut that does, those for a path an icon.
func _find_toolbar() -> void:
	var settings := EditorInterface.get_editor_settings()
	var theme := EditorInterface.get_editor_theme()
	for button: Button in _menu.get_parent().get_parent().get_parent().find_children("*", "Button", true, false):
		for mode in DRAG_MODES + GIZMO_MODES:
			if button.shortcut != null and button.shortcut == settings.get_shortcut("spatial_editor/" + mode):
				_toolbar.get_or_add(mode, []).append(button)
		for mode in PATH_MODES:
			if button.icon != null and button.icon == theme.get_icon(mode, &"EditorIcons"):
				_toolbar.get_or_add(mode, []).append(button)

## True when the event is part of a drag.
func _slide_input(camera: Camera3D, event: InputEventMouse) -> bool:
	var left: bool = event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT
	if _slide == null:
		if not left or not event.pressed or event.get_modifiers_mask() != 0 or event.button_mask & ~MOUSE_BUTTON_MASK_LEFT != 0 \
				or _icon_at(camera, event.position) != null:
			return false
		var ground := _ground_at(camera, event.position)
		var places := _places_at(camera, event.position, ground)
		if places.is_empty():
			return false
		_slide = Slide.new(places, ground["terrain"], ground["at"], event.position)
		return true
	if left or event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT == 0:
		_end_slide(true)
	elif event is InputEventMouseMotion:
		_slide.to(event.position, camera.project_ray_origin(event.position), camera.project_ray_normal(event.position))
		_gizmos.hovered = null
	return left or event is InputEventMouseMotion

## Keep what was moved, as one undo step, or put it back. A press that never became a drag was a click.
func _end_slide(keep: bool) -> void:
	if _slide == null:
		return
	var slide := _slide
	_slide = null
	if not keep:
		slide.cancel()
		return
	if not slide.moving:
		if is_instance_valid(slide.terrain):
			select(Picking.what_made(slide.terrain, slide.grab))
		return
	var moves := slide.moves()
	if moves.is_empty():
		return
	var undo := get_undo_redo()
	undo.create_action("Terrain: move %s" % (moves[0][0].name if moves.size() == 1 else "%d places" % moves.size()), UndoRedo.MERGE_DISABLE, moves[0][0])
	for move: Array in moves:
		undo.add_do_property(move[0], &"position", move[2])
		undo.add_undo_property(move[0], &"position", move[1])
	undo.commit_action()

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
