@tool
@icon("res://addons/terrainy_live/icons/area.svg")
class_name TerrainArea
extends Node3D

## A piece of ground. What happens there is decided by the effects below it: a mountain is an area
## with a [TerrainRaise], a [TerrainRoughen] and a [TerrainSurface]. They move, turn and grow with it.
##
## An area inside another area is clipped to it.

const Link = preload("res://addons/terrainy_live/core/terrain_link.gd")

enum Shape { ELLIPSE, RECTANGLE }

@export var shape := Shape.ELLIPSE:
	set(value):
		shape = value
		_changed()

## Metres across, along the node's own X and Z.
@export var size := Vector2(64, 64):
	set(value):
		size = value.max(Vector2(0.1, 0.1))
		_changed()

## How much of the way from the edge to the middle the effects fade in over. 0 is a hard edge.
@export_range(0.0, 1.0, 0.01) var softness := 0.3:
	set(value):
		softness = clampf(value, 0.0, 1.0)
		_changed()

func _init() -> void:
	set_notify_transform(true)

func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_TREE:
			Link.entered(self)
		NOTIFICATION_EXIT_TREE:
			Link.left(self)
		NOTIFICATION_TRANSFORM_CHANGED, NOTIFICATION_VISIBILITY_CHANGED, NOTIFICATION_CHILD_ORDER_CHANGED:
			Link.changed(self)

func _changed() -> void:
	Link.changed(self)
	update_gizmos()

## The area on the ground plane of the terrain: x and y are the terrain's X and Z. Leaning the node
## over does not lean the ground.
func plane_transform(to_terrain: Transform3D) -> Transform2D:
	var at := to_terrain * global_transform
	return Transform2D(Vector2(at.basis.x.x, at.basis.x.z), Vector2(at.basis.z.x, at.basis.z.z), Vector2(at.origin.x, at.origin.z))

func _get_configuration_warnings() -> PackedStringArray:
	return PackedStringArray() if Link.terrain_of(self) != null else PackedStringArray(["This area is not below a Terrain, so it does nothing."])
