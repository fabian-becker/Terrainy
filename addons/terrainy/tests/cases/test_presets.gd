extends "res://addons/terrainy/tests/framework/test_case.gd"

## Presets: built-ins ship and are described, using one always hands out an independent copy, project
## presets are saved/listed next to the built-ins, and the shipped relief and field presets look
## like their names.

const PresetInspector = preload("res://addons/terrainy/editor/preset_inspector_plugin.gd")
const Landform = preload("res://addons/terrainy/editor/landform_property.gd")
const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")
const NoiseStack = preload("res://addons/terrainy/editor/noise_stack_editor.gd")
const TEST_DIR := "user://terrainy_presets_test"

var _saved_dir := ""

func before_all() -> void:
	super.before_all()
	_saved_dir = TerrainyPresets.project_dir
	TerrainyPresets.project_dir = TEST_DIR
	_wipe(TEST_DIR)

func after_all() -> void:
	_wipe(TEST_DIR)
	TerrainyPresets.project_dir = _saved_dir
	super.after_all()

static func _wipe(dir: String) -> void:
	if not DirAccess.dir_exists_absolute(dir):
		return
	for sub in DirAccess.get_directories_at(dir):
		_wipe(dir.path_join(sub))
	for f in DirAccess.get_files_at(dir):
		DirAccess.remove_absolute(dir.path_join(f))
	DirAccess.remove_absolute(dir)

func _names(builtin: bool) -> Array:
	return TerrainyPresets.list(TerrainyPresets.KIND_RELIEF) \
		.filter(func(e): return e["builtin"] == builtin).map(func(e): return e["name"])

func test_the_built_in_relief_presets_ship_with_descriptions() -> void:
	t.check_eq(_names(true), ["dunes", "gentle", "rocky"], "three built-ins, sorted")
	for entry in TerrainyPresets.list(TerrainyPresets.KIND_RELIEF):
		if entry["builtin"]:
			t.check(not String(entry["description"]).is_empty(), "%s has a tooltip" % entry["name"])
			t.check(TerrainReliefSource.from_preset(entry["name"]) != null, "%s loads" % entry["name"])
	t.check(TerrainReliefSource.from_preset("nope") == null, "an unknown name is null")

func test_using_a_preset_hands_out_an_independent_copy() -> void:
	var a := TerrainReliefSource.from_preset("rocky")
	var b := TerrainReliefSource.from_preset("rocky")
	t.check(a != b and a.noise != b.noise, "each use is its own resource, noise included")
	t.check(a.resource_path.is_empty(), "the copy is embedded, not a link to the preset file")
	a.weight = 99.0
	a.noise.frequency = 0.5
	var c := TerrainReliefSource.from_preset("rocky")
	t.check_almost_eq(c.weight, 5.0, "editing a copy leaves the preset alone", 1e-6)
	t.check_almost_eq(c.noise.frequency, 0.025, "noise included", 1e-6)

func test_project_presets_are_saved_listed_and_guarded() -> void:
	var mine := TerrainReliefSource.new()
	mine.weight = 7.5
	mine.scale = Vector2(2, 1)
	t.check_eq(TerrainyPresets.save(TerrainyPresets.KIND_RELIEF, "My Badlands", mine), OK, "saved")
	t.check_eq(_names(false), ["My Badlands"], "listed as a project preset")
	var back := TerrainReliefSource.from_preset("My Badlands")
	t.check(back != null and back != mine, "comes back as a copy")
	t.check_almost_eq(back.weight, 7.5, "with its settings", 1e-6)
	t.check_eq(back.scale, Vector2(2, 1), "all of them")
	t.check(TerrainyPresets.project_preset_exists(TerrainyPresets.KIND_RELIEF, "My Badlands"), "exists, so the dialog warns before replacing it")
	t.check(not TerrainyPresets.name_problem(TerrainyPresets.KIND_RELIEF, "Rocky").is_empty(), "a built-in name (any case) is refused")
	t.check(not TerrainyPresets.name_problem(TerrainyPresets.KIND_RELIEF, "  ").is_empty(), "an empty name is refused")
	t.check(not TerrainyPresets.name_problem(TerrainyPresets.KIND_RELIEF, "a/b").is_empty(), "a path is refused")
	t.check_eq(TerrainyPresets.save(TerrainyPresets.KIND_RELIEF, "rocky", mine), ERR_INVALID_PARAMETER, "save refuses it too")
	t.check_almost_eq(TerrainReliefSource.from_preset("rocky").weight, 5.0, "the built-in is untouched", 1e-6)

