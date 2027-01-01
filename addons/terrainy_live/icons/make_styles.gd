extends SceneTree

## Renders styles.webp, the pictures in the Inspector's style grid, from real relief. Run it again when
## a style is added or looks different:
## [codeblock]
## godot --path . --rendering-method forward_plus --script res://addons/terrainy_live/icons/make_styles.gd
## [/codeblock]

const SIZE := Vector2i(160, 120)
const SHARPER := 4

func _initialize() -> void:
	_go.call_deferred()

func _go() -> void:
	var view := SubViewport.new()
	view.size = SIZE * SHARPER
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(view)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-30, 65, 0)
	sun.shadow_enabled = true
	view.add_child(sun)
	var sky := WorldEnvironment.new()
	sky.environment = Environment.new()
	sky.environment.background_mode = Environment.BG_COLOR
	sky.environment.background_color = Color(0.56, 0.66, 0.74)
	sky.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	sky.environment.ambient_light_color = Color(0.65, 0.75, 0.95)
	sky.environment.ambient_light_energy = 0.45
	view.add_child(sky)
	var camera := Camera3D.new()
	camera.fov = 30.0
	view.add_child(camera)
	camera.look_at_from_position(Vector3(0, 105, 150), Vector3(0, 0, 2))
	var terrain := Terrain.new()
	terrain.size = 192.0
	terrain.cell_size = 0.25
	terrain.collision_enabled = false
	view.add_child(terrain)
	# Coloured by height: at this size light alone does not tell a ridge from a furrow.
	for band: Array in [[-100.0, Color(0.16, 0.27, 0.27)], [-4.0, Color(0.3, 0.42, 0.25)], [0.5, Color(0.58, 0.52, 0.36)], [5.0, Color(0.9, 0.88, 0.82)]]:
		var surface := TerrainSurface.new()
		surface.material = TerrainMaterial.new()
		surface.material.tint = band[1]
		surface.height_from = band[0]
		surface.height_blend = 3.0
		terrain.add_child(surface)
	var relief := TerrainRoughen.new()
	relief.feature_size = 36.0
	relief.amount = 11.0
	relief.detail = 2
	relief.noise_seed = 3
	terrain.add_child(relief)
	var sheet := Image.create_empty(SIZE.x * TerrainRoughen.Style.size(), SIZE.y, false, Image.FORMAT_RGB8)
	for style: int in TerrainRoughen.Style.values():
		relief.style = style as TerrainRoughen.Style
		await process_frame
		while terrain.is_busy():
			await process_frame
		for i in 4:
			await process_frame
		var picture := view.get_texture().get_image()
		picture.convert(Image.FORMAT_RGB8)
		picture.resize(SIZE.x, SIZE.y, Image.INTERPOLATE_LANCZOS)
		sheet.blit_rect(picture, Rect2i(Vector2i.ZERO, SIZE), Vector2i(SIZE.x * style, 0))
	sheet.save_webp("res://addons/terrainy_live/icons/styles.webp", true, 0.9)
	quit()
