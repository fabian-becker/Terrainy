extends "res://addons/terrainy/tests/framework/test_case.gd"

## R6 — surface / material layer regression: TerrainyTextureLayer (21 exports),
## TerrainySurfaceContribution (5) plus the non-property claims of material_builder.gd,
## the palette/planes path (control_maps.gd) and shaders/terrain2_material.gdshader.
##
## The dummy renderer cannot shade, so every assertion here is a headless fact: the shader
## uniforms the builder uploads (layer params, texture flags, layer_texture_index), the
## Texture2DArray dimensions it creates, the R8/RG8 claim and modulation planes, the Image the
## builder converts per layer, and the documented CPU weight mirror
## (MaterialBuilder.blend_weights, behind TerrainyAPI.get_texture_blend_at).
##
## What this file deliberately does NOT assert: anything that only exists after the fragment
## shader runs (the multiply of tint x texture, Multiply-mode albedo modulation, the visible
## result of uv_scale as metres-per-tile). Those rows are UNTESTABLE in the report with the
## windowed command that would decide them.

const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")

# --- helpers -------------------------------------------------------------------------------

func _layer(layer_label: String = "layer") -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = layer_label
	return l

## An RGBA8 ImageTexture of one flat colour (no import pipeline, exact pixels).
func _tex(size: int, color: Color) -> ImageTexture:
	var image := Image.create(size, size, false, Image.FORMAT_RGBA8)
	image.fill(color)
	return ImageTexture.create_from_image(image)

func _set_layers(gen: TerrainGenerator, layers: Array) -> void:
	var typed: Array[TerrainyTextureLayer] = []
	for l in layers:
		typed.append(l)
	gen.texture_layers = typed

func _contrib(layer: TerrainyTextureLayer, mode: int = 0, strength: float = 1.0, gate: bool = false) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = mode
	c.strength = strength
	c.respect_layer_gate = gate
	return c

func _field(contribs: Array, height: float = 0.0, size: Vector2 = Vector2(20, 20)) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.profile_height = height
	f.region_size = size
	f.domain_falloff = null
	var typed: Array[TerrainySurfaceContribution] = []
	for c in contribs:
		typed.append(c)
	f.surface_contributions = typed
	return f

func _global_heightmap(height: float) -> TerrainHeightmapNode:
	var hm := TerrainHeightmapNode.new()
	hm.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	hm.blend_mode = TerrainTypes.BlendMode.REPLACE
	hm.source_texture = ImageTexture.create_from_image(make_ramp_image(Vector2i(65, 65), 1.0))
	hm.elevation_min = 0.0
	hm.elevation_max = height
	return hm

## The material installed on the chunks (the auto material, or the custom one).
func _material(gen: TerrainGenerator) -> ShaderMaterial:
	var chunk = gen.get_chunk_manager().chunks.values()[0]
	return chunk.mesh_instance.material_override

func _vec4(mat: ShaderMaterial, param: String, index: int) -> Vector4:
	var values: PackedVector4Array = mat.get_shader_parameter(param)
	return values[index]

func _texture_array(mat: ShaderMaterial, param: String) -> Texture2DArray:
	return mat.get_shader_parameter(param) as Texture2DArray

## Claim of palette layer `index` at world XZ, straight out of the R8 weight plane.
func _claim(gen: TerrainGenerator, index: int, x: float, z: float) -> float:
	var image: Image = gen.get_weight_planes()["claims"][index]
	var world := gen.get_terrain_world_rect()
	var size := image.get_size()
	var px := Vector2i(clampi(int((x - world.position.x) / world.size.x * size.x), 0, size.x - 1),
		clampi(int((z - world.position.y) / world.size.y * size.y), 0, size.y - 1))
	return image.get_pixelv(px).r

## RG8 modulation plane texel: R = add, G = suppress.
func _modulation(gen: TerrainGenerator, index: int, x: float, z: float) -> Color:
	var image: Image = gen.get_weight_planes()["modulation"][index]
	var world := gen.get_terrain_world_rect()
	var size := image.get_size()
	var px := Vector2i(clampi(int((x - world.position.x) / world.size.x * size.x), 0, size.x - 1),
		clampi(int((z - world.position.y) / world.size.y * size.y), 0, size.y - 1))
	return image.get_pixelv(px)

func _slope_deg(gen: TerrainGenerator, x: float, z: float) -> float:
	var n := gen.get_normal_at(Vector3(x, 0, z))
	return rad_to_deg(acos(clampf(n.y, 0.0, 1.0)))

func _world_y(gen: TerrainGenerator, x: float, z: float) -> float:
	return gen.get_height_at(Vector3(x, 0, z))

# --- TerrainyTextureLayer: the uniform contract --------------------------------------------

## Every TerrainyTextureLayer default has to arrive in the shader as a neutral layer: the band
## covers everything, both falloffs are at their soft defaults, the tint is white, roughness is 1
## and metallic 0 — the values the shader's `calculate_layer_weight()` and albedo multiply expect.
func test_default_layer_uploads_neutral_layer_params() -> void:
	var l := _layer("default")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [l])
	build(gen)
	var mat := _material(gen)
	t.check_eq(mat.get_shader_parameter("layer_count"), 1, "one palette layer")
	var hs := _vec4(mat, "layer_height_slope_params", 0)
	t.check_almost_eq(hs.x, -1000.0, "height_min default", 0.001)
	t.check_almost_eq(hs.y, 1000.0, "height_max default", 0.001)
	t.check_almost_eq(hs.z, 5.0, "height_falloff default", 0.001)
	t.check_almost_eq(hs.w, 0.0, "slope_min default, radians", 0.0001)
	var bp := _vec4(mat, "layer_blend_params", 0)
	t.check_almost_eq(bp.x, 1.0, "layer_strength default", 0.001)
	t.check_almost_eq(bp.y, deg_to_rad(90.0), "slope_max default, 90 deg in radians", 0.0001)
	t.check_almost_eq(bp.z, deg_to_rad(10.0), "slope_falloff default, 10 deg in radians", 0.0001)
	t.check_eq(int(bp.w), 0, "blend_mode default is Normal")
	var uv := _vec4(mat, "layer_uv_params", 0)
	t.check_eq(uv, Vector4(10.0, 10.0, 0.0, 0.0), "uv_scale 10 m/tile, no offset")
	var cn := _vec4(mat, "layer_color_normal", 0)
	t.check_eq(cn, Vector4(1.0, 1.0, 1.0, 1.0), "white tint, normal_strength 1")
	var pbr := _vec4(mat, "layer_pbr_params", 0)
	t.check_almost_eq(pbr.x, 1.0, "roughness default", 0.001)
	t.check_almost_eq(pbr.y, 0.0, "metallic default", 0.001)
	t.check_almost_eq(pbr.z, 1.0, "ao_strength default", 0.001)
	t.check_eq(_vec4(mat, "layer_texture_flags", 0), Vector4.ZERO, "no texture flags for a bare layer")
	t.check_eq(_vec4(mat, "layer_extra_flags", 0), Vector4.ZERO, "not contribution-owned")