func test_adding_a_preset_layer_appends_a_copy() -> void:
	var field := make_field()
	field.relief_layers = [TerrainReliefSource.new()] as Array[TerrainReliefSource]
	var first := field.relief_layers[0]
	PresetInspector.add_layer(field, TerrainReliefSource.from_preset("gentle"), "gentle")
	t.check_eq(field.relief_layers.size(), 2, "appended")
	t.check(field.relief_layers[0] == first, "existing layers are kept")
	t.check_almost_eq(field.relief_layers[1].noise.frequency, 0.008, "the preset's settings", 1e-6)
	field.free()

## Relief of a whole-terrain field sampled on a line along local X and along local Z.
func _line_roughness(preset: String, along_x: bool) -> float:
	var field := make_field(1.0)
	field.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	field.relief_layers = [TerrainReliefSource.from_preset(preset)] as Array[TerrainReliefSource]
	var gen := build(make_generator(128, 256.0), [field])
	var total := 0.0
	for i in 60:
		var a := -60.0 + i * 2.0
		var p := Vector2(a, 7.0) if along_x else Vector2(7.0, a)
		var q := p + (Vector2(2, 0) if along_x else Vector2(0, 2))
		total += absf(h_at(gen, q.x, q.y) - h_at(gen, p.x, p.y))
	gen.queue_free()
	return total / 60.0

func test_the_built_ins_shape_the_terrain_as_named() -> void:
	var gentle := _line_roughness("gentle", true)
	var rocky := _line_roughness("rocky", true)
	var dunes_x := _line_roughness("dunes", true)
	var dunes_z := _line_roughness("dunes", false)
	t.check(gentle > 0.0, "gentle adds relief (%.3f m per 2 m)" % gentle)
	t.check(rocky > 2.0 * gentle, "rocky is much rougher than gentle (%.3f vs %.3f)" % [rocky, gentle])
	t.check(dunes_z > 2.0 * dunes_x, "dune crests run along local X: steeper across them (%.3f vs %.3f)" % [dunes_z, dunes_x])

# --- Field presets --------------------------------------------------------------------------------

const FIELD_PRESETS := ["canyon", "hill", "island", "mountain", "river", "road"]

func _field_names(builtin: bool) -> Array:
	return TerrainyPresets.list(TerrainyPresets.KIND_FIELDS) \
		.filter(func(e): return e["builtin"] == builtin).map(func(e): return e["name"])

static func _warnings(node: Node, out: Array) -> void:
	if node.has_method("_get_configuration_warnings"):
		for w in node._get_configuration_warnings():
			out.append("%s: %s" % [node.name, w])
	for child in node.get_children():
		_warnings(child, out)

## Lowest and highest terrain height on a 4 m grid around the origin.
func _extremes(gen: TerrainGenerator) -> Vector2:
	var lo := INF
	var hi := -INF
	for i in 41:
		for j in 41:
			var h := h_at(gen, -80.0 + i * 4.0, -80.0 + j * 4.0)
			lo = minf(lo, h)
			hi = maxf(hi, h)
	return Vector2(lo, hi)

func test_landform_inspector_identity_survives_rename_and_scene_pack() -> void:
	for kind in FIELD_PRESETS:
		var field := TerrainyPresets.instantiate_node(kind) as TerrainFieldNode
		field.name = "MySceneFeature"
		var packed := TerrainyPresets.pack_node(field)
		var copy := packed.instantiate() as TerrainFieldNode
		t.check_eq(Landform.kind_of(copy), kind, "scene keeps %s presentation" % kind)
		var controls := Landform.controls(copy)
		t.check(controls.has("Surface"), "each recipe exposes a surface")
		t.check_eq(controls.has("Depth"), kind in ["river", "canyon"], "only cuts have depth")
		field.free()
		copy.free()
	var generic := make_field()
	generic.name = "Mountain"
	t.check(Landform.controls(generic).is_empty(), "a name alone must never change existing fields")
	generic.free()

