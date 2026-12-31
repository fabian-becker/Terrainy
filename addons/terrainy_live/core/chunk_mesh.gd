extends RefCounted

## The one flat mesh every chunk is drawn with. The ground shader lifts it. Coarser versions are in
## it as Godot mesh LODs, so the engine picks one per chunk, per camera and per shadow pass.

const CHUNK := 64
const STEPS: PackedInt32Array = [2, 4, 8, 16]
## Metres of error a coarser version is taken to have, per metre of its cells.
const ERROR := 0.08

static func build(cell: float) -> ArrayMesh:
	var side := CHUNK + 1
	var vertices := PackedVector3Array()
	for z in side:
		for x in side:
			vertices.append(Vector3(x, 0, z) * cell)
	# A skirt hangs from the rim to cover the gap where two chunks use different versions. The shader
	# knows its vertices by the height below 0.
	var rim := PackedInt32Array()
	for i in CHUNK:
		rim.append(i)
	for i in CHUNK:
		rim.append(i * side + CHUNK)
	for i in CHUNK:
		rim.append(CHUNK * side + CHUNK - i)
	for i in CHUNK:
		rim.append((CHUNK - i) * side)
	var skirt := vertices.size()
	for i in rim:
		vertices.append(vertices[i] + Vector3.DOWN)
	var normals := PackedVector3Array()
	normals.resize(vertices.size())
	normals.fill(Vector3.UP)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = _indices(1, rim, skirt)
	var lods := {}
	for step in STEPS:
		lods[cell * step * ERROR] = _indices(step, rim, skirt)
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], lods)
	return mesh

static func _indices(step: int, rim: PackedInt32Array, skirt: int) -> PackedInt32Array:
	var side := CHUNK + 1
	var out := PackedInt32Array()
	for z in range(0, CHUNK, step):
		for x in range(0, CHUNK, step):
			var a := z * side + x
			var c := a + step * side
			out.append_array([a, a + step, c, a + step, c + step, c])
	for i in range(0, rim.size(), step):
		var j := (i + step) % rim.size()
		out.append_array([rim[j], rim[i], skirt + i, rim[j], skirt + i, skirt + j])
	return out
