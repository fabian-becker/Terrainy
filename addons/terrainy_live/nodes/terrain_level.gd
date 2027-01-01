@tool
@icon("res://addons/terrainy_live/icons/level.svg")
class_name TerrainLevel
extends TerrainEffect

## Brings the ground to one height: a building pad in an area, a road bed along a path.

enum Only { CUT_AND_FILL, CUT, FILL }

## On: an area takes the height of the ground at its middle, a path runs along the ground below it.
## Move a hill underneath and it follows. Off: the height of the node, or of the route's own points.
@export var follow_ground := true:
	set(value):
		follow_ground = value
		notify_property_list_changed()
		changed()

## Along a path: how far bumps are evened out. More gives a road gentler grades and deeper cuts.
@export_range(0.0, 200.0, 0.5, "or_greater", "suffix:m") var even_out := 24.0:
	set(value):
		even_out = maxf(value, 0.0)
		changed()

## Along a path: only ever down, towards the lower end of the route, as water needs it. What stands in
## the way is cut through.
@export var downhill := false:
	set(value):
		downhill = value
		changed()

## Metres above that height, or below it.
@export_range(-50.0, 50.0, 0.05, "or_less", "or_greater", "suffix:m") var offset := 0.0:
	set(value):
		offset = value
		changed()

## Cut leaves lower ground alone, Fill leaves higher ground alone.
@export var only := Only.CUT_AND_FILL:
	set(value):
		only = value
		changed()

@export_range(0.0, 1.0, 0.01) var strength := 1.0:
	set(value):
		strength = clampf(value, 0.0, 1.0)
		changed()

func _enter_tree() -> void:
	super()
	notify_property_list_changed()

func _validate_property(property: Dictionary) -> void:
	var where := get_parent()
	if property["name"] in ["even_out", "downhill"] and not (where is TerrainPath and follow_ground) \
			or property["name"] == "follow_ground" and where is Terrain:
		property["usage"] = PROPERTY_USAGE_STORAGE