# --- Noise stack ----------------------------------------------------------------------------------

func test_noise_styles_round_trip_and_keep_the_layers_own_settings() -> void:
	for style in NoiseStack.STYLES:
		var noise := FastNoiseLite.new()
		noise.frequency = 0.07
		noise.fractal_octaves = 6
		NoiseStack.apply_style(noise, style)
		t.check_eq(NoiseStack.style_of(noise), style, "%s is recognised" % style)
		t.check_almost_eq(noise.frequency, 0.07, "%s keeps the feature size" % style, 1e-6)
		t.check_eq(noise.fractal_octaves, 6, "%s keeps the detail" % style)
		t.check(NoiseStack.STYLE_TIPS.has(style), "%s is described" % style)
	var odd := FastNoiseLite.new()
	odd.noise_type = FastNoiseLite.TYPE_PERLIN
	t.check_eq(NoiseStack.style_of(odd), NoiseStack.CUSTOM, "a hand-tuned noise is shown as custom, not relabelled")
	for preset in ["gentle", "rocky", "dunes"]:
		t.check(NoiseStack.style_of(TerrainReliefSource.from_preset(preset).noise) != NoiseStack.CUSTOM,
			"the %s preset maps to a style" % preset)

func test_noise_stack_edits_copy_the_layer_so_undo_data_survives() -> void:
	var mountain := TerrainyPresets.instantiate_builtin_field("mountain")
	var before := mountain.relief_layers
	var layer := before[0]
	var noise := layer.noise
	var weight := layer.weight
	var frequency := noise.frequency
	var edits := {"amount": 2.5, "size": 80.0, "detail": 7, "warp": 12.0, "seed": 17, "style": "Cracked",
		"blend": TerrainReliefSource.Blend.MULTIPLY, "enabled": false}
	for key in edits:
		mountain.relief_layers = NoiseStack.changed(mountain.relief_layers, 0, key, edits[key])
	var now := mountain.relief_layers[0]
	t.check(now != layer and now.noise != noise, "the edited layer and its noise are copies")
	t.check_eq(layer.weight, weight, "old amount untouched")
	t.check_almost_eq(noise.frequency, frequency, "old noise untouched", 1e-9)
	t.check(layer.enabled and not noise.domain_warp_enabled, "old flags untouched")
	t.check(before.size() == 1 and before[0] == layer, "the previous array is untouched")
	t.check_eq(now.weight, 2.5, "amount")
	t.check_almost_eq(now.noise.frequency, 1.0 / 80.0, "size is the distance between features", 1e-6)
	t.check_almost_eq(NoiseStack.value_of(now, "size"), 80.0, "and reads back in meters", 1e-3)
	t.check_eq(now.noise.fractal_octaves, 7, "detail")
	t.check(now.noise.domain_warp_enabled, "warp switches domain warp on")
	t.check_almost_eq(now.noise.domain_warp_amplitude, 12.0, "warp amplitude", 1e-6)
	t.check_eq(now.noise_seed, 17, "seed")
	t.check_eq(NoiseStack.style_of(now.noise), "Cracked", "style")
	t.check_eq(now.blend, TerrainReliefSource.Blend.MULTIPLY, "blend")
	t.check(not now.enabled, "muted")
	t.check(now.follow_profile == layer.follow_profile, "settings outside the list are carried over")
	mountain.relief_layers = NoiseStack.changed(mountain.relief_layers, 0, "warp", 0.0)
	t.check(not mountain.relief_layers[0].noise.domain_warp_enabled, "warp 0 switches it off again")
	mountain.free()

