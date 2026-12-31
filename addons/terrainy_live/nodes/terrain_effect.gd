@tool
@abstract
class_name TerrainEffect
extends Node

## What happens to the ground: the base of every effect.
##
## An effect has no place of its own. It acts inside its parent: a [TerrainArea], a [TerrainPath],
## or everywhere when the parent is the [Terrain]. Effects run in scene-tree order.

const Link = preload("res://addons/terrainy_live/core/terrain_link.gd")

## Off skips this effect.
@export var enabled := true:
	set(value):
		enabled = value
		changed()

func _enter_tree() -> void:
	Link.entered(self)

func _exit_tree() -> void:
	Link.left(self)

## Report an edit: the terrain runs again on the next frame.
func changed() -> void:
	Link.changed(self)
	if Engine.is_editor_hint() and is_inside_tree():
		update_configuration_warnings()

func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	if Link.terrain_of(self) == null:
		out.append("This effect is not below a Terrain, so it does nothing.")
	elif not (get_parent() is Terrain or get_parent() is TerrainArea or get_parent() is TerrainPath or get_parent().get_class() == "Node3D"):
		out.append("An effect acts inside its parent. Put it under a TerrainArea, a TerrainPath or the Terrain.")
	out.append_array(_warnings())
	return out

## The effect's own warnings.
func _warnings() -> PackedStringArray:
	return PackedStringArray()
