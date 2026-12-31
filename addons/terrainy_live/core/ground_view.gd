extends RefCounted

## Draws the ground: one instance of the chunk mesh per chunk, all with the same material.
## Plain RenderingServer instances, so the editor does not take the undisplaced meshes for something
## to click on.

const ChunkMesh = preload("res://addons/terrainy_live/core/chunk_mesh.gd")
const SurfaceTextures = preload("res://addons/terrainy_live/core/surface_textures.gd")
const SHADER = preload("res://addons/terrainy_live/shaders/ground.gdshader")
const CHUNK := 64
## Depth of the skirts, in cells: twice the cells of the coarsest chunk mesh.
const SKIRT := 32.0

var material := ShaderMaterial.new()
var _textures := SurfaceTextures.new()
var _mesh: ArrayMesh
var _instances: Array[RID] = []
var _cells := 0
var _cell := 0.0
var _scenario := RID()
var _at := Transform3D()
var _visible := true
var _revision := 0

func _init() -> void:
	material.shader = SHADER

func set_grid(cells: int, cell: float) -> void:
	if cells == _cells and is_equal_approx(cell, _cell):
		return
	_free_instances()
	_cells = cells
	_cell = cell
	_mesh = ChunkMesh.build(cell)
	_mesh.surface_set_material(0, material)
	for i in (cells / CHUNK) * (cells / CHUNK):
		var rid := RenderingServer.instance_create2(_mesh.get_rid(), _scenario)
		_instances.append(rid)
	material.set_shader_parameter("size", cells * cell)
	material.set_shader_parameter("samples", cells + 1)
	material.set_shader_parameter("skirt", cell * SKIRT)
	# Until the heights are known, draw every chunk whatever the camera looks at.
	set_ranges(PackedVector2Array())
	_place()

func set_maps(heights: Texture2D, normals: Texture2D, splats: TextureLayered) -> void:
	material.set_shader_parameter("height_map", heights)
	material.set_shader_parameter("normal_map", normals)
	material.set_shader_parameter("splat_map", splats)

func set_materials(materials: Array[TerrainMaterial]) -> void:
	_textures.apply(materials, material)

## Lowest and highest point per chunk, for culling.
func set_ranges(ranges: PackedVector2Array) -> void:
	var width := _cell * CHUNK
	for i in _instances.size():
		var r := ranges[i] if i < ranges.size() else Vector2(-10000, 10000)
		r.x -= _cell * SKIRT
		RenderingServer.instance_set_custom_aabb(_instances[i], AABB(Vector3(0, r.x, 0), Vector3(width, maxf(r.y - r.x, 0.01), width)))

func set_world(scenario: RID) -> void:
	_scenario = scenario
	for rid in _instances:
		RenderingServer.instance_set_scenario(rid, scenario)

func set_transform(at: Transform3D) -> void:
	_at = at
	_place()

func set_visible(on: bool) -> void:
	_visible = on
	for rid in _instances:
		RenderingServer.instance_set_visible(rid, on)

## Tell the renderer that a frame is due. It does not notice new contents in a GPU texture, and the
## editor only draws when something changed.
func poke() -> void:
	_revision += 1
	material.set_shader_parameter("revision", _revision)

func free_all() -> void:
	_free_instances()

func _place() -> void:
	var side := _cells / CHUNK
	var corner := -0.5 * _cells * _cell
	for i in _instances.size():
		var local := Vector3(corner + (i % side) * CHUNK * _cell, 0, corner + (i / side) * CHUNK * _cell)
		RenderingServer.instance_set_transform(_instances[i], _at * Transform3D(Basis(), local))
		RenderingServer.instance_set_visible(_instances[i], _visible)
	material.set_shader_parameter("to_terrain", _at.affine_inverse())

func _free_instances() -> void:
	for rid in _instances:
		RenderingServer.free_rid(rid)
	_instances.clear()