func test_noise_stack_adds_finer_layers_and_reorders() -> void:
	var hill := TerrainyPresets.instantiate_builtin_field("hill")
	var base := hill.relief_layers[0]
	var fine := NoiseStack.new_layer(hill, "Ridged")
	t.check_eq(NoiseStack.style_of(fine.noise), "Ridged", "the picked style")
	t.check(fine.noise.frequency > base.noise.frequency * 2.0, "a new layer is finer than the finest one there")
	t.check(absf(fine.weight) < absf(base.weight), "and weaker, so it reads as detail")
	t.check(fine.noise_seed != base.noise_seed, "with its own pattern")
	NoiseStack.commit(hill, [base, fine] as Array[TerrainReliefSource], "add")
	var finer := NoiseStack.new_layer(hill, "Rolling")
	t.check(finer.noise.frequency > fine.noise.frequency * 2.0, "each further layer continues downward")
	NoiseStack.commit(hill, [base, fine, finer] as Array[TerrainReliefSource], "add")
	var order := NoiseStack.moved(hill.relief_layers, 2, -1)
	t.check(order[0] == base and order[1] == finer and order[2] == fine, "move up swaps neighbours")
	t.check(NoiseStack.moved(hill.relief_layers, 0, -1)[0] == base, "the top layer stays put")
	var fewer := NoiseStack.removed(hill.relief_layers, 0)
	t.check(fewer.size() == 2 and fewer[0] == fine, "remove drops just that layer")
	t.check_eq(hill.relief_layers.size(), 3, "none of these touch the field until committed")
	hill.free()
	var bare := make_field(20.0, Vector2(80, 80))
	var first := NoiseStack.new_layer(bare, "Rolling")
	t.check_almost_eq(NoiseStack.value_of(first, "size"), 20.0, "the first layer spans a quarter of the landform", 1e-3)
	t.check_almost_eq(first.weight, 2.4, "and a share of its height", 1e-4)
	bare.free()

## Mean height step over 2 m along a line through the field: how busy the surface is.
func _busyness(layers: Array[TerrainReliefSource]) -> float:
	var field := make_field(1.0)
	field.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	field.relief_layers = layers
	var gen := build(make_generator(128, 256.0), [field])
	var total := 0.0
	for i in 60:
		total += absf(h_at(gen, -58.0 + i * 2.0, 7.0) - h_at(gen, -60.0 + i * 2.0, 7.0))
	gen.queue_free()
	return total / 60.0

func test_stacked_and_restyled_noise_reaches_the_terrain() -> void:
	var base := TerrainReliefSource.from_preset("gentle")
	var probe := make_field(1.0, Vector2(256, 256))
	probe.relief_layers = [base] as Array[TerrainReliefSource]
	var fine := NoiseStack.new_layer(probe, "Ridged")
	probe.free()
	var one := _busyness([base] as Array[TerrainReliefSource])
	var two := _busyness([base, fine] as Array[TerrainReliefSource])
	t.check(two > one * 1.5, "a second, finer layer adds detail (%.3f vs %.3f)" % [two, one])
	var muted := NoiseStack.changed([base, fine] as Array[TerrainReliefSource], 1, "enabled", false)
	t.check_almost_eq(_busyness(muted), one, "a muted layer contributes nothing", 1e-5)
	var restyled := NoiseStack.changed([base] as Array[TerrainReliefSource], 0, "style", "Plateaus")
	t.check(absf(_busyness(restyled) - one) > 1e-3, "changing the backing noise changes the shape")
	var warped := NoiseStack.changed([base] as Array[TerrainReliefSource], 0, "warp", 40.0)
	t.check(absf(_busyness(warped) - one) > 1e-4, "warp bends the pattern")