## `layer_texture_index` has to be uploaded. The uniform's default is 0, so without the upload
## every layer samples slice 0 of every array — invisible while nothing carries a texture, and a
## solid white terrain as soon as the first layer is one without a texture (its slice is white).
## The array carries one slice per layer, so the index is the layer index.
func test_layer_texture_index_pins_each_layer_to_its_own_slice() -> void:
	var naked := _layer("naked")          # layer 0: no albedo texture at all -> white slice
	var red := _layer("red")
	red.albedo_texture = _tex(64, Color(1, 0, 0, 1))
	var green := _layer("green")
	green.albedo_texture = _tex(64, Color(0, 1, 0, 1))
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [naked, red, green])
	build(gen)
	var mat := _material(gen)
	var index = mat.get_shader_parameter("layer_texture_index")
	t.check(index is PackedInt32Array, "layer_texture_index is uploaded (%s)" % str(index))
	if not (index is PackedInt32Array):
		return
	var idx: PackedInt32Array = index
	t.check_eq(idx.size(), MaterialBuilder.MAX_LAYERS, "sized like the shader's fixed array")
	for i in 3:
		t.check_eq(idx[i], i, "layer %d samples slice %d" % [i, i])
	for i in range(3, idx.size()):
		t.check_eq(idx[i], 0, "unused slots stay 0 at %d" % i)
	# The premise of the documented bug: layer 0's slice really is a white fill, so binding every
	# layer to slice 0 renders white wherever the tint does not save it.
	var albedo := _texture_array(mat, "albedo_textures")
	t.check_eq(albedo.get_layers(), 3, "one slice per layer")
	var builder := MaterialBuilder.new()
	var white: Image = builder._image_for(naked.albedo_texture, Vector2i(4, 4), Color.WHITE, true)
	t.check_eq(white.get_pixel(0, 0), Color.WHITE, "a layer without an albedo texture gets a white slice")
	var layer_red: Image = builder._image_for(red.albedo_texture, Vector2i(4, 4), Color.WHITE, true)
	t.check(layer_red.get_pixel(0, 0) != white.get_pixel(0, 0),
		"the textured slice differs from the white fallback, so a wrong index is visible")
	# Reading slices back is not possible headless (Texture2DArray.get_layer_data() is null with
	# the dummy renderer), so the content side of the mapping is asserted through the image the
	# builder converts - that is the exact Image handed to create_from_images().

## A Texture2DArray has one size for all slices and it is decided per map, not per layer: a map
## some layer provides is full size for every slice, a map nobody provides is a 4x4 constant.
func test_array_size_is_decided_per_map_not_per_layer() -> void:
	var naked := _layer("naked")          # no map at all, yet it gets full-size slices of the maps below
	var albedo_only := _layer("albedo_only")
	albedo_only.albedo_texture = _tex(64, Color(1, 0, 0, 1))
	var rough_only := _layer("rough_only")
	rough_only.roughness_texture = _tex(64, Color(0.5, 0.5, 0.5, 1))
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [naked, albedo_only, rough_only])
	build(gen)
	var mat := _material(gen)
	for param in ["albedo_textures", "roughness_textures"]:
		var provided := _texture_array(mat, param)
		t.check_eq(provided.get_width(), 64, "%s is full size (some layer provides it)" % param)
		t.check_eq(provided.get_height(), 64, "%s is square" % param)
		t.check_eq(provided.get_layers(), 3, "%s has a slice for every layer, textured or not" % param)
	for param in ["normal_textures", "metallic_textures", "ao_textures"]:
		var missing := _texture_array(mat, param)
		t.check_eq(missing.get_width(), MaterialBuilder.FLAT_ARRAY_SIZE, "%s falls back to 4x4" % param)
		t.check_eq(missing.get_height(), MaterialBuilder.FLAT_ARRAY_SIZE, "%s is a constant" % param)
		t.check_eq(missing.get_layers(), 3, "%s still carries one (filler) slice per layer" % param)

func test_stack_without_any_texture_uploads_constant_arrays() -> void:
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [_layer("a"), _layer("b"), _layer("c")])
	build(gen)
	var mat := _material(gen)
	t.check_eq(mat.get_shader_parameter("layer_count"), 3, "three layers still blend by tint")
	for param in ["albedo_textures", "normal_textures", "roughness_textures", "metallic_textures", "ao_textures"]:
		var array := _texture_array(mat, param)
		t.check(array != null, "%s bound" % param)
		if array == null:
			continue
		t.check_eq(array.get_width(), MaterialBuilder.FLAT_ARRAY_SIZE, "%s is a 4x4 constant" % param)
		t.check_eq(array.get_layers(), 3, "%s keeps one slice per layer" % param)

func test_zero_layers_upload_no_arrays_but_keep_the_material() -> void:
	var gen := make_generator(64, 64.0)
	build(gen)
	var mat := _material(gen)
	t.check(mat != null, "a terrain without layers still gets a material")
	t.check_eq(mat.get_shader_parameter("layer_count"), 0, "layer_count 0 selects the shader's empty path")
	t.check_eq(mat.get_shader_parameter("albedo_textures"), null, "no layer arrays are uploaded")
	t.check_eq(mat.get_shader_parameter("layer_texture_index"), null, "no index upload either")
	# The planes contract is independent of the palette: the material still binds it.
	t.check(mat.get_shader_parameter("terrainy_weight_planes") is Texture2DArray, "weight planes bound")
	t.check_eq(gen.get_palette().size(), 0, "empty palette")

