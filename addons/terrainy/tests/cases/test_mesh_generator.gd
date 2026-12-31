extends "res://addons/terrainy/tests/framework/test_case.gd"

## The chunk mesh builder: the inlined normal/tangent math matches the reference slope helper at
## every vertex (interior and border, with and without a bordered normal source), and the per-size
## UV/index arrays it reuses are never shared with a caller that appends to them.

const MeshGen = preload("res://addons/terrainy/gen/build/mesh_generator.gd")

func _noise_image(w: int, h: int, seed: int) -> Image:
	var n := FastNoiseLite.new()
	n.seed = seed
	n.frequency = 0.07
	var data := PackedFloat32Array()
	data.resize(w * h)
	for i in w * h:
		data[i] = n.get_noise_2d(i % w, i / w) * 15.0
	return Image.create_from_data(w, h, false, Image.FORMAT_RF, data.to_byte_array())

## Reference normal/tangent of vertex (x, z) through the helpers the loop inlines.
func _check_frame(arrays: Array, src: Image, w: int, h: int, step: Vector2, stride: int, border: Vector2i, label: String) -> void:
	var heights := src.get_data().to_float32_array()
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var tangents: PackedFloat32Array = arrays[Mesh.ARRAY_TANGENT]
	var bad := 0
	for z in h:
		for x in w:
			var nx := border.x + x * stride
			var nz := border.y + z * stride
			var dx := MeshGen._slope_at(heights, nx, nz, src.get_width(), src.get_height(), step.x, 1, true)
			var dz := MeshGen._slope_at(heights, nx, nz, src.get_width(), src.get_height(), step.y, 1, false)
			var vi := z * w + x
			var tangent := MeshGen._tangent_from_slope(dx)
			if normals[vi] != Vector3(-dx, 1.0, -dz).normalized() or Vector4(tangents[vi * 4], tangents[vi * 4 + 1], tangents[vi * 4 + 2], tangents[vi * 4 + 3]) != tangent:
				bad += 1
	t.check_eq(bad, 0, "%s: every vertex frame equals the reference exactly" % label)

func test_inlined_normals_match_the_reference_at_every_vertex() -> void:
	var size := Vector2(64, 64)
	var plain := _noise_image(65, 65, 1)
	_check_frame(MeshGen.generate_surface_arrays(plain, size, null, false), plain, 65, 65, Vector2(1, 1), 1, Vector2i.ZERO, "one-sided borders")
	var src := _noise_image(67, 67, 2)
	var fine := src.get_region(Rect2i(1, 1, 65, 65))
	_check_frame(MeshGen.generate_surface_arrays(fine, size, null, false, src, 1, Vector2i(-1, -1)), src, 65, 65, Vector2(1, 1), 1, Vector2i(1, 1), "bordered source")
	var lod := _noise_image(17, 17, 3)
	_check_frame(MeshGen.generate_surface_arrays(lod, size, null, false, src, 4, Vector2i(-1, -1)), src, 17, 17, Vector2(1, 1), 4, Vector2i(1, 1), "LOD stride 4")

func test_reused_grid_arrays_are_never_shared_with_the_caller() -> void:
	var hm := _noise_image(33, 33, 4)
	var a := MeshGen.generate_surface_arrays(hm, Vector2(32, 32), null, false)
	var uvs: PackedVector2Array = a[Mesh.ARRAY_TEX_UV]
	var indices: PackedInt32Array = a[Mesh.ARRAY_INDEX]
	uvs.append(Vector2(9, 9))  # what the skirt and hole paths do to their arrays
	indices.append(0)
	var b := MeshGen.generate_surface_arrays(hm, Vector2(32, 32), null, false)
	t.check_eq(b[Mesh.ARRAY_TEX_UV].size(), 33 * 33, "the next chunk of that size gets clean UVs")
	t.check_eq(b[Mesh.ARRAY_INDEX].size(), 32 * 32 * 6, "and clean indices")
	t.check_eq(b[Mesh.ARRAY_TEX_UV][33 * 33 - 1], Vector2(1, 1), "UV of the last sample")
