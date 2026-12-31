extends Camera3D

## The authored camera transform is the opening shot. The other views look back along
## the road and up the gorge. All three are orbitable; H toggles the controls hint.
@export var focus := Vector3(0, 15, 0)
@export var terrain: TerrainGenerator

var _home: Vector3
var _home_focus: Vector3
var _yaw: float
var _pitch: float
var _distance: float
var _hint: Label
var _fade: Tween

func _ready() -> void:
	_home = position
	_home_focus = focus
	_view(position, focus)
	var ui := CanvasLayer.new()
	add_child(ui)
	_hint = Label.new()
	_hint.text = "JUNIPER PASS    /    1–3  Views     •     Drag  Orbit     •     Scroll  Zoom     •     H  Help"
	_hint.add_theme_color_override("font_outline_color", Color(0.03, 0.08, 0.10, 0.8))
	_hint.add_theme_constant_override("outline_size", 5)
	ui.add_child(_hint)
	_hint.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	_hint.position.y -= 24
	if not terrain.is_ready():
		await terrain.terrain_ready
	_update_view()
	_fade = create_tween()
	_fade.tween_interval(7.0)
	_fade.tween_property(_hint, "modulate:a", 0.0, 1.0)

func _view(eye: Vector3, target: Vector3) -> void:
	focus = target
	var offset := eye - focus
	_distance = offset.length()
	_pitch = asin(offset.y / _distance)
	_yaw = atan2(offset.x, offset.z)
	_update_view()

func _update_view() -> void:
	var arm := Vector3(sin(_yaw) * cos(_pitch), sin(_pitch), cos(_yaw) * cos(_pitch))
	var eye := focus + arm * _distance
	if terrain.has_terrain() and terrain.get_terrain_world_rect().has_point(Vector2(eye.x, eye.z)):
		eye.y = maxf(eye.y, terrain.get_height_at(eye) + 4.0)
	look_at_from_position(eye, focus, Vector3.UP)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_1, KEY_HOME:
				_view(_home, _home_focus)
			KEY_2:
				_view(Vector3(33, 34, 85), Vector3(43, 16, 18))
			KEY_3:
				_view(Vector3(-21, 33, 45), Vector3(-1, 16, -48))
			KEY_H:
				if _fade and _fade.is_valid():
					_fade.kill()
				_hint.modulate.a = 1.0 if _hint.modulate.a < 0.5 else 0.0
	elif event is InputEventMouseMotion and event.button_mask & MOUSE_BUTTON_MASK_LEFT:
		_yaw -= event.relative.x * 0.006
		_pitch = clampf(_pitch + event.relative.y * 0.005, 0.07, 1.5)
		_update_view()
	elif event is InputEventMouseButton and event.pressed:
		if event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			var factor := 0.90 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 1.0 / 0.90
			_distance = clampf(_distance * factor, 12.0, 360.0)
			_update_view()