## MAX_LAYERS is 32 (the shader's fixed array size); a 33rd layer is silently outside the
## material even though it stays in the palette.
func test_layer_count_is_capped_at_max_layers() -> void:
	var full: Array = []
	for i in MaterialBuilder.MAX_LAYERS:
		var l := _layer("L%d" % i)
		l.height_min = float(i) * 10.0
		l.height_max = float(i) * 10.0 + 5.0
		l.height_falloff = 0.0
		full.append(l)
	var gen := make_generator(64, 64.0)
	_set_layers(gen, full)
	build(gen)
	var mat := _material(gen)
	t.check_eq(mat.get_shader_parameter("layer_count"), MaterialBuilder.MAX_LAYERS, "32 layers uploaded")
	var index: PackedInt32Array = mat.get_shader_parameter("layer_texture_index")
	t.check_eq(index.size(), MaterialBuilder.MAX_LAYERS, "index array sized to the shader limit")
	var albedo := _texture_array(mat, "albedo_textures")
	t.check_eq(albedo.get_layers(), MaterialBuilder.MAX_LAYERS, "one slice per uploaded layer")
	var over: Array = full.duplicate()
	over.append(_layer("overflow"))
	var gen2 := make_generator(64, 64.0)
	_set_layers(gen2, over)
	build(gen2)
	var mat2 := _material(gen2)
	t.check_eq(gen2.get_palette().size(), 33, "the palette keeps all 33 layers")
	t.check_eq(mat2.get_shader_parameter("layer_count"), MaterialBuilder.MAX_LAYERS, "but only 32 reach the shader")
	t.check_eq(_texture_array(mat2, "albedo_textures").get_layers(), MaterialBuilder.MAX_LAYERS, "and 32 slices")

## A 1x1 texture is promoted to MIN_ARRAY_SIZE; a non-square one is squared up to the next
## power of two below its largest side.
func test_small_and_non_square_textures_get_a_legal_array_size() -> void:
	var tiny := _layer("tiny")
	tiny.albedo_texture = _tex(1, Color(1, 1, 1, 1))
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [tiny])
	build(gen)
	t.check_eq(_texture_array(_material(gen), "albedo_textures").get_width(), MaterialBuilder.MIN_ARRAY_SIZE,
		"1x1 texture is promoted to the minimum array size")
	var wide_image := Image.create(100, 20, false, Image.FORMAT_RGBA8)
	wide_image.fill(Color(1, 1, 1, 1))
	var wide := _layer("wide")
	wide.albedo_texture = ImageTexture.create_from_image(wide_image)
	var gen2 := make_generator(64, 64.0)
	_set_layers(gen2, [wide])
	build(gen2)
	var array := _texture_array(_material(gen2), "albedo_textures")
	t.check_eq(array.get_width(), 64, "100 px largest side rounds down to 64")
	t.check_eq(array.get_height(), array.get_width(), "the array is square")

## `texture_array_size` may only shrink the upload, never enlarge it past the source textures.
func test_texture_array_size_caps_the_uploaded_arrays() -> void:
	var big := _layer("big")
	big.albedo_texture = _tex(64, Color(1, 1, 1, 1))
	var capped := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_array_size = 32)
	_set_layers(capped, [big])
	build(capped)
	t.check_eq(_texture_array(_material(capped), "albedo_textures").get_width(), 32,
		"texture_array_size 32 caps a 64 px texture")
	var roomy := make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_array_size = 512)
	_set_layers(roomy, [big])
	build(roomy)
	t.check_eq(_texture_array(_material(roomy), "albedo_textures").get_width(), 64,
		"a larger texture_array_size does not upscale the source")

## Editing a layer after the build re-uploads: the palette signature covers textures, UVs and
## every blend parameter, so a new albedo texture turns the 4x4 constant into a real slice.
func test_layer_edit_after_build_reuploads_the_arrays() -> void:
	var l := _layer("late")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [l])
	build(gen)
	t.check_eq(_texture_array(_material(gen), "albedo_textures").get_width(), MaterialBuilder.FLAT_ARRAY_SIZE,
		"starts as the constant map")
	l.albedo_texture = _tex(64, Color(1, 0, 0, 1))
	gen.rebuild_now()
	t.check_eq(_texture_array(_material(gen), "albedo_textures").get_width(), 64,
		"a new texture rebuilds the array")
	l.uv_scale = Vector2(64.0, 32.0)
	l.uv_offset = Vector2(0.5, 0.25)
	gen.rebuild_now()
	t.check_eq(_vec4(_material(gen), "layer_uv_params", 0), Vector4(64.0, 32.0, 0.5, 0.25),
		"uv_scale / uv_offset are re-uploaded")

## `uv_scale` is metres per texture tile: the shader divides the world XZ by it
## (`uv = position.xz / max(uv_scale, 0.001) + uv_offset`), which is a repeat count's inverse.
## The upload is a headless fact; the metres-per-tile reading is a shader-stage fact.
func test_uv_scale_is_metres_per_tile_not_a_repeat_count() -> void:
	var l := _layer("uv")
	l.uv_scale = Vector2(8.0, 16.0)
	l.uv_offset = Vector2(0.25, 0.75)
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [l])
	build(gen)
	t.check_eq(_vec4(_material(gen), "layer_uv_params", 0), Vector4(8.0, 16.0, 0.25, 0.75),
		"uv_scale and uv_offset reach the shader verbatim")
	var huge := _layer("huge")
	huge.uv_scale = Vector2(1.0e6, 1.0e6)
	var gen2 := make_generator(64, 64.0)
	_set_layers(gen2, [huge])
	build(gen2)
	t.check_eq(_vec4(_material(gen2), "layer_uv_params", 0).x, 1.0e6, "an extreme uv_scale is uploaded unchanged")
	# The division lives in the shader; assert the expression so a future edit that turns the
	# scale into a multiplier is visible here instead of only on screen.
	var source := FileAccess.get_file_as_string(MaterialBuilder.SHADER_PATH)
	var divisions := source.count("position.xz / max(uv_scale, vec2(0.001))")
	t.check_eq(divisions, 2, "albedo and normal samplers map world metres to tiles by dividing by uv_scale")

