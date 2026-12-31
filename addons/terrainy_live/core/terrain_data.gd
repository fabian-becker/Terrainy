class_name TerrainData
extends Resource

## The finished ground of one [Terrain], written next to the scene when the scene is saved. A game
## starts from it: no computing, collision from the first frame, and it works without a rendering
## device (Compatibility, headless servers).

@export var cells := 0
@export var signature := 0
@export var heights: Image
@export var normals: Image
@export var splats: Array[Image] = []
