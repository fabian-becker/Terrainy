@tool
@icon("res://addons/terrainy_live/icons/surface.svg")
class_name TerrainMaterial
extends Resource

## What a [TerrainSurface] covers the ground with. Every texture is optional.

@export var tint := Color.WHITE:
	set(value):
		tint = value
		emit_changed()
@export var albedo: Texture2D:
	set(value):
		albedo = value
		emit_changed()
@export var normal: Texture2D:
	set(value):
		normal = value
		emit_changed()
@export_range(0.0, 2.0, 0.01) var normal_strength := 1.0:
	set(value):
		normal_strength = value
		emit_changed()
@export var roughness_texture: Texture2D:
	set(value):
		roughness_texture = value
		emit_changed()
@export_range(0.0, 1.0, 0.01) var roughness := 0.9:
	set(value):
		roughness = value
		emit_changed()
## Metres one repeat of the textures covers.
@export_range(0.25, 100.0, 0.25, "or_greater", "suffix:m") var tile_size := 8.0:
	set(value):
		tile_size = maxf(value, 0.01)
		emit_changed()