# --- TerrainyTextureLayer: height and slope bands ------------------------------------------

## Height bands are world Y of the composed surface, not a 0..1 range: the same two layers
## split a raised field (y = 10) and the flat surround (y = 0) by their Y bands.
func test_height_bands_are_world_y_of_the_composed_surface() -> void:
	var low := _layer("low")
	low.height_min = -1000.0
	low.height_max = 5.0
	low.height_falloff = 0.0
	var band := _layer("band")
	band.height_min = 9.0
	band.height_max = 11.0
	band.height_falloff = 0.0
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [low, band])
	var f := _field([], 10.0, Vector2(20, 20))
	build(gen, [f])
	t.check_almost_eq(_world_y(gen, 0, 0), 10.0, "the field raises the surface to y = 10", 0.01)
	t.check_almost_eq(_world_y(gen, -28, -28), 0.0, "the surround stays at y = 0", 0.01)
	var raised := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(raised[1], 1.0, "the y = 9..11 band owns the raised surface", 0.01)
	t.check_almost_eq(raised[0], 0.0, "and the y <= 5 layer is gone there", 0.01)
	var flat := gen.get_texture_blend_at(Vector3(-28, 0, -28))
	t.check_almost_eq(flat[0], 1.0, "the flat surface is the low layer", 0.01)
	t.check_almost_eq(flat[1], 0.0, "the band layer is absent at y = 0", 0.01)

## A height_max above the terrain maximum keeps its layer at weight 1 everywhere; a band entirely
## outside the range drops to 0 with no contribution left.
func test_height_max_above_the_maximum_wins_everywhere() -> void:
	var always := _layer("always")            # default band -1000..1000 covers the whole terrain
	var nowhere := _layer("nowhere")
	nowhere.height_min = 500.0
	nowhere.height_max = 600.0
	nowhere.height_falloff = 0.0
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [always, nowhere])
	var f := _field([], 10.0, Vector2(20, 20))
	build(gen, [f])
	for point in [Vector3(0, 0, 0), Vector3(-28, 0, -28)]:
		var blend := gen.get_texture_blend_at(point)
		t.check_almost_eq(blend[0], 1.0, "the wide layer wins at %s" % str(point), 0.01)
		t.check_almost_eq(blend[1], 0.0, "the out-of-range band stays 0 at %s" % str(point), 0.01)

## With no contributing layer at all, the documented fallback is the first layer of the terrain
## itself (never a contribution-owned one) - here layer 0 renders, layer 1 is off.
func test_no_contributing_layer_falls_back_to_the_first_terrain_layer() -> void:
	var base := _layer("base")
	base.height_min = 100.0
	base.height_max = 200.0
	base.height_falloff = 0.0
	var other := _layer("other")
	other.height_min = 300.0
	other.height_max = 400.0
	other.height_falloff = 0.0
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [base, other])
	build(gen)
	var blend := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(blend[0], 1.0, "layer 0 is the fallback when nothing contributes", 0.01)
	t.check_almost_eq(blend[1], 0.0, "no band covers y = 0", 0.01)

