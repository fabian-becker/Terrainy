@tool
extends EditorInspectorPlugin

## Shows the style of a [TerrainRoughen] as a grid of pictures instead of a list of names. The
## pictures are real relief, see icons/make_styles.gd.

const SHEET := "res://addons/terrainy_live/icons/styles.webp"

func _can_handle(object: Object) -> bool:
	return object is TerrainRoughen

func _parse_property(_object: Object, _type: Variant.Type, name: String, _hint: PropertyHint, _hint_text: String, _usage: int, _wide: bool) -> bool:
	if name != "style":
		return false
	add_property_editor(name, Grid.new())
	return true

class Grid:
	extends EditorProperty

	const COLUMNS := 3
	var _buttons: Array[Button] = []

	func _init() -> void:
		var grid := GridContainer.new()
		grid.columns = COLUMNS
		var group := ButtonGroup.new()
		# Not preloaded: the plugin has to start before Godot has imported the picture, too.
		var sheet: Texture2D = load(SHEET)
		var size := Vector2(sheet.get_width() / float(TerrainRoughen.Style.size()), sheet.get_height())
		for style: String in TerrainRoughen.Style:
			var value: int = TerrainRoughen.Style[style]
			var picture := AtlasTexture.new()
			picture.atlas = sheet
			picture.region = Rect2(Vector2(size.x * value, 0), size)
			var button := Button.new()
			button.text = style.capitalize()
			button.icon = picture
			button.expand_icon = true
			button.icon_alignment = HORIZONTAL_ALIGNMENT_CENTER
			button.vertical_icon_alignment = VERTICAL_ALIGNMENT_TOP
			button.clip_text = true
			button.toggle_mode = true
			button.button_group = group
			button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			button.custom_minimum_size = Vector2(64, 84) * EditorInterface.get_editor_scale()
			button.pressed.connect(func(): emit_changed(get_edited_property(), value))
			grid.add_child(button)
			add_focusable(button)
			_buttons.append(button)
		add_child(grid)
		set_bottom_editor(grid)

	## The editor tints the icon of a pressed button, which would hide the picture. A frame instead.
	func _notification(what: int) -> void:
		if what != NOTIFICATION_THEME_CHANGED:
			return
		var frame := StyleBoxFlat.new()
		frame.bg_color = Color(get_theme_color(&"accent_color", &"Editor"), 0.25)
		frame.border_color = get_theme_color(&"accent_color", &"Editor")
		frame.set_border_width_all(roundi(2.0 * EditorInterface.get_editor_scale()))
		frame.set_corner_radius_all(roundi(3.0 * EditorInterface.get_editor_scale()))
		frame.set_content_margin_all(5.0 * EditorInterface.get_editor_scale())
		for button in _buttons:
			for state: StringName in [&"icon_normal_color", &"icon_hover_color", &"icon_pressed_color", &"icon_hover_pressed_color", &"icon_focus_color"]:
				button.add_theme_color_override(state, Color.WHITE)
			button.add_theme_stylebox_override(&"pressed", frame)
			button.add_theme_stylebox_override(&"hover_pressed", frame)

	func _update_property() -> void:
		_buttons[get_edited_object().get(get_edited_property())].set_pressed_no_signal(true)

	func _set_read_only(read_only: bool) -> void:
		for button in _buttons:
			button.disabled = read_only
