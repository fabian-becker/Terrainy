@tool
extends EditorPlugin

## Terrainy 2 editor host: toolbar, viewport drawing and brush input,
## paint layers dock, project field presets, field gizmos, relief preset menus in
## the inspector, paint persistence on scene save, the paint resample prompt and the `.tpaint`
## resource format.
##
## Node types are global classes (class_name), so no add_custom_type() list has to be kept in
## sync; the Create Node dialog sees every type.

const GizmoPlugin = preload("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")
const GrabTool = preload("res://addons/terrainy/editor/grab_tool.gd")
const RouteTool = preload("res://addons/terrainy/editor/route_tool.gd")
const StackSlots = preload("res://addons/terrainy/editor/stack_slots.gd")
const BaseTerrain = preload("res://addons/terrainy/editor/base_terrain.gd")
const BrushTool = preload("res://addons/terrainy/editor/brush/brush_tool.gd")
const PaintDock = preload("res://addons/terrainy/editor/panel/paint_dock.gd")
const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const ContextMenu = preload("res://addons/terrainy/editor/context_menu.gd")
const PresetInspector = preload("res://addons/terrainy/editor/preset_inspector_plugin.gd")
const PaintBundleFormat = preload("res://addons/terrainy/paint_bundle_format.gd")

## Autoload that registers the `.tpaint` format outside the editor too. A scene's bundle is a
## resource dependency, so an exported build has to be able to load it; the autoload runs before
## the main scene does.
const FORMAT_AUTOLOAD_NAME := "TerrainyPaintBundleFormat"
const FORMAT_AUTOLOAD_PATH := "res://addons/terrainy/paint_bundle_format.gd"

var _gizmos: EditorNode3DGizmoPlugin
var _brush = null
var _paint_dock: Control
var _context_menu: EditorContextMenuPlugin
var _preset_inspector: EditorInspectorPlugin
var _toolbar: HBoxContainer
var _launcher: MenuButton
## The bases a new terrain can start on: a submenu of the launcher (see [BaseTerrain]).
var _base_menu: PopupMenu
var _more: MenuButton
var _bake_button: Button
var _paint_open := false
var _draw_menu: MenuButton
var _cancel_draw: Button
var _finish_draw: Button
var _draft: DrawTool
var _draw_camera: Camera3D
## Live terrain for the draft: an unowned child of the generator, so it is composed like any field
## but is never saved, never listed in the scene dock and never enters the undo history. It sits in
## the stack slot the placed node will get (see [StackSlots]).
var _preview: TerrainComposableNode
var _preview_state: Array = []
var _right_press := Vector2.INF
var _grab: GrabTool
## Point editing on the selected corridor's route (see [RouteTool]).
var _route: RouteTool
var _heightmap_dialog: EditorFileDialog
var _bake_dialog: FileDialog
var _resample_dialog: ConfirmationDialog
var _resample_interp: OptionButton
var _resample_generator: TerrainGenerator = null
var _generator: TerrainGenerator = null

## The fixed entries of the More… menu, as item metadata. Any other metadata there is a Draw kind.
const MORE_PAINT := "dock:paint"
const MORE_REBUILD := "rebuild"
const MORE_GROUP := "group"
## Followed by the name of a project field preset.
const MORE_PRESET := "preset:"

## Install the format autoload when the plugin is switched on. `_enable_plugin` / `_disable_plugin`
## are only called on a project-settings toggle (not on editor start/stop), so this writes
## `project.godot` once instead of on every editor session.
func _enable_plugin() -> void:
	add_autoload_singleton(FORMAT_AUTOLOAD_NAME, FORMAT_AUTOLOAD_PATH)

func _disable_plugin() -> void:
	remove_autoload_singleton(FORMAT_AUTOLOAD_NAME)

