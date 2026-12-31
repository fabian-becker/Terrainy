@tool
@icon("res://addons/terrainy_live/icons/raise.svg")
class_name TerrainRaise
extends TerrainEffect

## Lifts the ground, or digs into it with a negative height.

enum Form { FLAT, DOME, CONE, PEAK, CUSTOM }

## Metres in the middle.
@export_range(-200.0, 200.0, 0.1, "or_less", "or_greater", "suffix:m") var height := 20.0:
	set(value):
		height = value
		changed()

## How the height grows from the edge (left) to the middle (right).
@export var form := Form.DOME:
	set(value):
		form = value
		notify_property_list_changed()
		changed()

## Edge to middle, 0 to 1. Used when [member form] is Custom.
@export var custom_form: Curve:
	set(value):
		if custom_form != null and custom_form.changed.is_connected(changed):
			custom_form.changed.disconnect(changed)
		custom_form = value
		if custom_form != null:
			custom_form.changed.connect(changed)
		changed()

static var _forms: Dictionary = {}

func _validate_property(property: Dictionary) -> void:
	if property["name"] == "custom_form" and form != Form.CUSTOM:
		property["usage"] = PROPERTY_USAGE_STORAGE

func curve() -> Curve:
	if form == Form.CUSTOM and custom_form != null:
		return custom_form
	if _forms.is_empty():
		_forms[Form.FLAT] = _make([Vector2(0, 1), 0.0, Vector2(1, 1), 0.0])
		_forms[Form.DOME] = _make([Vector2(0, 0), 0.0, Vector2(1, 1), 0.0])
		_forms[Form.CONE] = _make([Vector2(0, 0), 1.0, Vector2(1, 1), 1.0])
		_forms[Form.PEAK] = _make([Vector2(0, 0), 0.2, Vector2(0.55, 0.45), 1.6, Vector2(1, 1), 0.4])
	return _forms.get(form, _forms[Form.DOME])

## [param points]: position, slope, position, slope...
static func _make(points: Array) -> Curve:
	var made := Curve.new()
	for i in range(0, points.size(), 2):
		made.add_point(points[i], points[i + 1], points[i + 1])
	return made

func _warnings() -> PackedStringArray:
	return PackedStringArray(["Custom needs a curve; Dome is used until there is one."]) if form == Form.CUSTOM and custom_form == null else PackedStringArray()
