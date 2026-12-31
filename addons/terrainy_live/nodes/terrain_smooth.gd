@tool
@icon("res://addons/terrainy_live/icons/smooth.svg")
class_name TerrainSmooth
extends TerrainEffect

## Softens the ground as it is at this point of the tree. What comes after it stays sharp.

## How far a bump is spread out. At most 64 cells of the terrain.
@export_range(0.5, 64.0, 0.1, "suffix:m") var radius := 4.0:
	set(value):
		radius = maxf(value, 0.1)
		changed()

@export_range(0.0, 1.0, 0.01) var strength := 1.0:
	set(value):
		strength = clampf(value, 0.0, 1.0)
		changed()