func test_landform_inspector_units_and_resource_undo() -> void:
	var mountain := TerrainyPresets.instantiate_builtin_field("mountain")
	mountain.region_size = Landform.stored_value(mountain, "Radius", 18.0)
	t.check_eq(mountain.region_size, Vector2(36, 36), "radius sets both diameters")
	mountain.region_size = Vector2(20, 20)
	t.check_eq(Landform.display_value(mountain, "Radius"), 10.0, "gizmo size is read back")
	mountain.free()
	var river := TerrainyPresets.instantiate_builtin_field("river")
	t.check_eq(Landform.display_value(river, "Depth"), 3.0, "river cut reads as positive depth")
	river.profile_height = Landform.stored_value(river, "Depth", 5.0)
	t.check_eq(river.profile_height, -5.0, "deeper means a lower bed")
	var old_edge := river.domain_falloff
	river.domain_falloff = Landform.stored_value(river, "Bank softness", 65.0)
	t.check_almost_eq(old_edge.get_point_position(1).x, 0.3, "undo retains the old ramp", 0.001)
	t.check_almost_eq(river.domain_falloff.get_point_position(1).x, 0.65, "percentage edits falloff", 0.001)
	var texture := TerrainyTextureLayer.new()
	river.surface_contributions = Landform.stored_value(river, "Surface", texture)
	t.check_eq(river.surface_contributions[0].texture_layer, texture, "surface adds a contribution")
	river.surface_contributions = Landform.stored_value(river, "Surface", null)
	t.check(river.surface_contributions.is_empty(), "clearing a surface removes it")
	river.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	t.check(Landform.controls(river).is_empty(), "changing the domain restores the full field editor")
	river.free()

## A pad's rows are its real properties: the node's height, its footprint, its falloff curve.
func test_pad_and_flatten_inspector_rows_bind_to_real_properties() -> void:
	var pad := DrawTool.make_pad()
	pad.position = Vector3(4, 3, -2)
	pad.footprint_size = Vector2(8, 12)
	t.check_eq(Landform.kind_of(pad), "pad", "a rectangular Flatten is presented as a pad")
	t.check_eq(Array(Landform.controls(pad)), ["Height", "Width", "Length", "Edge softness"], "the four pad rows")
	var bound := {"Height": "position", "Width": "footprint_size", "Length": "footprint_size", "Edge softness": "falloff"}
	for control in bound:
		t.check_eq(Landform.property_of(pad, control), bound[control], control + " is bound to " + bound[control])
		t.check(bound[control] in pad, "which is a property of the node")
	t.check_eq(Landform.display_value(pad, "Height"), 3.0, "Height reads the node's own height")
	pad.position = Landform.stored_value(pad, "Height", 7.5)
	t.check_eq(pad.position, Vector3(4, 7.5, -2), "and writes it, leaving the place alone")
	t.check_eq([Landform.display_value(pad, "Width"), Landform.display_value(pad, "Length")], [8.0, 12.0], "size is read from the footprint")
	pad.footprint_size = Landform.stored_value(pad, "Width", 10.0)
	pad.footprint_size = Landform.stored_value(pad, "Length", 20.0)
	t.check_eq(pad.footprint_size, Vector2(10, 20), "width is the footprint's X, length its Z")
	t.check_almost_eq(Landform.display_value(pad, "Edge softness"), DrawTool.PAD_EDGE * 100.0, "the embankment as a percentage", 1e-4)
	var old_edge := pad.falloff
	pad.falloff = Landform.stored_value(pad, "Edge softness", 40.0)
	t.check_almost_eq(old_edge.get_point_position(1).x, DrawTool.PAD_EDGE, "undo retains the old ramp", 1e-5)
	t.check_almost_eq(pad.falloff.get_point_position(1).x, 0.4, "percentage edits the falloff", 1e-5)
	# The Inspector plugin: the rows on top, the settings they stand in for hidden.
	t.check(PresetInspector.handles(pad), "the plugin handles a Flatten")
	t.check_eq(PresetInspector.flatten_rows(pad), [["position", "Height"], ["target_height", "Height"],
		["footprint_size", "Width"], ["footprint_size", "Length"], ["falloff", "Edge softness"]], "the rows it adds")
	for property in pad.get_property_list():
		var hidden: bool = property["name"] in ["target_mode", "target_height", "footprint_shape", "footprint_size", "falloff"]
		t.check_eq(PresetInspector.covers(pad, property["name"]), hidden, "%s is %s" % [property["name"], "replaced by a row" if hidden else "left in view"])
	# In the other target modes the height is the target height, and Height follows.
	pad.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	pad.target_height = 21.0
	t.check_eq(Landform.property_of(pad, "Height"), "target_height", "an absolute target is edited as such")
	t.check_eq(Landform.display_value(pad, "Height"), 21.0, "and read")
	t.check_eq(Landform.stored_value(pad, "Height", 22.0), 22.0, "and written as a plain number")
	# A custom curve or a hard edge has no single softness.
	pad.falloff = null
	t.check_eq(Array(Landform.controls(pad)), ["Height", "Width", "Length"], "a hard edge has no softness row")
	pad.free()
	# A Flatten from the Nodes dock is the same node: a circle shows its radius.
	var flatten := TerrainFlattenModifier.new()
	t.check_eq(Landform.kind_of(flatten), "flatten", "a round Flatten keeps its name")
	t.check_eq(Array(Landform.controls(flatten)), ["Height", "Radius", "Edge softness"], "and has a radius")
	t.check_eq(Landform.display_value(flatten, "Radius"), 16.0, "half its footprint")
	t.check_eq(Landform.stored_value(flatten, "Radius", 5.0), Vector2(10, 10), "written to both axes")
	flatten.footprint_shape = TerrainTypes.RegionShape.ELLIPSE
	t.check_eq(Array(Landform.controls(flatten)), ["Height", "Width", "Length", "Edge softness"], "an ellipse has two sizes")
	flatten.free()
	# Nothing else gains rows, and the fields keep theirs.
	var smooth := TerrainSmoothModifier.new()
	t.check(Landform.kind_of(smooth).is_empty() and Landform.controls(smooth).is_empty(), "another modifier has no friendly rows")
	t.check(not PresetInspector.handles(smooth) and not PresetInspector.covers(smooth, "strength"), "and is left to the Inspector")
	smooth.free()
	var hill := TerrainyPresets.instantiate_builtin_field("hill")
	t.check_eq(Landform.property_of(hill, "Height"), "profile_height", "a hill's Height is still its profile height")
	t.check(PresetInspector.covers(hill, "region_size") and not PresetInspector.covers(hill, "position"), "and its settings are covered as before")
	var plain := make_field()
	t.check(PresetInspector.handles(plain) and not PresetInspector.covers(plain, "region_size"), "a plain field shows everything")
	plain.free()
	hill.free()