func _enter_tree() -> void:
	# Register now so this editor session recognizes `.tpaint` without a restart; the autoload
	# (idempotent) covers exported builds and the next editor start.
	PaintBundleFormat.register()

	_gizmos = GizmoPlugin.new()
	_gizmos.undo_redo = get_undo_redo()
	add_node_3d_gizmo_plugin(_gizmos)

	_brush = BrushTool.new()
	_brush.undo_redo = get_undo_redo()
	_brush.changed.connect(_on_brush_changed)

	_grab = GrabTool.new()
	_grab.undo_redo = get_undo_redo()
	_grab.gizmos = _gizmos

	_route = RouteTool.new()
	_route.undo_redo = get_undo_redo()

	_context_menu = ContextMenu.new()
	_context_menu.undo_redo = get_undo_redo()
	add_context_menu_plugin(EditorContextMenuPlugin.CONTEXT_SLOT_SCENE_TREE, _context_menu)

	_preset_inspector = PresetInspector.new()
	_preset_inspector.undo_redo = get_undo_redo()
	add_inspector_plugin(_preset_inspector)

	_toolbar = HBoxContainer.new()
	_launcher = MenuButton.new()
	_launcher.text = "Terrainy"
	_launcher.about_to_popup.connect(_populate_launcher)
	_launcher.get_popup().index_pressed.connect(_launch)
	_base_menu = PopupMenu.new()
	_base_menu.name = "Bases"
	_base_menu.index_pressed.connect(func(index: int): _create_terrain(_base_menu.get_item_metadata(index)))
	_launcher.get_popup().add_child(_base_menu)
	_toolbar.add_child(_launcher)
	_draw_menu = MenuButton.new()
	_draw_menu.text = "Draw…"
	_draw_menu.tooltip_text = "Drag an area or click a route on the terrain. The tool stays active until Esc or right-click."
	var popup := _draw_menu.get_popup()
	_draw_menu.about_to_popup.connect(_populate_draw.bind(popup))
	popup.index_pressed.connect(func(index: int): _start_draw(popup.get_item_metadata(index)))
	_toolbar.add_child(_draw_menu)
	_finish_draw = Button.new()
	_finish_draw.text = "Finish"
	_finish_draw.tooltip_text = "Place at least two points, then finish (Enter)"
	_finish_draw.visible = false
	_finish_draw.pressed.connect(_commit_draw)
	_toolbar.add_child(_finish_draw)
	_cancel_draw = Button.new()
	_cancel_draw.text = "Done"
	_cancel_draw.visible = false
	_cancel_draw.pressed.connect(_stop_draw)
	_toolbar.add_child(_cancel_draw)
	_bake_button = Button.new()
	_bake_button.text = "Bake to Scene"
	_bake_button.pressed.connect(_on_bake_pressed)
	_toolbar.add_child(_bake_button)
	_more = MenuButton.new()
	_more.text = "More…"
	_more.about_to_popup.connect(_populate_more)
	_more.get_popup().index_pressed.connect(_more_action)
	_toolbar.add_child(_more)
	_heightmap_dialog = EditorFileDialog.new()
	_heightmap_dialog.title = "Choose the heightmap of the new terrain"
	_heightmap_dialog.file_mode = EditorFileDialog.FILE_MODE_OPEN_FILE
	_heightmap_dialog.access = EditorFileDialog.ACCESS_RESOURCES
	_heightmap_dialog.filters = PackedStringArray(["*.exr,*.png,*.hdr,*.webp,*.jpg ; Heightmap"])
	_heightmap_dialog.file_selected.connect(func(file: String): _create_terrain(BaseTerrain.HEIGHTMAP, file))
	EditorInterface.get_base_control().add_child(_heightmap_dialog)
	add_control_to_container(CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
	_sync_toolbar()

	_bake_dialog = FileDialog.new()
	_bake_dialog.file_mode = FileDialog.FILE_MODE_SAVE_FILE
	_bake_dialog.access = FileDialog.ACCESS_RESOURCES
	_bake_dialog.filters = PackedStringArray(["*.tscn ; Scene", "*.scn ; Binary scene"])
	_bake_dialog.file_selected.connect(_on_bake_path)
	EditorInterface.get_base_control().add_child(_bake_dialog)

	_resample_dialog = ConfirmationDialog.new()
	_resample_dialog.title = "Resample paint layers"
	var box := VBoxContainer.new()
	var info := Label.new()
	info.text = "The terrain size / paint grid changed while paint layers hold data.\nResample them so strokes keep their world position?"
	box.add_child(info)
	_resample_interp = OptionButton.new()
	_resample_interp.add_item("Bilinear (default)", 0)
	_resample_interp.add_item("Nearest", 1)
	box.add_child(_resample_interp)
	_resample_dialog.add_child(box)
	_resample_dialog.ok_button_text = "Resample"
	_resample_dialog.confirmed.connect(_on_resample_confirmed)
	_resample_dialog.canceled.connect(_on_resample_canceled)
	EditorInterface.get_base_control().add_child(_resample_dialog)

	EditorInterface.get_selection().selection_changed.connect(_on_selection_changed)
	get_tree().node_added.connect(_on_node_added)
	_hook_all_generators()
	_on_selection_changed()

func _exit_tree() -> void:
	if EditorInterface.get_selection().selection_changed.is_connected(_on_selection_changed):
		EditorInterface.get_selection().selection_changed.disconnect(_on_selection_changed)
	if get_tree().node_added.is_connected(_on_node_added):
		get_tree().node_added.disconnect(_on_node_added)
	remove_node_3d_gizmo_plugin(_gizmos)
	remove_context_menu_plugin(_context_menu)
	remove_inspector_plugin(_preset_inspector)
	if _paint_open:
		remove_control_from_docks(_paint_dock)
	if _paint_dock:
		_paint_dock.queue_free()
	remove_control_from_container(CONTAINER_SPATIAL_EDITOR_MENU, _toolbar)
	_toolbar.queue_free()
	_heightmap_dialog.queue_free()
	_bake_dialog.queue_free()
	_resample_dialog.queue_free()

func _get_plugin_name() -> String:
	return "Terrainy 2"

# --- Selection / editing --------------------------------------------------------------------

func _handles(object: Object) -> bool:
	return object is TerrainGenerator or (object is Node and _find_generator(object) != null)

func _edit(object: Object) -> void:
	_set_generator(_find_generator(object) if object is Node else null)

func _make_visible(visible: bool) -> void:
	if not visible and _brush:
		_stop_draw()
		_grab.clear()
		_brush.op = -1
		if _paint_dock:
			_paint_dock._sync_from_brush()

func _sync_toolbar() -> void:
	var active := is_instance_valid(_generator)
	_launcher.visible = not active
	# The Draw menu stays up while a tool is armed: it names the tool and switches to another.
	_draw_menu.visible = active
	_draw_menu.text = "Draw…" if _draft == null else "Draw: " + _draft.kind
	_bake_button.visible = active and _draft == null
	_more.visible = _bake_button.visible

## The top of the launcher: "Create Terrain", one click for the default base, and under it the
## submenu [param bases] with every base. An item that creates a terrain carries its base name as
## metadata. Both are greyed out unless [param can_create]: a terrain needs an open scene.
static func _populate_create_items(popup: PopupMenu, bases: PopupMenu, can_create: bool) -> void:
	popup.clear()
	popup.add_item("Create Terrain")
	popup.set_item_metadata(0, BaseTerrain.DEFAULT)
	popup.set_item_tooltip(0, "Add a terrain on %s ground under the selected node. The list below starts it on another base." % BaseTerrain.DEFAULT.to_lower())
	popup.set_item_disabled(0, not can_create)
	BaseTerrain.add_menu_items(bases)
	popup.add_submenu_node_item("Create Terrain with Base", bases)
	popup.set_item_tooltip(1, "Start the terrain on flat, gentle, rolling or rocky ground, or on a heightmap.")
	popup.set_item_disabled(1, not can_create)

func _populate_launcher() -> void:
	var popup := _launcher.get_popup()
	var root := EditorInterface.get_edited_scene_root()
	_populate_create_items(popup, _base_menu, root != null)
	if root == null:
		return
	for gen in _generators_in(root):
		if gen != root and gen.owner != root:
			continue
		popup.add_item("Select " + str(root.get_path_to(gen) if root != gen else gen.name))
		popup.set_item_metadata(popup.item_count - 1, gen)

func _launch(index: int) -> void:
	var what: Variant = _launcher.get_popup().get_item_metadata(index)
	if what is String:
		_create_terrain(what)
	elif typeof(what) == TYPE_OBJECT and is_instance_valid(what):
		var selection := EditorInterface.get_selection()
		selection.clear()
		selection.add_node(what)

## Add a terrain on [param base] under the selected node (or the scene root) as one undo step:
## the generator and, unless the base is flat, its Base node. A heightmap base asks for its image
## first and comes back here with [param source]; cancelling that dialog creates nothing.
## The Base is selected when there is one, so its Noise stack (or the heightmap's height range) is
## what the Inspector shows next; on flat ground the generator is.
func _create_terrain(base: String, source: String = "") -> void:
	var root := EditorInterface.get_edited_scene_root()
	if root == null:
		push_warning("[terrainy] Open or create a 3D scene first")
		return
	if BaseTerrain.needs_source(base) and source.is_empty():
		_heightmap_dialog.popup_centered_ratio(0.65)
		return
	var generator := BaseTerrain.make_terrain(base, BaseTerrain.random_seed(), source)
	if generator == null:
		return
	var selection := EditorInterface.get_selection()
	var selected := selection.get_selected_nodes()
	var parent: Node = selected[0] if not selected.is_empty() else root
	BaseTerrain.place(get_undo_redo(), parent, generator, root, base)
	var ground := BaseTerrain.base_of(generator)
	selection.clear()
	selection.add_node(ground if ground != null else generator)

## The Draw menu: every category of the kind table in one list.
static func _populate_draw(popup: PopupMenu) -> void:
	popup.clear()
	DrawTool.add_menu_items(popup, DrawTool.CATEGORIES)

## The More… menu: the paint dock, Rebuild, Group, the raw shapes the Draw menu leaves out and, once
## there are any, the project's own field presets.
static func _populate_more_items(popup: PopupMenu, paint_open: bool) -> void:
	popup.clear()
	popup.add_check_item("Paint and brush")
	popup.set_item_checked(0, paint_open)
	popup.set_item_metadata(0, MORE_PAINT)
	popup.add_item("Rebuild Terrain")
	popup.set_item_metadata(1, MORE_REBUILD)
	popup.add_item("Add Group")
	popup.set_item_metadata(2, MORE_GROUP)
	popup.set_item_tooltip(2, "Add an empty group. Fields dragged into it are composed together before they meet the terrain.")
	DrawTool.add_menu_items(popup, [DrawTool.ADVANCED])
	var presets := TerrainyPresets.list(TerrainyPresets.KIND_FIELDS).filter(func(entry): return not entry["builtin"])
	if not presets.is_empty():
		popup.add_separator("Project presets")
	for entry in presets:
		popup.add_item(String(entry["name"]).capitalize())
		popup.set_item_metadata(popup.item_count - 1, MORE_PRESET + entry["name"])
		popup.set_item_tooltip(popup.item_count - 1, "Add an editable copy of %s" % entry["path"])

func _populate_more() -> void:
	_populate_more_items(_more.get_popup(), _paint_open)

func _more_action(index: int) -> void:
	var action := str(_more.get_popup().get_item_metadata(index))
	match action:
		MORE_PAINT:
			_paint_open = not _paint_open
			if _paint_open:
				if not _paint_dock:
					_paint_dock = PaintDock.new()
					_paint_dock.setup(_brush, get_undo_redo())
				_paint_dock.set_generator(_generator)
				add_control_to_dock(DOCK_SLOT_RIGHT_UL, _paint_dock)
			else:
				_brush.op = -1
				_paint_dock._sync_from_brush()
				remove_control_from_docks(_paint_dock)
				update_overlays()
		MORE_REBUILD:
			if is_instance_valid(_generator):
				_generator.force_rebuild()
		MORE_GROUP:
			_add_node(NodeFactory.create_node("group"))
		_:
			if action.begins_with(MORE_PRESET):
				_add_node(TerrainyPresets.instantiate_node(action.trim_prefix(MORE_PRESET)))
			elif not DrawTool.kind_info(action).is_empty():
				_start_draw(action)

## Add [param node] to the edited terrain in its stack slot, as one undo step, and select it.
func _add_node(node: Node) -> void:
	var root := EditorInterface.get_edited_scene_root()
	if node == null:
		push_error("[terrainy] Could not load that preset")
		return
	if root == null or not is_instance_valid(_generator):
		node.free()
		return
	var index := StackSlots.insert_index(_generator, StackSlots.slot_of(node))
	StackSlots.place(get_undo_redo(), _generator, node, index, root, "Terrainy: add %s" % node.name)
	var selection := EditorInterface.get_selection()
	selection.clear()
	selection.add_node(node)

static func _find_generator(node: Node) -> TerrainGenerator:
	while node != null:
		if node is TerrainGenerator:
			return node
		node = node.get_parent()
	return null

func _on_selection_changed() -> void:
	var nodes := EditorInterface.get_selection().get_selected_nodes()
	_set_generator(_find_generator(nodes[0]) if not nodes.is_empty() else null)
	# The hint line of a selected route comes and goes with the selection.
	update_overlays()

func _set_generator(gen: TerrainGenerator) -> void:
	if gen == _generator:
		return
	_stop_draw()
	_generator = gen
	if _paint_dock:
		_paint_dock.set_generator(gen)
	else:
		_brush.generator = gen
	_grab.clear()
	_grab.generator = gen
	_sync_toolbar()

func _on_brush_changed() -> void:
	if _brush.op >= 0:
		_stop_draw()
	update_overlays()

func _start_draw(kind: String) -> void:
	_stop_draw()
	if not is_instance_valid(_generator):
		return
	_brush.op = -1
	if _paint_dock:
		_paint_dock._sync_from_brush()
	_grab.clear()
	_draft = DrawTool.new(kind)
	_sync_toolbar()
	_cancel_draw.tooltip_text = "Stop drawing %s (Esc or right-click)" % kind
	_cancel_draw.visible = true
	_finish_draw.visible = _draft.is_route()
	_finish_draw.disabled = true
	update_overlays()

func _stop_draw() -> void:
	if _draft == null:
		return
	_drop_preview()
	_right_press = Vector2.INF
	_draft = null
	_sync_toolbar()
	_draw_camera = null
	_finish_draw.visible = false
	_cancel_draw.visible = false
	update_overlays()

func _drop_preview() -> void:
	if is_instance_valid(_preview):
		if _preview.get_parent():
			_preview.get_parent().remove_child(_preview)
		_preview.free()
	_preview = null
	_preview_state = []

## Keep the live terrain in step with the draft. Only the kinds the table marks live preview; a
## landform shows while it is dragged, a route once it has two points.
func _sync_preview() -> void:
	if _draft == null or not _draft.is_live() or not _draft.can_finish() or not is_instance_valid(_generator):
		_drop_preview()
		return
	var state := _draft.state()
	if is_instance_valid(_preview) and state == _preview_state:
		return
	_preview_state = state
	if not is_instance_valid(_preview):
		_preview = _draft.create()
		if _preview == null:
			return
		_generator.add_child(_preview)
	_draft.configure(_preview, _generator)
	# In the slot the placed node will get, or the terrain would change on release. Checked on
	# every refresh: an undo in mid-draw can change the siblings.
	if _draft.seat(_preview, _generator):
		_generator.notify_node_changed(_preview)

## Place the draft as one undo step, select it, and stay in the tool for the next one. The node
## goes into its stack slot, not to the end: a hill drawn after a road must not raise the road.
func _commit_draw() -> void:
	var root := EditorInterface.get_edited_scene_root()
	if _draft == null or not is_instance_valid(_generator) or root == null:
		return
	if root != _generator and not root.is_ancestor_of(_generator):
		return
	var node := _draft.make_node(_generator)
	if node == null:
		return
	_drop_preview()
	# Asked once the preview is gone: the same index the preview had, see _sync_preview().
	var index := _draft.insert_index(_generator)
	_draft.reset()
	_finish_draw.disabled = true
	StackSlots.place(get_undo_redo(), _generator, node, index, root, "Terrainy: draw %s" % node.name)
	var selection := EditorInterface.get_selection()
	selection.clear()
	selection.add_node(node)

func _draw_input(camera: Camera3D, event: InputEvent) -> int:
	var result := AFTER_GUI_INPUT_STOP
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_ESCAPE:
				# First Esc drops the gesture in progress, the next one leaves the tool.
				if _draft.points.is_empty():
					_stop_draw()
				else:
					_draft.reset()
			KEY_ENTER, KEY_KP_ENTER:
				if _draft.is_route():
					_commit_draw()
			KEY_BACKSPACE:
				_draft.pop_point()
			_:
				return AFTER_GUI_INPUT_PASS
	elif event is InputEventMouseMotion:
		_draft.track(camera, event.position, _brush.raycast(camera, event.position), event.is_command_or_control_pressed())
		if _draft.is_route() or _draft.points.is_empty():
			result = AFTER_GUI_INPUT_PASS
	elif event is InputEventMouseButton and event.shift_pressed and _draft.can_adjust() \
			and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
		if event.pressed:
			_draft.adjust(1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)
	elif event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_RIGHT:
		# A right-click (not a right-drag, which is the editor's free look) finishes a route, drops a
		# gesture in progress, or leaves the tool. The camera never loses the button.
		result = AFTER_GUI_INPUT_PASS
		if event.pressed:
			_right_press = event.position
		elif _right_press.is_finite():
			var clicked: bool = _right_press.distance_to(event.position) < 5.0
			_right_press = Vector2.INF
			if clicked:
				if _draft.is_route() and _draft.can_finish():
					_commit_draw()
				elif not _draft.points.is_empty():
					_draft.reset()
				else:
					_stop_draw()
	elif event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.alt_pressed and (event.pressed or _draft.points.is_empty() or _draft.is_route()):
			return AFTER_GUI_INPUT_PASS
		_draft.track(camera, event.position, _brush.raycast(camera, event.position), event.is_command_or_control_pressed())
		if event.pressed:
			_draft.add_point(_draft.cursor)
			if event.double_click and _draft.is_route() and _draft.can_finish():
				_commit_draw()
		elif not _draft.is_route():
			if _draft.can_finish():
				_commit_draw()
			else:
				_draft.pop_point()
	else:
		return AFTER_GUI_INPUT_PASS
	if _draft != null:
		_finish_draw.disabled = not _draft.can_finish()
		_sync_preview()
	update_overlays()
	return result

## Shift+1..6 pick the Draw tools: the kind whose hotkey [param event] is, or "". Plain digits are
## not available: with the editor's "Emulate Numpad" setting they are the view shortcuts. The
## physical key is used so the row works on layouts where digits are shifted characters.
static func _draw_hotkey(event: InputEvent) -> String:
	if not (event is InputEventKey and event.pressed and not event.echo and event.shift_pressed) \
			or event.ctrl_pressed or event.alt_pressed or event.meta_pressed:
		return ""
	var code: Key = event.physical_keycode if event.physical_keycode != KEY_NONE else event.keycode
	return DrawTool.kind_for_hotkey(code)

func _forward_3d_gui_input(camera: Camera3D, event: InputEvent) -> int:
	if not is_instance_valid(_generator) or _brush == null:
		return AFTER_GUI_INPUT_PASS
	_draw_camera = camera
	var tool := _draw_hotkey(event)
	if not tool.is_empty():
		# The key of the armed tool puts it away again.
		if _draft != null and _draft.kind == tool:
			_stop_draw()
		else:
			_start_draw(tool)
		return AFTER_GUI_INPUT_STOP
	if _draft != null:
		return _draw_input(camera, event)
	if _brush.is_active():
		var consumed: bool = _brush.handle_input(camera, event)
		if event is InputEventMouseMotion or consumed:
			update_overlays()
		return AFTER_GUI_INPUT_STOP if consumed else AFTER_GUI_INPUT_PASS
	# Nothing armed: the selected route takes Ctrl+click on itself, and the terrain is the handle.
	if not _grab.is_dragging() and _route.handle_input(camera, event):
		update_overlays()
		return AFTER_GUI_INPUT_STOP
	var hit := Vector3.INF
	if not _grab.is_dragging() and (event is InputEventMouseMotion and event.button_mask == 0 \
			or event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed):
		hit = _brush.raycast(camera, event.position)
	var before := [_grab.hover, _grab.pointed]
	var used := _grab.handle_input(camera, event, hit)
	if used or before != [_grab.hover, _grab.pointed] or _grab.is_dragging():
		update_overlays()
	return AFTER_GUI_INPUT_STOP if used else AFTER_GUI_INPUT_PASS

func _forward_3d_draw_over_viewport(overlay: Control) -> void:
	if _draft != null and is_instance_valid(_draw_camera):
		var note := _draft.placement_note(_generator, _preview) if is_instance_valid(_generator) else ""
		_draft.draw_overlay(overlay, _draw_camera, note)
		return
	if _brush == null:
		return
	if not _brush.is_active():
		if is_instance_valid(_draw_camera):
			_grab.draw_overlay(overlay, _draw_camera)
			_route.draw_overlay(overlay, _draw_camera)
		return
	var viewport := EditorInterface.get_editor_viewport_3d(0)
	var camera := viewport.get_camera_3d() if viewport else null
	if camera:
		_brush.draw_overlay(overlay, camera)

# --- Bake -----------------------------------------------------------------------------------

func _on_bake_pressed() -> void:
	if _generator == null:
		return
	_bake_dialog.current_file = "%s_baked.tscn" % _generator.name
	_bake_dialog.popup_centered_ratio(0.6)

func _on_bake_path(path: String) -> void:
	if _generator == null:
		return
	_generator.rebuild_now()
	var err := _generator.bake_to_scene(path)
	if err == OK:
		print("[terrainy] Baked terrain saved to %s" % path)
		EditorInterface.get_resource_filesystem().scan()
	else:
		push_error("[terrainy] Bake failed (error %d)" % err)

# --- Paint persistence + resample prompt ----------------------------------------------------

func _hook_all_generators() -> void:
	for gen in _generators_in(EditorInterface.get_edited_scene_root()):
		_hook_generator(gen)

static func _generators_in(node: Node, out: Array = []) -> Array:
	if node == null:
		return out
	if node is TerrainGenerator:
		out.append(node)
	for child in node.get_children():
		_generators_in(child, out)
	return out

func _on_node_added(node: Node) -> void:
	if node is TerrainGenerator:
		_hook_generator(node)

func _hook_generator(gen: TerrainGenerator) -> void:
	var cb := _on_resample_requested.bind(gen)
	if not gen.paint_resample_requested.is_connected(cb):
		gen.paint_resample_requested.connect(cb)

func _on_resample_requested(_old_size: float, _new_size: float, _old_grid: int, _new_grid: int, gen: TerrainGenerator) -> void:
	_resample_generator = gen
	_resample_dialog.popup_centered()

func _on_resample_confirmed() -> void:
	var gen := _resample_generator
	if gen and is_instance_valid(gen):
		gen.resample_pending_paint_layers(_resample_interp.get_selected_id())

func _on_resample_canceled() -> void:
	var gen := _resample_generator
	if gen and is_instance_valid(gen):
		gen.cancel_paint_resample()

## Scene save: write every generator's paint into the scene's bundle (atomic, one file).
func _save_external_data() -> void:
	for gen in _generators_in(EditorInterface.get_edited_scene_root()):
		var err: Error = gen.save_paint()
		if err != OK and err != ERR_UNCONFIGURED:
			push_error("[terrainy] Could not save paint bundle for %s at %s (error %d)" % [
				gen.name, gen.resolve_paint_bundle_path(), err])