## The same rule one level down: the mirror picks the first *non-owned* palette layer, so a
## contribution-owned layer at index 0 must not become the base surface.
func test_fallback_skips_a_contribution_owned_layer() -> void:
	var owned := _layer("owned")
	owned.height_min = 100.0
	owned.height_max = 200.0
	owned.height_falloff = 0.0
	var base := _layer("base")
	base.height_min = 100.0
	base.height_max = 200.0
	base.height_falloff = 0.0
	# Palette shape the plan builder produces for a generated terrain, but with the owned layer
	# first: capture_palette is the documented palette contract the API mirrors.
	var palette := MaterialBuilder.capture_palette([owned, base], [0], 0.0)
	var w := MaterialBuilder.blend_weights(palette, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(w[1], 1.0, "the fallback is the first non-owned layer", 0.001)
	t.check_almost_eq(w[0], 0.0, "the owned layer stays empty without a claim", 0.001)
	# End-to-end the owned layers are appended after the declared ones, so this shape is only
	# reachable through the palette contract; the generated case is pinned below.
	var g := make_generator(64, 64.0)
	_set_layers(g, [base])
	build(g, [_field([_contrib(owned)], 0.0, Vector2(20, 20))])
	t.check_eq(g.get_palette().size(), 2, "the contributed layer is appended after the declared one")
	t.check_eq(_vec4(_material(g), "layer_extra_flags", 1).w, 1.0, "and is flagged contribution-owned in the shader")

## height_falloff 0 is a hard cutoff, a positive falloff ramps: the soft band must be between the
## hard answers on both sides.
func test_height_falloff_zero_is_a_hard_cutoff_and_positive_ramps() -> void:
	var hard := _layer("hard")
	hard.height_min = 10.0
	hard.height_max = 20.0
	hard.height_falloff = 0.0
	var palette := MaterialBuilder.capture_palette([hard], [], 0.0)
	t.check_almost_eq(MaterialBuilder.layer_weight(palette[0], 9.0, 0.0, 0.0), 0.0, "just below the band: 0", 0.001)
	t.check_almost_eq(MaterialBuilder.layer_weight(palette[0], 15.0, 0.0, 0.0), 1.0, "inside the band: 1", 0.001)
	t.check_almost_eq(MaterialBuilder.layer_weight(palette[0], 21.0, 0.0, 0.0), 0.0, "just above the band: 0", 0.001)
	var soft := _layer("soft")
	soft.height_min = 10.0
	soft.height_max = 20.0
	soft.height_falloff = 4.0
	var soft_palette := MaterialBuilder.capture_palette([soft], [], 0.0)
	var below := MaterialBuilder.layer_weight(soft_palette[0], 9.0, 0.0, 0.0)
	var above := MaterialBuilder.layer_weight(soft_palette[0], 21.0, 0.0, 0.0)
	t.check_in_range(below, 0.05, 0.95, "one metre below the band the ramp is partial")
	t.check_in_range(above, 0.05, 0.95, "one metre above the band the ramp is partial too")
	t.check_almost_eq(MaterialBuilder.layer_weight(soft_palette[0], 8.0, 0.0, 0.0), 0.5,
		"halfway through the 4 m falloff the weight is 0.5", 0.02)
	# The setter clamps a negative falloff to 0, i.e. back to the hard cutoff.
	var clamped := _layer("clamped")
	clamped.height_falloff = -3.0
	t.check_almost_eq(clamped.height_falloff, 0.0, "a negative height_falloff is clamped to 0", 0.001)

## Each of the five maps becomes full size on its own: providing normal + metallic + AO (and no
## albedo) must not drag the albedo array up, and the per-layer texture flags have to say which
## sampler the shader may read. Normal maps are uploaded raw - linearising them (the sRGB path the
## albedo uses) is the documented "lighting silently flattens" bug.
func test_each_map_becomes_full_size_on_its_own_texture() -> void:
	var bare := _layer("bare")
	var mapped := _layer("mapped")
	mapped.normal_texture = _tex(64, Color(0.5, 0.5, 1.0, 1.0))
	mapped.metallic_texture = _tex(64, Color(1, 1, 1, 1))
	mapped.ao_texture = _tex(64, Color(0.5, 0.5, 0.5, 1))
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [bare, mapped])
	build(gen)
	var mat := _material(gen)
	t.check_eq(_texture_array(mat, "normal_textures").get_width(), 64, "normal map makes its array full size")
	t.check_eq(_texture_array(mat, "metallic_textures").get_width(), 64, "metallic map too")
	t.check_eq(_texture_array(mat, "ao_textures").get_width(), 64, "and AO")
	t.check_eq(_texture_array(mat, "albedo_textures").get_width(), MaterialBuilder.FLAT_ARRAY_SIZE,
		"while albedo stays a 4x4 constant")
	t.check_eq(_texture_array(mat, "roughness_textures").get_width(), MaterialBuilder.FLAT_ARRAY_SIZE,
		"and roughness stays one as well")
	t.check_eq(_vec4(mat, "layer_texture_flags", 1), Vector4(0.0, 1.0, 0.0, 1.0),
		"has_normal / has_metallic set, has_albedo / has_roughness clear")
	t.check_eq(_vec4(mat, "layer_texture_flags", 0), Vector4.ZERO, "the bare layer flags nothing")
	t.check_almost_eq(_vec4(mat, "layer_extra_flags", 1).x, 1.0, "has_ao travels in layer_extra_flags", 0.001)
	var builder := MaterialBuilder.new()
	var flat_normal: Image = builder._image_for(null, Vector2i(4, 4), Color(0.5, 0.5, 1.0))
	t.check_almost_eq(flat_normal.get_pixel(0, 0).r, 0.5, "flat normal filler R", 0.01)
	t.check_almost_eq(flat_normal.get_pixel(0, 0).g, 0.5, "flat normal filler G", 0.01)
	t.check_almost_eq(flat_normal.get_pixel(0, 0).b, 1.0, "flat normal filler B keeps the map decoded to +Y", 0.01)
	var raw_normal: Image = builder._image_for(mapped.normal_texture, Vector2i(4, 4), Color(0.5, 0.5, 1.0))
	t.check_almost_eq(raw_normal.get_pixel(0, 0).r, 0.498, "the normal map is uploaded without sRGB conversion", 0.01)

## The three PBR constants ride in one vec4 per layer ([roughness, metallic, ao_strength, unused]).
func test_pbr_constants_are_uploaded_per_layer() -> void:
	var metal := _layer("metal")
	metal.roughness = 0.25
	metal.metallic = 0.75
	metal.ao_strength = 0.5
	var plain := _layer("plain")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [metal, plain])
	build(gen)
	var pbr := _vec4(_material(gen), "layer_pbr_params", 0)
	t.check_almost_eq(pbr.x, 0.25, "roughness", 0.001)
	t.check_almost_eq(pbr.y, 0.75, "metallic", 0.001)
	t.check_almost_eq(pbr.z, 0.5, "ao_strength", 0.001)
	t.check_eq(_vec4(_material(gen), "layer_pbr_params", 1), Vector4(1.0, 0.0, 1.0, 0.0),
		"the next layer keeps its own defaults")

## Slope bands are world slope in degrees. A 45-degree-ish ramp terrain puts a slope_min 50 layer
## at 0 and a slope_max 20 layer at 0, while a neutral layer keeps the surface.
func test_slope_bands_gate_layers_by_world_slope() -> void:
	var neutral := _layer("neutral")
	var steep := _layer("steep")
	steep.slope_min = 50.0
	steep.slope_falloff = 0.0
	var gentle := _layer("gentle")
	gentle.slope_max = 20.0
	gentle.slope_falloff = 0.0
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [neutral, steep, gentle])
	build(gen, [_global_heightmap(64.0)])
	var slope := _slope_deg(gen, 0, 0)
	t.check_in_range(slope, 30.0, 40.0, "the ramp terrain is a ~35 degree slope (%s)" % str(slope))
	var blend := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(blend[1], 0.0, "slope_min 50 rejects a 35 degree surface", 0.01)
	t.check_almost_eq(blend[2], 0.0, "slope_max 20 rejects it as well", 0.01)
	t.check_almost_eq(blend[0], 1.0, "the neutral layer keeps the surface", 0.01)
	# Steeper terrain: 54.7 degrees flips the slope_min layer on.
	var steep_gen := make_generator(64, 64.0)
	_set_layers(steep_gen, [neutral, steep])
	build(steep_gen, [_global_heightmap(128.0)])
	var steep_slope := _slope_deg(steep_gen, 0, 0)
	t.check_in_range(steep_slope, 50.0, 60.0, "the steeper ramp is ~55 degrees (%s)" % str(steep_slope))
	var steep_blend := steep_gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(steep_blend[1], 0.5, "slope_min 50 accepts it (normalised with the neutral layer)", 0.01)

