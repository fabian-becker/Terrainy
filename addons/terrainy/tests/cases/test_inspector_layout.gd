extends "res://addons/terrainy/tests/framework/test_case.gd"

## The generator inspector: a dozen everyday settings, the rest of the features behind "Show
## Advanced", and tuning knobs that are only reachable from a script.

## property name -> "Group" or "Group/Subgroup", in inspector order.
func _sections(obj: Object) -> Dictionary:
	var out := {}
	var group := ""
	var subgroup := ""
	for p in obj.get_property_list():
		var usage := int(p["usage"])
		if usage & PROPERTY_USAGE_GROUP:
			group = String(p["name"])
			subgroup = ""
		elif usage & PROPERTY_USAGE_SUBGROUP:
			subgroup = String(p["name"])
		elif usage & PROPERTY_USAGE_EDITOR:
			out[String(p["name"])] = group if subgroup.is_empty() else "%s/%s" % [group, subgroup]
	return out

func _usage(obj: Object, name: String) -> int:
	for p in obj.get_property_list():
		if String(p["name"]) == name:
			return int(p["usage"])
	return 0

const EVERYDAY := {
	"terrain_size": "Terrain", "cell_size": "Terrain", "base_height": "Terrain", "noise_seed": "Terrain",
	"quality": "Terrain", "texture_layers": "Texturing", "custom_material": "Texturing",
	"collision_quality": "Collision", "collision_layer": "Collision", "collision_mask": "Collision",
	"navigation_enabled": "Navigation", "show_advanced": "Advanced",
}

## The generator's own properties among [method _sections].
func _own_sections(gen: TerrainGenerator) -> Dictionary:
	var own := {}
	for p in (gen.get_script() as Script).get_script_property_list():
		own[String(p["name"])] = true
	var out := {}
	var sections := _sections(gen)
	for name in sections:
		if own.has(name):
			out[name] = sections[name]
	return out

func test_a_new_generator_shows_the_everyday_settings_only() -> void:
	var gen := TerrainGenerator.new()
	t.check_eq(_own_sections(gen), EVERYDAY, "twelve rows")
	gen.show_advanced = true
	var shown := _own_sections(gen)
	for name in TerrainGenerator.ADVANCED_SETTINGS:
		t.check_eq(shown.get(name), "Advanced", "%s shows with Show Advanced" % name)
	t.check_eq(shown.size(), EVERYDAY.size() + TerrainGenerator.ADVANCED_SETTINGS.size(), "and nothing else")
	gen.navigation_enabled = false
	t.check(not _own_sections(gen).has("navigation_range"), "no navigation tuning without navigation")
	gen.free()

func test_hidden_settings_are_saved_and_changed_ones_stay_visible() -> void:
	var gen := TerrainGenerator.new()
	for name in TerrainGenerator.ADVANCED_SETTINGS + ["paint_bundle", "paint_section"]:
		t.check(_usage(gen, name) & PROPERTY_USAGE_STORAGE, "%s is saved" % name)
	t.check(not (_usage(gen, "show_advanced") & PROPERTY_USAGE_STORAGE), "the switch itself is not")
	gen.view_distance = 500.0
	t.check_eq(_own_sections(gen).get("view_distance"), "Advanced", "a changed setting never hides")
	gen.free()

func test_quality_sets_the_detail_and_balanced_is_the_default() -> void:
	var gen := TerrainGenerator.new()
	var levels := TerrainGenerator.QUALITY_SETTINGS
	for key in levels[gen.quality]:
		t.check_eq(gen.get(key), levels[TerrainGenerator.Quality.BALANCED][key], "%s starts at Balanced" % key)
	for level in levels:
		gen.quality = level
		for key in levels[level]:
			t.check_eq(gen.get(key), levels[level][key], "%s follows quality %d" % [key, level])
	gen.free()

func test_terrain_resolution_is_read_only_while_it_is_derived() -> void:
	var gen := make_generator()
	spawn(gen)
	gen.preserve_cell_size = true  # the fixture turns it off; on is the shipped default
	t.check(_usage(gen, "terrain_resolution") & PROPERTY_USAGE_READ_ONLY, "derived from size / cell size")
	t.check(_usage(gen, "terrain_resolution") & PROPERTY_USAGE_STORAGE, "and still saved")
	gen.preserve_cell_size = false
	t.check(not (_usage(gen, "terrain_resolution") & PROPERTY_USAGE_READ_ONLY), "editable when it is the knob")
	gen.terrain_resolution = 128
	t.check_eq(gen.terrain_resolution, 128, "code can always set it")
