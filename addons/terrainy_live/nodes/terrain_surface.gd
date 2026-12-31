@tool
@icon("res://addons/terrainy_live/icons/surface.svg")
class_name TerrainSurface
extends TerrainEffect

## Covers the ground with a material. Surfaces lie on top of each other in tree order, and they
## look at the finished ground: "steeper than 30°" means steep once everything is in place.

## Share a [TerrainMaterial] between surfaces to get the same snow on three mountains.
@export var material: TerrainMaterial:
	set(value):
		if material != null and material.changed.is_connected(_material_changed):
			material.changed.disconnect(_material_changed)
		material = value
		if material != null:
			material.changed.connect(_material_changed)
		changed()

@export_range(0.0, 1.0, 0.01) var strength := 1.0:
	set(value):
		strength = clampf(value, 0.0, 1.0)
		changed()

@export_group("Only on slopes")
@export_range(0.0, 90.0, 0.5, "suffix:°") var slope_from := 0.0:
	set(value):
		slope_from = value
		changed()
@export_range(0.0, 90.0, 0.5, "suffix:°") var slope_to := 90.0:
	set(value):
		slope_to = value
		changed()
@export_range(0.0, 45.0, 0.5, "suffix:°") var slope_blend := 8.0:
	set(value):
		slope_blend = maxf(value, 0.0)
		changed()

@export_group("Only at heights")
## Metres above the terrain node.
@export var height_from := -10000.0:
	set(value):
		height_from = value
		changed()
@export var height_to := 10000.0:
	set(value):
		height_to = value
		changed()
@export_range(0.0, 50.0, 0.1, "or_greater", "suffix:m") var height_blend := 3.0:
	set(value):
		height_blend = maxf(value, 0.0)
		changed()
## Lets the height limits wander, so a snow line is not a contour line.
@export_range(0.0, 20.0, 0.1, "or_greater", "suffix:m") var ragged := 0.0:
	set(value):
		ragged = maxf(value, 0.0)
		changed()

func _material_changed() -> void:
	var terrain := Link.terrain_of(self) if is_inside_tree() else null
	if terrain != null:
		terrain.materials_changed()

func _warnings() -> PackedStringArray:
	return PackedStringArray() if material != null else PackedStringArray(["Choose a material: without one nothing is covered."])
