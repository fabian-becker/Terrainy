@tool
@icon("res://addons/terrainy_live/icons/roughen.svg")
class_name TerrainRoughen
extends TerrainEffect

## Adds relief to the ground. In an area the pattern belongs to the area: it moves and turns with it.

enum Style { ROLLING, RIDGED, BANDED, LUMPY, CRACKED, PLATEAUS }

## Style -> noise type, fractal type, cellular return type, as FastNoiseLite's GLSL port numbers them.
const STYLES := {
	Style.ROLLING: [1, 1, 1],
	Style.RIDGED: [1, 2, 1],
	Style.BANDED: [1, 3, 1],
	Style.LUMPY: [4, 1, 1],
	Style.CRACKED: [2, 1, 1],
	Style.PLATEAUS: [2, 0, 0],
}

@export var style := Style.ROLLING:
	set(value):
		style = value
		changed()

## How far the ground moves up and down.
@export_range(0.0, 60.0, 0.1, "or_greater", "suffix:m") var amount := 4.0:
	set(value):
		amount = value
		changed()

## Distance between two features.
@export_range(1.0, 400.0, 0.5, "or_greater", "suffix:m") var feature_size := 40.0:
	set(value):
		feature_size = maxf(value, 0.1)
		changed()

## Finer copies of the pattern on top of it.
@export_range(1, 8) var detail := 4:
	set(value):
		detail = clampi(value, 1, 8)
		changed()

## Bends the pattern so it looks less regular.
@export_range(0.0, 2.0, 0.01) var warp := 0.0:
	set(value):
		warp = maxf(value, 0.0)
		changed()

## Longer features along the area's X: dunes, strata.
@export_range(1.0, 10.0, 0.05, "or_greater") var stretch := 1.0:
	set(value):
		stretch = maxf(value, 0.05)
		changed()

## 0 is the same relief all over, 1 grows from nothing at the edge to the full amount in the middle.
@export_range(0.0, 1.0, 0.01) var toward_middle := 0.0:
	set(value):
		toward_middle = clampf(value, 0.0, 1.0)
		changed()

@export var noise_seed := 0:
	set(value):
		noise_seed = value
		changed()