## The same soft/hard rule for slope_falloff (degrees): a layer whose slope_min sits just above the
## terrain's slope is partially weighted with a falloff and fully rejected without one.
func test_slope_falloff_softens_the_slope_band() -> void:
	var hard := _layer("hard")
	hard.slope_min = 30.0
	hard.slope_falloff = 0.0
	var soft := _layer("soft")
	soft.slope_min = 30.0
	soft.slope_falloff = 10.0
	var hard_palette := MaterialBuilder.capture_palette([hard], [], 0.0)
	var soft_palette := MaterialBuilder.capture_palette([soft], [], 0.0)
	var slope := deg_to_rad(25.0)
	t.check_almost_eq(MaterialBuilder.layer_weight(hard_palette[0], 0.0, slope, 0.0), 0.0,
		"hard slope band: 25 degrees is out", 0.001)
	var ramped := MaterialBuilder.layer_weight(soft_palette[0], 0.0, slope, 0.0)
	t.check_in_range(ramped, 0.1, 0.9, "soft slope band: 5 degrees into a 10 degree falloff is partial")
	t.check_almost_eq(ramped, 0.5, "the smoothstep midpoint at half the falloff", 0.02)
	t.check_almost_eq(MaterialBuilder.layer_weight(soft_palette[0], 0.0, deg_to_rad(35.0), 0.0), 1.0,
		"past slope_min the soft band is fully open", 0.001)

## height and slope bands are ANDed, not ranked: a layer inside its height band but outside its
## slope band is still off, and vice versa.
func test_height_and_slope_bands_both_have_to_match() -> void:
	var neutral := _layer("neutral")
	var sloped := _layer("sloped")
	sloped.slope_min = 50.0
	sloped.slope_falloff = 0.0
	var wrong_height := _layer("wrong_height")
	wrong_height.height_min = 500.0
	wrong_height.height_max = 600.0
	wrong_height.height_falloff = 0.0
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [neutral, sloped, wrong_height])
	build(gen, [_global_heightmap(64.0)])
	var y := _world_y(gen, 0, 0)
	var slope := _slope_deg(gen, 0, 0)
	# The height band of all three layers covers y, so only the slope decides for layer 1.
	t.check_in_range(y, 20.0, 45.0, "the ramp's mid height is inside every height band (%s)" % str(y))
	t.check_in_range(slope, 30.0, 40.0, "and the slope is below the 50 degree band (%s)" % str(slope))
	var blend := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(blend[1], 0.0, "height band matched, slope band did not: weight 0", 0.01)
	t.check_almost_eq(blend[2], 0.0, "height band missed even though the slope would pass: weight 0", 0.01)

# --- TerrainyTextureLayer: strength, blend mode, tint --------------------------------------

## `layer_strength` scales the layer weight before the Normal-mode normalisation; `blend_mode`
## decides whether a layer takes part in that normalisation (Normal) or keeps its raw weight
## (Add / Multiply).
func test_layer_strength_scales_and_blend_mode_decides_normalization() -> void:
	var a := _layer("a")
	var b := _layer("b")
	var balanced := MaterialBuilder.capture_palette([a, b], [], 0.0)
	var w := MaterialBuilder.blend_weights(balanced, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(w[0], 0.5, "two equal Normal layers split the surface", 0.001)
	t.check_almost_eq(w[1], 0.5, "and sum to one", 0.001)
	b.layer_strength = 0.5
	var skewed := MaterialBuilder.capture_palette([a, b], [], 0.0)
	w = MaterialBuilder.blend_weights(skewed, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(w[0], 2.0 / 3.0, "strength 0.5 halves the weight before normalising", 0.002)
	t.check_almost_eq(w[1], 1.0 / 3.0, "the normalised pair still sums to one", 0.002)
	# An Add layer keeps its raw weight and is accumulated on top of the normalised base.
	var add := _layer("add")
	add.blend_mode = 1
	add.layer_strength = 0.25
	var mixed := MaterialBuilder.capture_palette([_layer("base"), add], [], 0.0)
	w = MaterialBuilder.blend_weights(mixed, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(w[0], 1.0, "the Normal layer normalises to 1", 0.001)
	t.check_almost_eq(w[1], 0.25, "the Add layer contributes its raw 0.25 on top", 0.001)
	# Multiply mode is a modulation of the blended result; the weight set skips its normalisation.
	var mul := _layer("mul")
	mul.blend_mode = 2
	var mul_palette := MaterialBuilder.capture_palette([_layer("base"), mul], [], 0.0)
	w = MaterialBuilder.blend_weights(mul_palette, 0.0, 0.0, PackedFloat32Array(), PackedFloat32Array(), PackedFloat32Array())
	t.check_almost_eq(w[0], 1.0, "only the Normal layer is normalised", 0.001)
	t.check_almost_eq(w[1], 1.0, "the Multiply layer keeps its raw weight for mix()", 0.001)
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [_layer("normal"), mul])
	build(gen)
	t.check_eq(int(_vec4(_material(gen), "layer_blend_params", 1).w), 2, "blend_mode reaches the shader as an int")
	t.check_almost_eq(_vec4(_material(gen), "layer_blend_params", 1).x, 1.0, "next to its layer_strength", 0.001)
	t.skip("KNOWN GAP: Add/Multiply-only stacks - the CPU mirror's no-Normal fallback seeds the first non-owned layer (material_builder.gd:99-105) while the shader seeds the first contributing one (terrain2_material.gdshader:340-358); they disagree when layer 0's band excludes the fragment. A windowed render would decide the visible result.")

## `albedo_color` is a tint multiplied onto the texture in the shader, not baked into the slice:
## the uploaded albedo image stays the texture's own pixels and the linear tint travels in
## `layer_color_normal`. Without a texture the slice is filled with that linear tint instead.
func test_albedo_tint_is_a_separate_linear_uniform() -> void:
	var builder := MaterialBuilder.new()
	var red := _tex(8, Color(1, 0, 0, 1))
	var linear_green := Color(0, 1, 0).srgb_to_linear()
	var untinted: Image = builder._image_for(red, Vector2i(16, 16), linear_green, true)
	t.check_eq(untinted.get_pixel(0, 0), Color(1, 0, 0, 1), "the slice keeps the texture, untinted")
	var tinted_fill: Image = builder._image_for(null, Vector2i(4, 4), linear_green, true)
	t.check_eq(tinted_fill.get_pixel(0, 0).g, 1.0, "without a texture the slice is the tint itself")
	var gen := make_generator(64, 64.0)
	var l := _layer("tinted")
	l.albedo_texture = red
	l.albedo_color = Color(0, 1, 0)
	_set_layers(gen, [l])
	build(gen)
	var mat := _material(gen)
	var cn := _vec4(mat, "layer_color_normal", 0)
	t.check_almost_eq(cn.y, 1.0, "the tint is uploaded in linear space", 0.01)
	t.check_almost_eq(cn.x, 0.0, "red channel 0 stays 0", 0.001)
	t.check_eq(_vec4(mat, "layer_texture_flags", 0).x, 1.0, "has_albedo is set, so the shader multiplies tint x slice")
	# sRGB conversion of the texture itself (0.5 sRGB -> ~0.212 linear, raw upload -> 0.498).
	var half := _tex(4, Color(0.5, 0.5, 0.5, 1))
	var linear: Image = builder._image_for(half, Vector2i(4, 4), Color.WHITE, true)
	var raw: Image = builder._image_for(half, Vector2i(4, 4), Color.WHITE, false)
	t.check_almost_eq(linear.get_pixel(0, 0).r, 0.212, "albedo textures are uploaded linearised", 0.01)
	t.check_almost_eq(raw.get_pixel(0, 0).r, 0.498, "the un-converted path keeps the sRGB value", 0.01)
	t.check(linear.get_pixel(0, 0).r < raw.get_pixel(0, 0).r, "linearisation darkens a mid grey")

# --- TerrainySurfaceContribution ----------------------------------------------------------

## A REPLACE contribution claims the palette layer wherever the owning field acts, and the layer
## is appended to the palette as contribution-owned.
func test_contribution_claim_follows_the_field_weight() -> void:
	var grass := _layer("grass")
	var gravel := _layer("gravel")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [_field([_contrib(gravel)])])
	t.check_eq(gen.get_palette().size(), 2, "the contribution-owned layer is appended to the palette")
	var mat := _material(gen)
	t.check_eq(mat.get_shader_parameter("layer_count"), 2, "and reaches the shader")
	t.check_almost_eq(_vec4(mat, "layer_extra_flags", 1).w, 1.0, "flagged contribution-owned", 0.001)
	t.check_almost_eq(_vec4(mat, "layer_extra_flags", 0).w, 0.0, "the declared layer is not", 0.001)
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "full claim inside the field", 0.01)
	t.check_almost_eq(_claim(gen, 1, 40, 40), 0.0, "no claim outside it", 0.01)
	var inside := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(inside[1], 1.0, "the claim takes the surface over inside", 0.01)
	var outside := gen.get_texture_blend_at(Vector3(40, 0, 40))
	t.check_almost_eq(outside[0], 1.0, "the declared layer keeps it outside", 0.01)