func test_a_roughen_shows_its_noise_stack_in_the_inspector() -> void:
	var rough := TerrainNoiseModifier.new()
	t.check(PresetInspector.handles(rough), "the plugin handles a noise modifier")
	t.check(NoiseStack.supports(rough), "which has a noise stack")
	for property in rough.get_property_list():
		if property["usage"] & PROPERTY_USAGE_EDITOR:
			var hidden: bool = property["name"] == "relief_layers"
			t.check_eq(PresetInspector.covers(rough, property["name"]), hidden, "%s is %s" % [property["name"], "replaced by the stack" if hidden else "left in view"])
	t.check(Landform.kind_of(rough).is_empty() and Landform.controls(rough).is_empty(), "it has no landform rows: the stack is its editor")
	# The preset menu adds a copy, as on a field.
	PresetInspector.add_layer(rough, TerrainReliefSource.from_preset("rocky"), "rocky")
	PresetInspector.add_layer(rough, TerrainReliefSource.from_preset("gentle"), "gentle")
	t.check_eq(rough.relief_layers.size(), 2, "preset layers are appended")
	t.check_almost_eq(rough.relief_layers[1].noise.frequency, 0.008, "with the preset's settings", 1e-6)
	var first := rough.relief_layers[0]
	rough.relief_layers = NoiseStack.changed(rough.relief_layers, 1, "amount", 0.5)
	t.check(rough.relief_layers[0] == first and rough.relief_layers[1].weight == 0.5, "the stack edits one layer and keeps the rest")
	t.check_almost_eq(TerrainReliefSource.from_preset("gentle").weight, 3.0, "the preset file is untouched", 1e-6)
	rough.free()

func test_the_built_in_field_presets_ship_with_descriptions() -> void:
	t.check_eq(_field_names(true), FIELD_PRESETS, "six built-ins, sorted")
	for entry in TerrainyPresets.list(TerrainyPresets.KIND_FIELDS):
		if entry["builtin"]:
			t.check(not String(entry["description"]).is_empty(), "%s has a tooltip" % entry["name"])

