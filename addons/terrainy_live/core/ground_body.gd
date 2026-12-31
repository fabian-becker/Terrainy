extends StaticBody3D

## Collision for the ground, one height map shape per chunk. Only chunks that changed are made
## again, a few per frame.

const Heights = preload("res://addons/terrainy_live/core/heights.gd")
const CHUNK := 64
## Milliseconds of one frame spent on shapes.
const BUDGET := 3.0

var _heights: Heights
var _owners: Array[int] = []
var _queue: Dictionary = {}

func set_heights(heights: Heights, chunks: PackedInt32Array) -> void:
	var side := (heights.samples - 1) / CHUNK
	if _heights == null or _heights.samples != heights.samples or not is_equal_approx(_heights.cell, heights.cell):
		clear()
		for i in side * side:
			var id := create_shape_owner(self)
			var at := Vector3((i % side + 0.5) * CHUNK * heights.cell - heights.half(), 0, (i / side + 0.5) * CHUNK * heights.cell - heights.half())
			shape_owner_set_transform(id, Transform3D(Basis.from_scale(Vector3(heights.cell, 1, heights.cell)), at))
			_owners.append(id)
			_queue[i] = true
	_heights = heights
	for i in chunks:
		_queue[i] = true

func clear() -> void:
	for id in _owners:
		remove_shape_owner(id)
	_owners.clear()
	_queue.clear()
	_heights = null

## True once every shape is up to date.
func work(everything := false) -> bool:
	var until := Time.get_ticks_usec() + BUDGET * 1000.0
	for i: int in _queue.keys():
		_build(i)
		_queue.erase(i)
		if not everything and Time.get_ticks_usec() > until:
			break
	return _queue.is_empty()

func _build(i: int) -> void:
	var n := _heights.samples
	var side := (n - 1) / CHUNK
	var first := (i / side) * CHUNK * n + (i % side) * CHUNK
	var data := PackedFloat32Array()
	for z in CHUNK + 1:
		data.append_array(_heights.values.slice(first + z * n, first + z * n + CHUNK + 1))
	var shape: HeightMapShape3D
	if shape_owner_get_shape_count(_owners[i]) > 0:
		shape = shape_owner_get_shape(_owners[i], 0)
	else:
		shape = HeightMapShape3D.new()
		shape.map_width = CHUNK + 1
		shape.map_depth = CHUNK + 1
	shape.map_data = data
	if shape_owner_get_shape_count(_owners[i]) == 0:
		shape_owner_add_shape(_owners[i], shape)