func test_contribution_strength_scales_the_claim() -> void:
	var grass := _layer("grass")
	var sand := _layer("sand")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, sand])
	build(gen, [_field([_contrib(sand, 0, 0.5)])])
	t.check_almost_eq(_claim(gen, 1, 0, 0), 0.5, "strength 0.5 halves the claim plane", 0.01)
	t.check_almost_eq(_claim(gen, 1, 40, 40), 0.0, "still nothing outside", 0.01)
	# A claim keeps its own share and takes the claimed share away from every other layer
	# (material_builder.blend_weights: `w * (1 - t) + c * (t / claim_total)`), so a 0.5 claim on a
	# layer that already held half the surface ends at 0.25 retained + 0.5 claimed.
	var blend := gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(blend[0], 0.25, "the base layer keeps the unclaimed quarter", 0.02)
	t.check_almost_eq(blend[1], 0.75, "the claimed layer keeps its share and takes the claim", 0.02)
	t.check_almost_eq(float(blend[0]) + float(blend[1]), 1.0, "the weights still sum to one", 0.02)

## ADD and SUPPRESS never touch the weight planes: they write the RG8 modulation planes
## (R = add, G = suppress), which the shader applies as `(w + add) * (1 - suppress)`.
func test_contribution_modes_add_and_suppress_write_the_modulation_planes() -> void:
	var grass := _layer("grass")
	var sand := _layer("sand")
	var add_gen := make_generator(64, 64.0)
	_set_layers(add_gen, [grass, sand])
	build(add_gen, [_field([_contrib(sand, 1, 1.0)])])
	var planes := add_gen.get_weight_planes()
	t.check(planes["has_modulation"], "ADD turns has_modulation on")
	t.check(not planes["has_claims"], "ADD writes no claims")
	t.check_almost_eq(_claim(add_gen, 1, 0, 0), 0.0, "claim plane stays empty", 0.01)
	var added := _modulation(add_gen, 1, 0, 0)
	t.check_almost_eq(added.r, 1.0, "R carries the add", 0.01)
	t.check_almost_eq(added.g, 0.0, "G stays 0", 0.01)
	var add_blend := add_gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(add_blend[1], 2.0 / 3.0, "the added weight doubles the layer before normalising", 0.01)
	t.check_almost_eq(add_blend[0], 1.0 / 3.0, "the base layer keeps the rest", 0.01)
	var sup_gen := make_generator(64, 64.0)
	_set_layers(sup_gen, [grass, sand])
	build(sup_gen, [_field([_contrib(sand, 2, 1.0)])])
	var suppressed := _modulation(sup_gen, 1, 0, 0)
	t.check_almost_eq(suppressed.r, 0.0, "SUPPRESS leaves R at 0", 0.01)
	t.check_almost_eq(suppressed.g, 1.0, "and writes G", 0.01)
	var sup_blend := sup_gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(sup_blend[1], 0.0, "a full suppress removes the layer", 0.01)
	t.check_almost_eq(sup_blend[0], 1.0, "the base layer takes over", 0.01)
	var outside := sup_gen.get_texture_blend_at(Vector3(40, 0, 40))
	t.check_almost_eq(outside[1], 0.5, "outside the field the modulation is 0 and both layers split", 0.01)