## Each built-in, inserted on a flat 5 m terrain, builds without a scene-tree warning and shapes the
## terrain the way its name says (all heights relative to that 5 m base).
func test_each_built_in_field_preset_builds_its_shape_without_warnings() -> void:
	var expect := {
		# name: [lowest at most, highest at least]
		"hill": [5.0, 14.0],        # +10 m
		"mountain": [5.0, 48.0],    # +45 m and rocky relief on top
		"canyon": [-15.0, 5.0],     # cut 22 m into the base
		"river": [-2.9, 5.0],       # 3 m below its route at y = 0
		"road": [0.1, 5.0],         # flat at its route's height, 0 m
		"island": [5.0, 23.0],      # +20 m with gentle relief
	}
	for preset_name in FIELD_PRESETS:
		var node := TerrainyPresets.instantiate_node(preset_name)
		t.check(node is TerrainFieldNode, "%s instantiates a field" % preset_name)
		if not node is TerrainFieldNode:
			continue
		t.check(node.scene_file_path.is_empty(), "%s is a local copy, not an instance" % preset_name)
		var base := make_field(5.0)
		base.name = "Base"
		base.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
		var gen := build(make_generator(128, 256.0), [base, node])
		var warnings: Array = []
		_warnings(gen, warnings)
		t.check_eq(warnings, [], "%s: no configuration warning" % preset_name)
		var ext := _extremes(gen)
		t.check(ext.x <= expect[preset_name][0] and ext.y >= expect[preset_name][1],
			"%s shapes the terrain: %.1f .. %.1f m" % [preset_name, ext.x, ext.y])
		gen.queue_free()

func test_field_presets_are_saved_listed_inserted_and_deleted() -> void:
	var legacy := TEST_DIR.path_join("legacy_configs")
	var saved_legacy := TerrainyPresets.legacy_fields_dir
	TerrainyPresets.legacy_fields_dir = legacy
	var f := make_field(9.0, Vector2(24, 24), Vector3(30, 0, 0))
	f.name = "Plateau"
	var smooth := TerrainSmoothModifier.new()
	smooth.name = "Smooth"
	f.add_child(smooth)
	t.check_eq(TerrainyPresets.save_node("My Plateau", f), OK, "saved")
	t.check_eq(TerrainyPresets.save_node("Hill", f), ERR_INVALID_PARAMETER, "a built-in name is refused")
	# A configuration saved before presets existed.
	DirAccess.make_dir_recursive_absolute(legacy)
	t.check_eq(ResourceSaver.save(TerrainyPresets.pack_node(f), legacy.path_join("old_mesa.tscn")), OK, "legacy file")
	t.check_eq(_field_names(false), ["My Plateau", "old_mesa"], "project presets, then legacy configurations")
	var copy := TerrainyPresets.instantiate_node("My Plateau")
	t.check(copy is TerrainFieldNode, "root type kept")
	if copy:
		t.check_almost_eq(copy.profile_height, 9.0, "parameters kept", 1e-6)
		t.check((copy as Node3D).position == Vector3.ZERO, "position independent")
		t.check(copy.get_node_or_null("Smooth") is TerrainSmoothModifier, "children kept")
		copy.free()
	t.check(TerrainyPresets.instantiate_node("old_mesa") != null, "a legacy configuration still inserts")
	t.check_eq(TerrainyPresets.delete(TerrainyPresets.find(TerrainyPresets.KIND_FIELDS, "hill")),
		ERR_UNAUTHORIZED, "a built-in cannot be deleted")
	t.check_eq(TerrainyPresets.delete(TerrainyPresets.find(TerrainyPresets.KIND_FIELDS, "My Plateau")), OK, "deleted")
	t.check_eq(_field_names(false), ["old_mesa"], "gone from the list")
	t.check_eq(_field_names(true).size(), 6, "built-ins untouched")
	f.free()
	TerrainyPresets.legacy_fields_dir = saved_legacy
