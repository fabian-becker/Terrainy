@tool
@icon("res://addons/terrainy_live/icons/path.svg")
class_name TerrainPath
extends Path3D

## A strip of ground along a route. The node is the route: bend it with Godot's own path tools.
## What happens along it is decided by the effects below it: a road is a path with a [TerrainLevel]
## and a [TerrainSurface].

const Link = preload("res://addons/terrainy_live/core/terrain_link.gd")
const MAX_POINTS := 4096

## Metres from one edge to the other.
@export_range(0.5, 200.0, 0.1, "or_greater", "suffix:m") var width := 12.0:
	set(value):
		width = maxf(value, 0.1)
		_changed()

## How much of the way from the edge to the middle the effects fade in over. 0 is a hard edge.
@export_range(0.0, 1.0, 0.01) var softness := 0.5:
	set(value):
		softness = clampf(value, 0.0, 1.0)
		_changed()

## Metres between two points of the last [method line].
var line_spacing := 1.0
var _line := PackedVector3Array()
var _line_key: Array = []

func _init() -> void:
	set_notify_transform(true)
	curve_changed.connect(_route_changed)

func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_TREE:
			Link.entered(self)
		NOTIFICATION_EXIT_TREE:
			Link.left(self)
		NOTIFICATION_TRANSFORM_CHANGED, NOTIFICATION_VISIBILITY_CHANGED, NOTIFICATION_CHILD_ORDER_CHANGED:
			Link.changed(self)

func _route_changed() -> void:
	_line_key = []
	_changed()

func _changed() -> void:
	Link.changed(self)
	update_gizmos()
	if Engine.is_editor_hint() and is_inside_tree():
		update_configuration_warnings()

## The route as points in the terrain's own space, about [param spacing] metres apart. Kept until the
## route, the node or the spacing changes.
func line(to_terrain: Transform3D, spacing: float) -> PackedVector3Array:
	var at := to_terrain * global_transform
	var key := [at, spacing]
	if key == _line_key:
		return _line
	_line = PackedVector3Array()
	_line_key = key
	var length := curve.get_baked_length() if curve != null and curve.point_count > 1 else 0.0
	if length > 0.0:
		var count := clampi(ceili(length / maxf(spacing, 0.05)), 1, MAX_POINTS - 1)
		line_spacing = length / count
		for i in count + 1:
			_line.append(at * curve.sample_baked(length * i / count, true))
	return _line

func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	if Link.terrain_of(self) == null:
		out.append("This path is not below a Terrain, so it does nothing.")
	if curve == null or curve.point_count < 2:
		out.append("The route needs at least two points.")
	return out
