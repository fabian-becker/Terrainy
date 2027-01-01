extends RefCounted

## Packs the textures of the [TerrainMaterial]s into three texture arrays, one layer each, and
## sets everything about them on the ground material. Sizes and formats may differ: every layer is
## brought to the largest size, up to [constant MAX_SIZE].

const MAX_SIZE := 2048
## Length of the lists in ground.gdshader.
const SLOTS := 256

var _key: Array = []

func apply(materials: Array[TerrainMaterial], to: ShaderMaterial) -> void:
	var tints := PackedColorArray()
	var looks := PackedVector4Array()
	var key: Array = []
	for m in materials:
		tints.append(m.tint)
		looks.append(Vector4(1.0 / m.tile_size, m.normal_strength, m.roughness, 0.0))
		key.append([m.albedo, m.normal, m.roughness_texture])
	tints.resize(SLOTS)
	looks.resize(SLOTS)
	to.set_shader_parameter("surface_count", materials.size())
	to.set_shader_parameter("surface_tint", tints)
	to.set_shader_parameter("surface_look", looks)
	if key == _key or materials.is_empty():
		return
	_key = key
	to.set_shader_parameter("albedo_maps", _array(key.map(func(k): return k[0]), Image.FORMAT_RGBA8, Color.WHITE))
	to.set_shader_parameter("detail_maps", _array(key.map(func(k): return k[1]), Image.FORMAT_RGBA8, Color(0.5, 0.5, 1.0)))
	to.set_shader_parameter("roughness_maps", _array(key.map(func(k): return k[2]), Image.FORMAT_R8, Color.WHITE))

static func _array(textures: Array, format: Image.Format, fallback: Color) -> Texture2DArray:
	var images: Array[Image] = []
	var size := 4
	for t: Texture2D in textures:
		var image: Image = t.get_image() if t != null else null
		if image != null and not image.is_empty():
			image = image.duplicate()
			if image.is_compressed():
				image.decompress()
			size = maxi(size, mini(maxi(image.get_width(), image.get_height()), MAX_SIZE))
		else:
			image = null
		images.append(image)
	for i in images.size():
		if images[i] == null:
			images[i] = Image.create_empty(size, size, false, format)
			images[i].fill(fallback)
		images[i].clear_mipmaps()
		images[i].convert(format)
		if images[i].get_size() != Vector2i(size, size):
			images[i].resize(size, size, Image.INTERPOLATE_LANCZOS)
		images[i].generate_mipmaps()
	var out := Texture2DArray.new()
	out.create_from_images(images)
	return out
