extends "res://addons/terrainy/tests/framework/test_case.gd"

## Juniper Pass showcases the six landforms.

func test_juniper_pass_is_editable_and_the_road_and_river_follow_their_routes() -> void:
	var scene := load("res://addons/terrainy/demo/demo.tscn") as PackedScene
	t.check(scene != null, "Juniper Pass loads")
	if scene == null:
		return
	var world := scene.instantiate()
	var gen := world.get_node("Terrain") as TerrainGenerator
	var lake := world.get_node("Lake") as MeshInstance3D
	var kinds := {}
	for child in gen.get_children():
		if child is TerrainFieldNode:
			kinds[child.get_meta(TerrainyPresets.LANDFORM_META, "")] = true
			t.check(child.owner == world and child.scene_file_path.is_empty(), "editable local field")
	for kind in ["hill", "mountain", "island", "road", "river", "canyon"]:
		t.check(kinds.has(kind), "compact Inspector for " + kind)
	spawn(world)
	gen.rebuild_now()
	t.check(gen.is_ready(), "collision is ready")
	var palette := gen.get_palette()
	t.check_eq(palette.size(), 7, "six altitude/slope layers and the trail contribution")
	for layer in palette:
		for channel in ["albedo_texture", "normal_texture", "roughness_texture"]:
			var tex := layer.get(channel) as Texture2D
			t.check(tex != null and tex.get_size() == Vector2(512, 512),
				"%s has its 512 px %s" % [layer.layer_name, channel])
	t.check(gen.get_height_at(gen.get_node("Pine island").global_position) > lake.global_position.y,
		"the island rises above the lake")
	# A road's grade offset and a river's depth are both the field's profile height.
	for feature in ["Pass road", "Meltwater river"]:
		var field := gen.get_node(feature) as TerrainFieldNode
		var path := field.get_node("Route") as Path3D
		var ground := 0.0
		for i in 17:
			var point := path.to_global(path.curve.sample_baked(path.curve.get_baked_length() * i / 16.0))
			ground = gen.get_height_at(point)
			t.check_almost_eq(ground, point.y + field.profile_height, "%s follows its route at sample %d" % [feature, i], 0.15)
			if feature == "Pass road":
				t.check(ground > lake.global_position.y, "road stays dry")
		if feature == "Meltwater river":
			t.check(ground < lake.global_position.y, "the river ends in the lake")