## `respect_layer_gate` scales the claim by the target layer's own height band; without it the
## contribution claims regardless of the band.
func test_contribution_respect_layer_gate_uses_the_layer_band() -> void:
	var grass := _layer("grass")
	var high := _layer("high")
	high.height_min = 500.0
	high.height_max = 600.0
	high.height_falloff = 0.0
	var gated := make_generator(64, 64.0)
	_set_layers(gated, [grass])
	build(gated, [_field([_contrib(high, 0, 1.0, true)])])
	t.check_eq(gated.get_palette().size(), 2, "the gated layer is still in the palette")
	t.check_almost_eq(_claim(gated, 1, 0, 0), 0.0, "the gate closes: the band is outside the terrain", 0.01)
	var ungated := make_generator(64, 64.0)
	_set_layers(ungated, [grass])
	build(ungated, [_field([_contrib(high, 0, 1.0, false)])])
	t.check_almost_eq(_claim(ungated, 1, 0, 0), 1.0, "without the gate the claim ignores the band", 0.01)

## `enabled = false` and a null `texture_layer` both drop the contribution: no palette append, no
## claim plane, `has_claims` stays false.
func test_disabled_and_null_contributions_are_inert() -> void:
	var grass := _layer("grass")
	var sand := _layer("sand")
	var off := _contrib(sand)
	off.enabled = false
	var empty := TerrainySurfaceContribution.new()
	t.check(not off.is_active(), "a disabled contribution is inactive")
	t.check(not empty.is_active(), "a contribution without a layer is inactive")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass])
	build(gen, [_field([off, empty])])
	t.check_eq(gen.get_palette().size(), 1, "neither contribution appends a layer")
	t.check(not gen.get_weight_planes()["has_claims"], "no claims are produced")
	t.check_eq((gen.get_weight_planes()["claims"] as Array).size(), 1, "still one plane per palette layer")
	# Flipping `enabled` back on after the build has to bring the claim back.
	off.enabled = true
	gen.rebuild_now()
	t.check_eq(gen.get_palette().size(), 2, "re-enabling appends the layer on the next rebuild")
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "and the claim appears", 0.01)

## Two contributions on the same layer share one palette slot, and their claims stack like
## repeated mixes - the plane saturates at 1 instead of adding up to 2.
func test_two_contributions_on_one_layer_saturate_the_claim() -> void:
	var grass := _layer("grass")
	var sand := _layer("sand")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, sand])
	build(gen, [_field([_contrib(sand, 0, 1.0), _contrib(sand, 0, 1.0)])])
	t.check_eq(gen.get_palette().size(), 2, "the layer is appended only once")
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "two full claims saturate at 1", 0.01)
	var half_gen := make_generator(64, 64.0)
	_set_layers(half_gen, [grass, sand])
	build(half_gen, [_field([_contrib(sand, 0, 0.5), _contrib(sand, 0, 0.5)])])
	t.check_almost_eq(_claim(half_gen, 1, 0, 0), 0.75, "two half claims stack as 1-(1-0.5)^2", 0.02)
	# Same claim rule as above: the target keeps its retained half of the remaining 0.25 and takes
	# the whole 0.75 claim, so it ends at 0.125 + 0.75.
	var blend := half_gen.get_texture_blend_at(Vector3(0, 0, 0))
	t.check_almost_eq(blend[1], 0.875, "the API applies the stacked claim to the blend weights", 0.02)
	t.check_almost_eq(blend[0], 0.125, "the base layer keeps what was left", 0.02)

## A contribution that targets a layer already in `texture_layers` must not duplicate it, and the
## layer keeps its procedural blend (it is not contribution-owned).
func test_contribution_to_a_declared_layer_keeps_it_non_owned() -> void:
	var grass := _layer("grass")
	var rock := _layer("rock")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [grass, rock])
	build(gen, [_field([_contrib(rock)])])
	t.check_eq(gen.get_palette().size(), 2, "no duplicate palette entry")
	t.check_almost_eq(_vec4(_material(gen), "layer_extra_flags", 1).w, 0.0, "the declared layer is not owned", 0.001)
	t.check_almost_eq(_claim(gen, 1, 0, 0), 1.0, "the claim still lands on its plane", 0.01)
	t.check_almost_eq(_claim(gen, 1, 40, 40), 0.0, "and not outside the field", 0.01)

## `layer_name` is a display label, not an identity: two layers may share a name and paint still
## targets the integer palette index.
func test_layer_name_is_a_label_not_an_identity() -> void:
	var first := _layer("same")
	var second := _layer("same")
	var gen := make_generator(64, 64.0)
	_set_layers(gen, [first, second])
	var paint := TerrainPaintLayer.new()
	paint.kind = TerrainPaintLayer.PaintKind.TEXTURE
	paint.texture_layer_index = 1
	gen.add_child(paint)
	build(gen)
	t.check_eq(gen.get_palette().size(), 2, "identical names stay two palette entries")
	t.check_eq((gen.get_weight_planes()["claims"] as Array).size(), 2, "and two weight planes")
	gen.paint_stamps(paint, [stamp(BrushStamp.StrokeOp.TEXTURE, Vector3(5, 0, 5), 4.0, 1.0)])
	t.check_almost_eq(_claim(gen, 1, 5, 5), 1.0, "paint addressed the second layer by index", 0.01)
	t.check_almost_eq(_claim(gen, 0, 5, 5), 0.0, "the identically named first layer is untouched", 0.01)

## The API surface for a terrain without any palette: no weights rather than a crash.
func test_no_palette_reports_no_blend_weights() -> void:
	var gen := make_generator(64, 64.0)
	build(gen)
	t.check_eq(gen.get_texture_blend_at(Vector3(0, 0, 0)), {}, "an empty palette reports an empty weight set")
	t.check(gen.get_palette().is_empty(), "palette is empty")
