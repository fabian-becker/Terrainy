extends "res://addons/terrainy/tests/framework/test_case.gd"

## Editor tooling that can run headless: brush tool (raycast, stroke spacing, layer
## resolution), node factory (field presets: test_presets).

const DrawTool = preload("res://addons/terrainy/editor/draw_tool.gd")
const Gizmos = preload("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
const BrushTool = preload("res://addons/terrainy/editor/brush/brush_tool.gd")
const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const PluginScript = preload("res://addons/terrainy/plugin_terrainy.gd")
const StackSlots = preload("res://addons/terrainy/editor/stack_slots.gd")
const NoiseStack = preload("res://addons/terrainy/editor/noise_stack_editor.gd")

## The modifiers that act through a region mask (Flatten owns its footprint instead).
const MASKED := ["Smooth", "Terrace", "Clamp", "Remap"]

func _camera_over(gen: TerrainGenerator, pos: Vector3) -> Camera3D:
	var cam := Camera3D.new()
	gen.add_child(cam)
	cam.global_position = pos + Vector3(0, 40, 0.001)
	cam.look_at(pos, Vector3.FORWARD)
	return cam

func _center_click(cam: Camera3D, pressed: bool) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = MOUSE_BUTTON_LEFT
	e.pressed = pressed
	e.position = cam.get_viewport().get_visible_rect().size * 0.5
	return e

func _plane_value(gen: TerrainGenerator, index: int, x: float, z: float) -> float:
	var img: Image = gen.get_weight_planes()["claims"][index]
	var w := gen.get_terrain_world_rect()
	var s := img.get_size()
	var px := Vector2i(
		clampi(int((x - w.position.x) / w.size.x * s.x), 0, s.x - 1),
		clampi(int((z - w.position.y) / w.size.y * s.y), 0, s.y - 1))
	return img.get_pixelv(px).r

func test_road_draft_creates_independent_world_aligned_routes() -> void:
	var gen := make_generator()
	gen.position = Vector3(30, 5, -12)
	build(gen)
	var draft := DrawTool.new("Road")
	draft.add_point(Vector3.INF)
	draft.add_point(Vector3(20, 6, -12))
	draft.add_point(Vector3(20, 7, -12))
	draft.add_point(Vector3(28, 8, -15))
	draft.pop_point()
	t.check_eq(draft.points.size(), 1, "miss, duplicate XZ and removed click are not part of the route")
	t.check_eq(draft.make_node(gen), null, "one point cannot commit")
	draft.add_point(Vector3(40, 10, -12))
	var road := draft.make_node(gen) as TerrainFieldNode
	var copy := draft.make_node(gen) as TerrainFieldNode
	t.check(road.domain_falloff != copy.domain_falloff, "independent falloff")
	t.check(road.get_domain_path_node().curve != copy.get_domain_path_node().curve, "independent route")
	copy.free()
	build(gen, [road])
	var route := road.get_domain_path_node()
	t.check_eq(road.scene_file_path, "", "editable field, not a linked preset")
	for i in draft.points.size():
		t.check_eq(route.to_global(route.curve.get_point_position(i)), draft.points[i], "click in world space")
	t.check_almost_eq(h_at(gen, 30, -12), 3.0, "grade interpolates relative to generator height", 0.1)

func test_road_edge_and_grade_drags_recompose_terrain() -> void:
	var gen := build(make_generator())
	var draft := DrawTool.new("Road")
	for x in [-12, 0, 12]:
		draft.add_point(Vector3(x, 2, 0))
	var road := draft.make_node(gen) as TerrainFieldNode
	build(gen, [road])
	var path := road.get_domain_path_node()
	var cam := Camera3D.new()
	gen.add_child(cam)
	cam.position = Vector3(8, 24, 28)
	cam.look_at(Vector3.ZERO)
	t.check_almost_eq(h_at(gen, 0, 4), 0.0, "outside the original 7 m road", 0.01)
	Gizmos._drag_corridor(road, Gizmos.Handle.EDGE_A, cam, cam.unproject_position(Vector3(0, 2, 5)))
	t.check_almost_eq(road.domain_width, 10.0, "edge A sets full width", 0.02)
	Gizmos._drag_corridor(road, Gizmos.Handle.EDGE_B, cam, cam.unproject_position(Vector3(0, 2, -6)))
	t.check_almost_eq(road.domain_width, 12.0, "opposite edge sets full width", 0.02)
	var start := path.curve.get_point_position(0)
	var revision := road.revision
	var target := Vector3(0, 5 + Gizmos.PIN_HEIGHT, 0)
	Gizmos._drag_corridor(road, Gizmos.Handle.FIRST_GRADE + 1, cam, cam.unproject_position(target))
	t.check(road.revision > revision, "route changes dirty the field")
	t.check_eq(path.curve.get_point_position(0), start, "adjacent pin does not move")
	t.check_eq(path.to_global(path.curve.get_point_position(1)), Vector3(0, 5, 0), "vertical movement only")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 4), 5.0, "wider road at new grade", 0.2)

func _area(kind: String, center: Vector3) -> DrawTool:
	var draft := DrawTool.new(kind)
	draft.add_point(center)
	draft.cursor = center + Vector3(6, 12, 8)
	return draft

func test_landform_preview_adjustments_match_created_fields() -> void:
	var gen := build(make_generator())
	for kind in DrawTool.kinds_in(DrawTool.LANDFORM):
		var draft := _area(kind, Vector3.ZERO)
		var original := draft.peak_height()
		var extent := draft.footprint()
		draft.adjust(1)
		t.check(draft.peak_height() > original, "raise " + kind)
		var field := draft.make_node(gen) as TerrainFieldNode
		t.check_eq(field.region_size, extent, "height does not change footprint")
		t.check_almost_eq(field.profile_height, draft.peak_height(), "preview height matches " + kind, 0.001)
		field.free()
		var fresh := _area(kind, Vector3.ZERO)
		t.check_eq(fresh.peak_height(), original, "new draft resets adjustments")
	for kind in DrawTool.kinds_in(DrawTool.PATH):
		var route := DrawTool.new(kind)
		route.add_point(Vector3(-5, 0, 0))
		route.add_point(Vector3(5, 0, 0))
		var original := route.route_width()
		route.adjust(-1)
		t.check(route.route_width() < original, "narrow " + kind)
		var field := route.make_node(gen) as TerrainFieldNode
		t.check_almost_eq(field.domain_width, route.route_width(), "preview width matches " + kind, 0.001)
		field.free()

func test_draw_routes_preserve_preset_intent_and_world_space() -> void:
	var gen := make_generator()
	gen.position = Vector3(12, 6, 1)
	build(gen)
	for kind in ["River", "Canyon", "Corridor"]:
		var draft := DrawTool.new(kind)
		draft.add_point(Vector3(2, 12, 1))
		draft.add_point(Vector3(22, 10, 1))
		var field := draft.make_node(gen) as TerrainFieldNode
		gen.add_child(field)
		var path := field.get_domain_path_node()
		t.check_eq(path.curve.point_count, 2, kind + " replaces the sample path")
		t.check_eq(path.to_global(path.curve.get_point_position(1)), draft.points[1], "world route")
		if kind == "River":
			t.check_eq(field.elevation_origin, TerrainTypes.ElevationOrigin.CURVE, "river follows the route")
			t.check_eq(field.blend_mode, TerrainTypes.BlendMode.MIN, "river only cuts")
		else:
			t.check_almost_eq(field.position.y, 0.0, "delta is not the ground level", 0.001)

func test_draw_areas_use_horizontal_extent_and_independent_presets() -> void:
	var gen := make_generator()
	gen.position = Vector3(12, 6, 1)
	build(gen)
	var center := Vector3(16, 14, 3)
	for kind in ["Hill", "Mountain", "Island", "Region"]:
		var draft := _area(kind, center)
		var field := draft.make_node(gen) as TerrainFieldNode
		gen.add_child(field)
		t.check_eq(field.global_position, Vector3(16, 6, 3), "delta field adds only its own shape")
		t.check_almost_eq(field.region_size.x, 20.0, "diameter ignores cursor Y", 0.001)
		if kind == "Island":
			t.check_almost_eq(field.region_size.y, 20.0 * 160.0 / 220.0, "island aspect", 0.001)
		if kind != "Region":
			var other := draft.make_node(gen) as TerrainFieldNode
			t.check(field.relief_layers[0] != other.relief_layers[0], "separate relief resources")
			t.check_eq(field.relief_layers[0].weight, other.relief_layers[0].weight, "no cumulative scaling")
			other.free()
	var tiny := _area("Hole", center)
	tiny.cursor = center
	t.check_eq(tiny.make_node(gen), null, "click without drag does not cut a hole")
	tiny.cursor = Vector3.INF
	t.check_eq(tiny.make_node(gen), null, "off-terrain release cancels placement")

func test_draw_area_effects_are_local_and_resizable() -> void:
	var gen := build(make_generator())
	var center := Vector3(0, 3, 0)
	var cam := _camera_over(gen, Vector3.ZERO)
	for kind in ["Smooth", "Roughen", "Scatter"]:
		var node := _area(kind, center).make_node(gen)
		gen.add_child(node)
		var mask := Gizmos._area_mask(node)
		t.check_eq(mask.size, Vector2(20, 20), kind + " owns a bounded region")
		Gizmos._drag_area(node, Gizmos.Handle.SIZE_X, cam, cam.unproject_position(Vector3(6, 3, 0)))
		t.check_eq(mask.size, Vector2(12, 12), "circle shrinks on both axes")
	var hole := _area("Hole", center).make_node(gen) as TerrainHoleNode
	gen.add_child(hole)
	Gizmos._drag_area(hole, Gizmos.Handle.SIZE_Z, cam, cam.unproject_position(Vector3(0, 3, 5)))
	t.check_eq(hole.size, Vector3(20, 200, 10), "only Z extent changed")
	var pad := _pad(center, Vector2(0, 10)).make_node(gen) as TerrainFlattenModifier
	build(gen, [pad])
	t.check_eq(pad.resolve_target_world_y(), 3.0, "flatten samples the start height")
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "flatten inside the footprint", 0.01)
	t.check_almost_eq(h_at(gen, 16, 0), 0.0, "unaffected outside all patches", 0.01)

func test_patch_handles_change_effect_not_extent() -> void:
	var gen := make_generator()
	gen.position.y = 5.0
	build(gen)
	var cam := Camera3D.new()
	gen.add_child(cam)
	cam.position = Vector3(8, 24, 28)
	cam.look_at(Vector3.ZERO)
	for kind in MASKED:
		var node := _placed(gen, kind.to_lower(), Vector3(0, 2, 0), Vector2(20, 20))
		if node is TerrainClampModifier:
			node.use_min = false
			node.max_height = 2.0
		var endpoint := Vector3(0, 11, 0)
		var expected := 6.0 # Ceiling and remap output are generator-local.
		if kind == "Smooth":
			endpoint = Vector3(-5, 7, 0)
			expected = 5.0
		elif kind == "Terrace":
			expected = 4.0 # Step height above the centre.
		Gizmos._drag_area(node, Gizmos.Handle.HEIGHT, cam, cam.unproject_position(endpoint))
		t.check_almost_eq(node.get(Gizmos._effect_property(node)), expected, kind + " effect", 0.02)
		t.check_eq(Gizmos._area_mask(node).size, Vector2(20, 20), "effect leaves area unchanged")

func test_brush_raycast_hits_composed_surface() -> void:
	var f := make_field(6.0, Vector2(40, 40))
	f.domain_falloff = null
	var gen := build(make_generator(), [f])
	var cam := _camera_over(gen, Vector3.ZERO)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	var hit := brush.raycast(cam, cam.get_viewport().get_visible_rect().size * 0.5)
	t.check(hit != Vector3.INF, "ray hits the terrain")
	t.check_almost_eq(hit.y, 6.0, "at the composed height", 0.05)

func test_brush_stroke_creates_a_sculpt_layer_and_paints() -> void:
	var gen := build(make_generator())
	var cam := _camera_over(gen, Vector3.ZERO)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.radius = 6.0
	brush.strength = 1.0
	brush.height_scale = 2.0
	t.check(brush.handle_input(cam, _center_click(cam, true)), "press consumed")
	t.check(brush.handle_input(cam, _center_click(cam, false)), "release consumed")
	var layers := gen.get_paint_layers()
	t.check_eq(layers.size(), 1, "a Sculpt layer was created")
	if layers.size() == 1:
		t.check_eq(int(layers[0].kind), TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "height delta layer")
	t.check(h_at(gen, 0, 0) > 1.5, "stroke raised the terrain (%.2f)" % h_at(gen, 0, 0))

func test_texture_brush_targets_the_palette_layer() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [TerrainyTextureLayer.new(), TerrainyTextureLayer.new()]))
	var cam := _camera_over(gen, Vector3.ZERO)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.TEXTURE
	brush.texture_index = 1
	brush.strength = 1.0
	brush.handle_input(cam, _center_click(cam, true))
	brush.handle_input(cam, _center_click(cam, false))
	var layer: TerrainPaintLayer = gen.get_paint_layers()[0]
	t.check_eq(int(layer.kind), TerrainPaintLayer.PaintKind.TEXTURE, "texture layer created")
	t.check_eq(layer.texture_layer_index, 1, "targets palette layer 1")
	t.check(TerrainyAPI.get_texture_blend_at(gen, Vector3.ZERO)[1] > 0.9, "painted surface reported by the API")

func test_texture_erase_toggle_removes_paint() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.texture_layers = [TerrainyTextureLayer.new(), TerrainyTextureLayer.new()]))
	var cam := _camera_over(gen, Vector3.ZERO)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.TEXTURE
	brush.texture_index = 0
	brush.radius = 6.0
	brush.strength = 1.0
	brush.handle_input(cam, _center_click(cam, true))
	brush.handle_input(cam, _center_click(cam, false))
	t.check(_plane_value(gen, 0, 0, 0) > 0.9, "painted")
	brush.texture_erase = true
	brush.handle_input(cam, _center_click(cam, true))
	brush.handle_input(cam, _center_click(cam, false))
	t.check(_plane_value(gen, 0, 0, 0) < 0.1, "Erase toggle removed the paint weight")

func test_texture_erase_toggle_does_not_affect_other_ops() -> void:
	var gen := build(make_generator())
	var cam := _camera_over(gen, Vector3.ZERO)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.texture_erase = true
	brush.radius = 6.0
	brush.strength = 1.0
	brush.height_scale = 2.0
	brush.handle_input(cam, _center_click(cam, true))
	brush.handle_input(cam, _center_click(cam, false))
	t.check(h_at(gen, 0, 0) > 1.5, "Raise still raises while the Texture Erase toggle is on")

func test_bracket_keys_resize_the_brush() -> void:
	var gen := build(make_generator())
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	var r := brush.radius
	var key := InputEventKey.new()
	key.pressed = true
	key.keycode = KEY_BRACKETRIGHT
	brush.handle_input(null, key)
	t.check(brush.radius > r, "] grows the radius")

# --- The kind table and its menus -----------------------------------------------------------------

## What [param popup] lists: [code]["Label", [kind, ...]][/code] per labelled separator, with the
## kinds read from item metadata. Items before the first separator go under "".
func _menu_sections(popup: PopupMenu) -> Array:
	var sections := []
	for i in popup.item_count:
		if popup.is_item_separator(i):
			sections.append([popup.get_item_text(i), []])
			continue
		if sections.is_empty():
			sections.append(["", []])
		sections[-1][1].append(popup.get_item_metadata(i))
	return sections

func test_kind_table_lists_every_category_in_menu_order() -> void:
	t.check_eq(DrawTool.CATEGORIES, ["Landform", "Path", "Sculpt", "Cut/Place"] as Array[String], "categories, in menu order")
	var expected := {
		"Landform": ["Hill", "Mountain", "Island"],
		"Path": ["Road", "River", "Canyon"],
		"Sculpt": ["Smooth", "Roughen", "Flatten"],
		"Cut/Place": ["Hole", "Scatter"],
		"Advanced": ["Region", "Corridor"],
	}
	for category in expected:
		t.check_eq(Array(DrawTool.kinds_in(category)), expected[category], category + " members, in order")
	t.check(DrawTool.kinds_in("Nope").is_empty(), "an unknown category has no kinds")
	var seen := {}
	for row in DrawTool.KINDS:
		var kind: String = row["name"]
		t.check(not seen.has(kind), kind + " is listed once")
		seen[kind] = true
		t.check(expected.has(row["category"]), kind + " has a known category")
		t.check(row["gesture"] in [DrawTool.AREA, DrawTool.ROUTE], kind + " has a gesture")
		t.check(not String(row["tooltip"]).is_empty(), kind + " has a tooltip")
		t.check_eq(DrawTool.category_of(kind), row["category"], kind + " category lookup")
		var draft := DrawTool.new(kind)
		t.check_eq(draft.is_route(), row["gesture"] == DrawTool.ROUTE, kind + " gesture drives the draft")
		t.check_eq(draft.is_live(), row["live"], kind + " live flag drives the draft")
		t.check_eq(draft.is_live(), row["category"] in ["Landform", "Path"], kind + ": only landforms and paths preview live")
		var node := draft.create()
		t.check(node != null, kind + " creates a node")
		if node:
			node.free()
	t.check_eq(DrawTool.category_of("Nope"), "", "an unknown kind has no category")
	t.check(DrawTool.kind_info("Nope").is_empty() and not DrawTool.new("Nope").is_live(), "and no row")
	for kind in ["Road", "River", "Canyon", "Corridor"]:
		t.check(DrawTool.new(kind).is_route(), kind + " is clicked as a route")

func test_draw_menu_is_one_list_with_a_labelled_separator_per_category() -> void:
	var popup := PopupMenu.new()
	PluginScript._populate_draw(popup)
	t.check_eq(_menu_sections(popup), [
		["Landform", ["Hill", "Mountain", "Island"]],
		["Path", ["Road", "River", "Canyon"]],
		["Sculpt", ["Smooth", "Roughen", "Flatten"]],
		["Cut/Place", ["Hole", "Scatter"]],
	], "the Draw menu")
	for i in popup.item_count:
		if popup.is_item_separator(i):
			continue
		var kind: String = popup.get_item_metadata(i)
		t.check(popup.get_item_text(i).begins_with(kind), kind + " is labelled by its name")
		t.check_eq(popup.get_item_tooltip(i), DrawTool.kind_info(kind)["tooltip"], kind + " shows its tooltip")
	t.check_eq(popup.get_item_text(1), "Hill    Shift+1", "a hotkey is shown next to its kind")
	t.check_eq(popup.get_item_text(popup.item_count - 1), "Scatter", "a kind without one is just its name")
	PluginScript._populate_draw(popup)
	t.check_eq(_menu_sections(popup).size(), 4, "reopening the menu rebuilds it")
	PluginScript._populate_more_items(popup, true)
	t.check_eq(_menu_sections(popup), [
		["", [PluginScript.MORE_PAINT, PluginScript.MORE_REBUILD, PluginScript.MORE_GROUP]],
		["Advanced", ["Region", "Corridor"]],
	], "More… keeps the paint dock, Rebuild, Group and the raw shapes")
	t.check(popup.is_item_checked(0), "the dock item shows that the dock is open")
	for action in [PluginScript.MORE_PAINT, PluginScript.MORE_REBUILD, PluginScript.MORE_GROUP]:
		t.check(DrawTool.kind_info(action).is_empty(), action + " cannot be mistaken for a kind")
	popup.free()

func test_more_menu_lists_the_projects_own_presets() -> void:
	var saved := TerrainyPresets.project_dir
	TerrainyPresets.project_dir = "user://terrainy_more_menu"
	var field := make_field(9.0)
	var smooth := TerrainSmoothModifier.new()
	field.add_child(smooth)
	t.check_eq(TerrainyPresets.save_node("old mesa", field), OK, "saved")
	var popup := PopupMenu.new()
	PluginScript._populate_more_items(popup, false)
	t.check_eq(_menu_sections(popup)[-1], ["Project presets", [PluginScript.MORE_PRESET + "old mesa"]], "listed, without the built-ins")
	# Adding one owns the whole copy, so it is saved with the scene.
	var gen := make_generator()
	var copy := TerrainyPresets.instantiate_node("old mesa")
	StackSlots.place(History.new(), gen, copy, 0, gen, "add preset")
	t.check(copy.owner == gen and copy.get_child(0).owner == gen, "the preset and its children belong to the scene")
	TerrainyPresets.delete(TerrainyPresets.find(TerrainyPresets.KIND_FIELDS, "old mesa"))
	TerrainyPresets.project_dir = saved
	popup.free()
	field.free()
	gen.free()

func _shift_key(key: Key, physical := true) -> InputEventKey:
	var event := InputEventKey.new()
	event.pressed = true
	event.shift_pressed = true
	if physical:
		event.physical_keycode = key
	else:
		event.keycode = key
	return event

func test_shift_digits_pick_the_six_landforms_and_paths() -> void:
	var picked := []
	for key in [KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6]:
		picked.append(PluginScript._draw_hotkey(_shift_key(key)))
	t.check_eq(picked, ["Hill", "Mountain", "Island", "Road", "River", "Canyon"], "Shift+1..6")
	t.check_eq(PluginScript._draw_hotkey(_shift_key(KEY_4, false)), "Road", "the keycode stands in for a missing physical key")
	for key in [KEY_0, KEY_7, KEY_8, KEY_9, KEY_A, KEY_NONE]:
		t.check_eq(PluginScript._draw_hotkey(_shift_key(key)), "", "Shift+%s picks nothing" % OS.get_keycode_string(key))
	var plain := _shift_key(KEY_1)
	plain.shift_pressed = false
	t.check_eq(PluginScript._draw_hotkey(plain), "", "a plain digit stays the editor's view shortcut")
	var ctrl := _shift_key(KEY_1)
	ctrl.ctrl_pressed = true
	t.check_eq(PluginScript._draw_hotkey(ctrl), "", "another modifier is another shortcut")
	var released := _shift_key(KEY_1)
	released.pressed = false
	t.check_eq(PluginScript._draw_hotkey(released), "", "only the press counts")
	var echo := _shift_key(KEY_1)
	echo.echo = true
	t.check_eq(PluginScript._draw_hotkey(echo), "", "a held key does not toggle")
	t.check_eq(PluginScript._draw_hotkey(InputEventMouseMotion.new()), "", "not a key")
	var hotkeys := {}
	for row in DrawTool.KINDS:
		if row["hotkey"] != KEY_NONE:
			t.check(not hotkeys.has(row["hotkey"]), row["name"] + " has its own hotkey")
			hotkeys[row["hotkey"]] = row["name"]
	t.check_eq(hotkeys.size(), 6, "the other kinds have no hotkey yet")

# --- Live drawing ---------------------------------------------------------------------------------

func test_live_draw_reconfigures_one_node_to_match_a_fresh_one() -> void:
	var gen := build(make_generator())
	for kind in DrawTool.kinds_in(DrawTool.LANDFORM):
		var draft := _area(kind, Vector3(2, 0, -3))
		t.check(draft.is_live(), kind + " previews as terrain")
		var live := draft.create() as TerrainFieldNode
		gen.add_child(live)
		draft.configure(live, gen)
		var first := draft.state()
		# Keep dragging and change the height: the same node must end up where a new one would.
		draft.cursor = Vector3(2, 0, -3) + Vector3(9, 0, 2)
		draft.adjust(2)
		t.check(draft.state() != first, "the draft reports that it changed")
		draft.configure(live, gen)
		draft.configure(live, gen)
		var fresh := draft.make_node(gen) as TerrainFieldNode
		t.check_eq(live.region_size, fresh.region_size, kind + " footprint")
		t.check_almost_eq(live.profile_height, fresh.profile_height, kind + " height", 1e-5)
		t.check_eq(live.transform, fresh.transform, kind + " placement")
		for i in fresh.relief_layers.size():
			t.check_almost_eq(live.relief_layers[i].weight, fresh.relief_layers[i].weight,
				kind + " noise scales once, however often it is reconfigured", 1e-5)
		fresh.free()
		gen.remove_child(live)
		live.free()
		draft.reset()
		t.check(draft.points.is_empty() and draft.kind == kind, "reset keeps the tool for the next landform")
	var road := DrawTool.new("Road")
	road.add_point(Vector3(-10, 1, 0))
	road.add_point(Vector3(0, 2, 0))
	var before := road.state()
	var live_road := road.create() as TerrainFieldNode
	gen.add_child(live_road)
	road.configure(live_road, gen)
	road.cursor = Vector3(4, 0, 4)
	t.check_eq(road.state(), before, "a route's preview ignores the pointer between clicks")
	road.add_point(Vector3(10, 3, 5))
	t.check(road.state() != before, "but follows each placed point")
	road.configure(live_road, gen)
	var route := live_road.get_domain_path_node()
	t.check_eq(route.curve.point_count, 3, "the live route gains the point")
	for i in road.points.size():
		t.check(route.to_global(route.curve.get_point_position(i)).is_equal_approx(road.points[i]), "live point %d in world space" % i)
	gen.remove_child(live_road)
	live_road.free()
	t.check(not DrawTool.new("Hole").is_live() and not DrawTool.new("Scatter").is_live(), "secondary tools keep the outline preview")

## A drawable shape of [param kind] around [param center]: an area dragged out, or a short route.
func _shape(kind: String, center: Vector3) -> DrawTool:
	var draft := DrawTool.new(kind)
	_redraw(draft, center)
	return draft

func _redraw(draft: DrawTool, center: Vector3) -> void:
	if draft.is_route():
		draft.add_point(center + Vector3(-10, 0, 0))
		draft.add_point(center + Vector3(10, 0, 0))
	else:
		draft.add_point(center)
		draft.cursor = center + Vector3(10, 0, 0)

func _seeds(field: TerrainFieldNode) -> Array:
	var seeds := []
	for relief in field.relief_layers:
		seeds.append(relief.noise_seed)
	return seeds

func test_each_drawn_shape_gets_its_own_noise_seed() -> void:
	var gen := build(make_generator())
	var noisy := 0
	for kind in DrawTool.kinds_in(DrawTool.LANDFORM) + DrawTool.kinds_in(DrawTool.PATH):
		var template := TerrainyPresets.instantiate_builtin_field(kind.to_lower())
		var preset_seeds := _seeds(template)
		template.free()
		if preset_seeds.is_empty():
			continue
		noisy += 1
		var draft := _shape(kind, Vector3.ZERO)
		var live := draft.create() as TerrainFieldNode
		gen.add_child(live)
		draft.configure(live, gen)
		var first := _seeds(live)
		t.check(first != preset_seeds, kind + " does not repeat the preset's noise")
		t.check_eq(first[0], draft.shape_seed(), kind + " carries the draft's seed")
		draft.configure(live, gen)
		t.check_eq(_seeds(live), first, kind + ": dragging on keeps the seed")
		var placed := draft.make_node(gen) as TerrainFieldNode
		t.check_eq(_seeds(placed), first, kind + ": the placed node has the preview's seed, no pop on release")
		t.check(placed.relief_layers[0] != live.relief_layers[0], kind + ": preview and placed node own their relief")
		# The next shape of the same tool: reset() is what the plugin calls after placing or on Esc.
		var before := draft.state()
		draft.reset()
		_redraw(draft, Vector3.ZERO)
		t.check(draft.state() != before, kind + ": a new seed refreshes the preview")
		var second := draft.make_node(gen) as TerrainFieldNode
		t.check(_seeds(second) != first, kind + ": the next shape has another seed")
		t.check_eq(_seeds(placed), first, kind + ": and leaves the placed one alone")
		var other_tool := _shape(kind, Vector3.ZERO).make_node(gen) as TerrainFieldNode
		t.check(_seeds(other_tool) != _seeds(second), kind + ": picking the tool again does not repeat the last seed")
		for seeds in [first, _seeds(second), _seeds(other_tool)]:
			t.check(seeds[0] > 0 and seeds[0] < DrawTool.SEED_RANGE, kind + " seed is in the Reroll range")
		template = TerrainyPresets.instantiate_builtin_field(kind.to_lower())
		t.check_eq(_seeds(template), preset_seeds, kind + " preset is untouched")
		for node in [template, placed, second, other_tool]:
			node.free()
		gen.remove_child(live)
		live.free()
	t.check(noisy >= 4, "the noisy presets were covered (%d)" % noisy)
	# Kinds without relief draw as before.
	var road := _shape("Road", Vector3.ZERO).make_node(gen) as TerrainFieldNode
	t.check(road.relief_layers.is_empty(), "a road gains no relief")
	road.free()
	var hole := _area("Hole", Vector3.ZERO)
	var cut := hole.make_node(gen)
	t.check(cut is TerrainHoleNode, "non-field kinds are placed unchanged")
	cut.free()

## Total height difference between the surroundings of two points, sampled at the same offsets.
func _difference(gen: TerrainGenerator, a: Vector2, b: Vector2) -> float:
	var total := 0.0
	for x in range(-6, 7, 2):
		for z in range(-6, 7, 2):
			total += absf(h_at(gen, a.x + x, a.y + z) - h_at(gen, b.x + x, b.y + z))
	return total

func test_two_drawn_hills_are_not_clones() -> void:
	var gen := build(make_generator())
	var draft := _shape("Hill", Vector3(-16, 0, 0))
	var left := draft.make_node(gen) as TerrainFieldNode
	gen.add_child(left)
	draft.reset()
	_redraw(draft, Vector3(16, 0, 0))
	var right := draft.make_node(gen) as TerrainFieldNode
	gen.add_child(right)
	gen.rebuild_now()
	t.check(_difference(gen, Vector2(-16, 0), Vector2(16, 0)) > 0.05, "two hills of one size differ in their noise")
	# Control: with one seed they are the clones this used to draw.
	right.relief_layers[0].noise_seed = left.relief_layers[0].noise_seed
	gen.rebuild_now()
	t.check_almost_eq(_difference(gen, Vector2(-16, 0), Vector2(16, 0)), 0.0, "the same seed repeats the hill", 1e-3)

func test_an_area_drag_measures_on_the_centre_plane_not_on_the_growing_landform() -> void:
	var gen := build(make_generator())
	var cam := _camera_over(gen, Vector3.ZERO)
	var draft := DrawTool.new("Mountain")
	var somewhere := Vector3(1, 0, 1)
	draft.track(cam, cam.unproject_position(somewhere), somewhere)
	t.check_eq(draft.cursor, somewhere, "before the centre is down the pointer follows the terrain")
	draft.add_point(Vector3(0, 3, 0))
	var target := Vector3(6, 3, 0)
	# The terrain hit is on top of the mountain being drawn: far higher and nearer the camera.
	draft.track(cam, cam.unproject_position(target), Vector3(4, 30, 0))
	t.check(draft.cursor.is_equal_approx(target), "radius comes from the centre's plane (%s)" % draft.cursor)
	t.check_almost_eq(draft.footprint().x, 12.0, "so the footprint is stable", 0.01)
	var road := DrawTool.new("Road")
	road.add_point(Vector3.ZERO)
	road.track(cam, Vector2.ZERO, Vector3(4, 30, 0))
	t.check_eq(road.cursor, Vector3(4, 30, 0), "routes keep following the terrain")

# --- Stack slots: where a drawn node goes -----------------------------------------------------------

## Stands in for the editor's undo manager, which cannot be instantiated headless: the calls
## [method StackSlots.place] makes, recorded into a plain UndoRedo.
class History:
	var undo := UndoRedo.new()

	func create_action(action: String, merge: UndoRedo.MergeMode = UndoRedo.MERGE_DISABLE, _context: Object = null) -> void:
		undo.create_action(action, merge)

	func add_do_method(object: Object, method: StringName, ...args: Array) -> void:
		undo.add_do_method(Callable(object, method).bindv(args))

	func add_undo_method(object: Object, method: StringName, ...args: Array) -> void:
		undo.add_undo_method(Callable(object, method).bindv(args))

	func add_do_property(object: Object, property: StringName, value: Variant) -> void:
		undo.add_do_property(object, property, value)

	func add_undo_property(object: Object, property: StringName, value: Variant) -> void:
		undo.add_undo_property(object, property, value)

	func add_do_reference(object: Object) -> void:
		undo.add_do_reference(object)

	func commit_action(execute: bool = true) -> void:
		undo.commit_action(execute)

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			undo.free()

## Place [param draft] the way the plugin's _commit_draw() does: one undo step, in its slot.
func _draw(history: History, gen: TerrainGenerator, draft: DrawTool) -> TerrainComposableNode:
	var node := draft.make_node(gen)
	StackSlots.place(history, gen, node, draft.insert_index(gen), gen, "Terrainy: draw %s" % node.name)
	draft.reset()
	return node

func test_stack_slots_read_a_nodes_type_and_domain() -> void:
	var slots := StackSlots.Slot
	t.check(slots.NONE < slots.BASE and slots.BASE < slots.LANDFORM and slots.LANDFORM < slots.SCULPT
		and slots.SCULPT < slots.PATH and slots.PATH < slots.PAD and slots.PAD < slots.CUT_PLACE,
		"base, landforms, sculpting, paths, pads, then holes and scatter")
	var field := make_field()
	for blend in TerrainTypes.BlendMode.values():
		field.blend_mode = blend
		t.check_eq(StackSlots.slot_of(field), slots.LANDFORM, "a region field is a landform, whatever it blends with (%d)" % blend)
	field.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	t.check_eq(StackSlots.slot_of(field), slots.BASE, "a whole-terrain field is the base")
	field.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	t.check_eq(StackSlots.slot_of(field), slots.PATH, "a corridor is a path")
	field.enabled = false
	field.visible = false
	t.check_eq(StackSlots.slot_of(field), slots.PATH, "switched off, it keeps its place")
	field.free()
	var expected := {
		"field_global": slots.BASE, "heightmap": slots.BASE, "field_region": slots.LANDFORM,
		"field_corridor": slots.PATH, "smooth": slots.SCULPT, "roughen": slots.SCULPT, "terrace": slots.SCULPT,
		"clamp": slots.SCULPT, "remap": slots.SCULPT, "flatten": slots.PAD, "hole": slots.CUT_PLACE,
		"scatter": slots.CUT_PLACE, "group": slots.NONE, "paint": slots.NONE, "generator": slots.NONE,
	}
	for id in expected:
		var node := NodeFactory.create_node(id)
		t.check_eq(StackSlots.slot_of(node), expected[id], "gallery node '%s'" % id)
		node.free()
	var folder := Node3D.new()
	folder.add_child(TerrainyPresets.instantiate_builtin_field("road"))
	t.check_eq(StackSlots.slot_of(folder), slots.NONE, "a plain folder has no slot and is not looked into")
	folder.free()
	t.check_eq(StackSlots.slot_of(null), slots.NONE, "nothing has no slot")
	# What each Draw kind places: read from the node, not from the menu category.
	var drawn := {
		"Hill": slots.LANDFORM, "Mountain": slots.LANDFORM, "Island": slots.LANDFORM,
		"Road": slots.PATH, "River": slots.PATH, "Canyon": slots.PATH,
		"Smooth": slots.SCULPT, "Roughen": slots.SCULPT, "Flatten": slots.PAD,
		"Hole": slots.CUT_PLACE, "Scatter": slots.CUT_PLACE, "Region": slots.LANDFORM, "Corridor": slots.PATH,
	}
	var gen := build(make_generator())
	for row in DrawTool.KINDS:
		var kind: String = row["name"]
		var draft := _shape(kind, Vector3.ZERO)
		t.check_eq(draft.slot(), drawn.get(kind, -99), kind + " has its slot")
		var node := draft.make_node(gen)
		t.check_eq(StackSlots.slot_of(node), draft.slot(), kind + ": the placed node is in the slot the tool announced")
		node.free()
	t.check_eq(DrawTool.new("Nope").slot(), slots.NONE, "an unknown kind has no slot")

func test_a_hill_drawn_after_a_road_lands_below_it() -> void:
	var gen := build(make_generator())
	var history := History.new()
	var road := _draw(history, gen, _shape("Road", Vector3(0, 2, 0))) as TerrainFieldNode
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "the road is levelled to its grade", 0.01)
	var hills := _shape("Hill", Vector3.ZERO)
	t.check_eq(hills.placement_note(gen), "placed below Road", "the hint says where the hill will go")
	var hill := _draw(history, gen, hills) as TerrainFieldNode
	t.check_eq(gen.get_children(), [hill, road] as Array[Node], "the hill is placed in front of the road")
	t.check(hill.owner == gen and hill.get_parent() == gen, "as an owned child of the generator")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "so the road keeps its grade", 0.01)
	t.check(h_at(gen, 0, 7) > 0.3, "and the hill rises beside it (%.2f)" % h_at(gen, 0, 7))
	# Control: at the end of the list, where every drawn node used to go, it raises the road.
	gen.move_child(hill, -1)
	gen.rebuild_now()
	t.check(h_at(gen, 0, 0) > 2.5, "appended, the same hill buries the road (%.2f)" % h_at(gen, 0, 0))

func test_drawn_nodes_keep_the_slot_order_whatever_the_draw_order() -> void:
	var gen := build(make_generator())
	var history := History.new()
	var placed := {}
	var expected := {
		"road": ["road"],
		"hill": ["hill", "road"],
		"smooth": ["hill", "smooth", "road"],
		"flatten": ["hill", "smooth", "road", "flatten"],
		"road 2": ["hill", "smooth", "road", "road 2", "flatten"],
		"hole": ["hill", "smooth", "road", "road 2", "flatten", "hole"],
		"mountain": ["hill", "mountain", "smooth", "road", "road 2", "flatten", "hole"],
		"roughen": ["hill", "mountain", "smooth", "roughen", "road", "road 2", "flatten", "hole"],
		"scatter": ["hill", "mountain", "smooth", "roughen", "road", "road 2", "flatten", "hole", "scatter"],
		"river": ["hill", "mountain", "smooth", "roughen", "road", "road 2", "river", "flatten", "hole", "scatter"],
		"flatten 2": ["hill", "mountain", "smooth", "roughen", "road", "road 2", "river", "flatten", "flatten 2", "hole", "scatter"],
	}
	for step in expected:
		var kind: String = String(step).get_slice(" ", 0).capitalize()
		placed[step] = _draw(history, gen, _shape(kind, Vector3.ZERO))
		var order := []
		for child in gen.get_children():
			order.append(placed.find_key(child))
		t.check_eq(order, expected[step], "after drawing the " + step)
	t.check_eq(history.undo.get_history_count(), expected.size(), "one undo step per drawn node")
	# Within a slot the draw order is kept, and the last word goes: landforms, sculpting, paths, pads.
	t.check_eq(DrawTool.new("Scatter").placement_note(gen), "", "nothing to say about a node that goes last")
	t.check_eq(DrawTool.new("Smooth").placement_note(gen), "placed below %s" % placed["road"].name, "a Smooth will not blur the roads")
	t.check_eq(DrawTool.new("Canyon").placement_note(gen), "placed below %s" % placed["flatten"].name, "a path stays under the pads")

func test_a_pad_stays_flat_when_a_road_is_drawn_across_it() -> void:
	var gen := build(make_generator())
	var history := History.new()
	var pad := _draw(history, gen, _area("Flatten", Vector3(0, 3, 0)))
	var road := _draw(history, gen, _shape("Road", Vector3(0, 1, 0)))
	t.check_eq(gen.get_children(), [road, pad] as Array[Node], "the road goes below the pad")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "the pad is still level", 0.01)
	gen.move_child(road, -1)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 1.0, "appended, the road would cut through it", 0.05)

func test_drawing_leaves_siblings_without_a_slot_alone() -> void:
	var gen := make_generator()
	var folder := Node3D.new()
	folder.add_child(TerrainyPresets.instantiate_builtin_field("road"))
	var group := TerrainFieldGroup.new()
	var hill := make_field(4.0)
	var road := TerrainyPresets.instantiate_builtin_field("road")
	var tail := [Marker3D.new(), Node.new()]
	build(gen, [folder, hill, group, road] + tail)
	var before := gen.get_children()
	var history := History.new()
	var mountain := _draw(history, gen, _shape("Mountain", Vector3.ZERO))
	t.check_eq(mountain.get_index(), before.find(road), "in front of the first sibling of a higher slot")
	var others := gen.get_children()
	others.erase(mountain)
	t.check_eq(others, before, "no sibling moved")
	t.check_eq(folder.get_child_count(), 1, "and a folder is not looked into")
	var river := _draw(history, gen, _shape("River", Vector3.ZERO))
	t.check_eq(river.get_index(), gen.get_child_count() - 1, "nothing known is higher than a path here: it goes last, as before")
	t.check_eq(StackSlots.insert_index(gen, StackSlots.Slot.NONE), gen.get_child_count(), "a node without a slot is appended")
	t.check_eq(StackSlots.insert_index(gen, StackSlots.Slot.BASE), before.find(hill), "a base goes below the first landform, past the folder")
	t.check(StackSlots.sibling_above(gen, StackSlots.Slot.BASE) == hill and StackSlots.sibling_above(gen, StackSlots.Slot.CUT_PLACE) == null,
		"the sibling a new node goes in front of")
	# Only siblings count: a generator with nothing but unknown children appends.
	var bare := build(make_generator(), [TerrainFieldGroup.new(), Node3D.new()])
	t.check_eq(_draw(history, bare, _shape("Hill", Vector3.ZERO)).get_index(), 2, "appended after unknown siblings")

func test_undoing_a_draw_restores_the_tree() -> void:
	var gen := make_generator()
	var hill := make_field(4.0)
	var road := TerrainyPresets.instantiate_builtin_field("road")
	build(gen, [hill, TerrainFieldGroup.new(), road, Marker3D.new()])
	var before := gen.get_children()
	var history := History.new()
	var mountain := _draw(history, gen, _shape("Mountain", Vector3.ZERO))
	var after := gen.get_children()
	t.check_eq(after.find(mountain), 2, "placed in front of the road")
	t.check_eq(history.undo.get_history_count(), 1, "adding and moving are one undo step")
	t.check_eq(history.undo.get_current_action_name(), "Terrainy: draw Mountain", "named after the node")
	history.undo.undo()
	t.check_eq(gen.get_children(), before, "undo leaves the tree exactly as it was")
	t.check(mountain.get_parent() == null and is_instance_valid(mountain), "the node is out of the tree, kept for redo")
	history.undo.redo()
	t.check_eq(gen.get_children(), after, "redo puts it back in the same place")
	t.check(mountain.owner == gen, "owned again, so it is saved with the scene")
	# A route brings its Path3D along: it is owned too, and leaves with the field.
	var river := _draw(history, gen, _shape("River", Vector3.ZERO)) as TerrainFieldNode
	t.check(river.get_domain_path_node().owner == gen, "the route of a drawn path is owned")
	history.undo.undo()
	history.undo.undo()
	t.check_eq(gen.get_children(), before, "two undos, two nodes gone")
	t.check(not history.undo.has_undo(), "and nothing else was recorded")

## Heights around the origin, for comparing two builds.
func _heights(gen: TerrainGenerator) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	for x in range(-12, 13, 3):
		for z in range(-12, 13, 3):
			out.append(h_at(gen, x, z))
	return out

func test_the_live_preview_sits_where_the_node_is_placed() -> void:
	var gen := make_generator()
	var base := make_field(1.0)
	base.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	var road := TerrainyPresets.instantiate_builtin_field("road")
	var smooth := TerrainSmoothModifier.new()
	var pad := TerrainFlattenModifier.new()
	pad.position = Vector3(0, 1.5, 6)
	build(gen, [base, make_field(3.0, Vector2(24, 24)), smooth, road, pad, TerrainHoleNode.new()])
	var history := History.new()
	var below := {"Hill": smooth, "Mountain": smooth, "Island": smooth, "Road": pad, "River": pad, "Canyon": pad}
	for kind in below:
		var draft := _shape(kind, Vector3(0, 1, 0))
		t.check(draft.is_live(), kind + " previews as terrain")
		var before := gen.get_children()
		var expected: int = before.find(below[kind])
		t.check_eq(draft.insert_index(gen), expected, kind + " goes in front of " + below[kind].name)
		# What _sync_preview() does: add, configure, seat.
		var live := draft.create()
		gen.add_child(live)
		draft.configure(live, gen)
		t.check(draft.seat(live, gen), kind + ": the preview is moved off the end of the list")
		t.check_eq(live.get_index(), expected, kind + ": into the slot")
		t.check_eq(draft.insert_index(gen, live), expected, kind + ": the preview does not count itself")
		t.check(not draft.seat(live, gen), kind + ": once seated it stays")
		t.check_eq(draft.placement_note(gen, live), "placed below %s" % below[kind].name, kind + ": the hint names the sibling above, not the preview")
		gen.rebuild_now()
		var previewed := _heights(gen)
		# What _commit_draw() does: make the node, drop the preview, ask for the index, place.
		var node := draft.make_node(gen)
		gen.remove_child(live)
		live.free()
		t.check_eq(gen.get_children(), before, kind + ": dropping the preview leaves the siblings as they were")
		var index := draft.insert_index(gen)
		t.check_eq(index, expected, kind + ": preview index == commit index")
		StackSlots.place(history, gen, node, index, gen, "draw")
		t.check_eq(node.get_index(), expected, kind + ": placed where the preview was")
		gen.rebuild_now()
		t.check_eq(_heights(gen), previewed, kind + ": the terrain does not change on release")
		history.undo.undo()
		t.check_eq(gen.get_children(), before, kind + ": undone")
	# The plugin itself cannot be instantiated headless; pin that it takes exactly these steps.
	var source := FileAccess.get_file_as_string("res://addons/terrainy/plugin_terrainy.gd")
	var preview := source.get_slice("func _sync_preview()", 1).get_slice("\nfunc ", 0)
	t.check(preview.contains("_draft.seat(_preview, _generator)"), "the plugin seats its preview")
	var commit := source.get_slice("func _commit_draw()", 1).get_slice("\nfunc ", 0)
	var steps := ["_draft.make_node(_generator)", "_drop_preview()", "_draft.insert_index(_generator)", "_draft.reset()", "StackSlots.place("]
	var at := -1
	for step in steps:
		var found := commit.find(step)
		t.check(found > at, "the plugin's commit runs %s in order" % step)
		at = found
	t.check(not commit.contains("add_child"), "and adds the node nowhere else")

# --- Pads: a rectangular Flatten, turned the way it is dragged ---------------------------------------

## A Pad draft pressed at [param center] and dragged by [param drag] (x, z) on the ground.
func _pad(center: Vector3, drag: Vector2) -> DrawTool:
	var draft := DrawTool.new("Flatten")
	draft.add_point(center)
	draft.cursor = center + Vector3(drag.x, 0.0, drag.y)
	return draft

func test_pad_draft_sets_shape_size_height_and_direction() -> void:
	var gen := make_generator()
	gen.position = Vector3(12, 6, 1)
	build(gen)
	var center := Vector3(16, 14, 3)
	var draft := _pad(center, Vector2(3, 4))
	t.check_eq(DrawTool.category_of("Flatten"), DrawTool.SCULPT, "Flatten is a Sculpt tool")
	t.check_eq(DrawTool.kind_info("Flatten")["hotkey"], KEY_NONE, "without a hotkey")
	t.check(draft.can_adjust(), "Shift+wheel is the pad's width, before and during the drag")
	var pad := draft.make_node(gen) as TerrainFlattenModifier
	gen.add_child(pad)
	t.check_eq(String(pad.name), "Flatten", "named for what it is")
	t.check_eq(pad.footprint_shape, TerrainTypes.RegionShape.RECTANGLE, "a rectangle")
	t.check_eq(pad.target_mode, TerrainFlattenModifier.TargetMode.NODE_HEIGHT, "level at its own height")
	t.check(pad.global_position.is_equal_approx(center), "which is where the drag started (%s)" % pad.global_position)
	t.check_almost_eq(pad.resolve_target_world_y(), 14.0, "so the target is the clicked height", 1e-4)
	t.check_almost_eq(pad.position.y, 8.0, "8 m above the terrain's own zero", 1e-4)
	t.check(pad.footprint_size.is_equal_approx(Vector2(10.0 * DrawTool.PAD_ASPECT, 10.0)),
		"the drag is half the length, the width a share of it (%s)" % pad.footprint_size)
	t.check_almost_eq(absf(pad.global_transform.basis.z.dot(Vector3(0.6, 0, 0.8))), 1.0, "the length lies along the drag", 1e-4)
	t.check_almost_eq(pad.global_transform.basis.y.dot(Vector3.UP), 1.0, "and the pad stays upright", 1e-4)
	t.check_almost_eq(draft.pad_yaw(), atan2(3.0, 4.0), "37 degrees from north", 1e-5)
	t.check_almost_eq(_pad(center, Vector2(-3, -4)).pad_yaw(), draft.pad_yaw(), "dragging the other way is the same rectangle", 1e-5)
	t.check_almost_eq(_pad(center, Vector2(5, 0)).pad_yaw(), _pad(center, Vector2(-5, 0)).pad_yaw(), "also straight east and west", 1e-5)
	# The embankment: the standard edge ramp, so the Inspector can show it as one number.
	t.check_eq(pad.falloff.point_count, 3, "a three-point edge ramp")
	t.check_almost_eq(pad.falloff.get_point_position(1).x, DrawTool.PAD_EDGE, "the embankment takes a quarter of the way in", 1e-5)
	var other := draft.make_node(gen) as TerrainFlattenModifier
	t.check(other.falloff != pad.falloff, "each pad owns its falloff curve")
	other.free()
	# Shift+wheel: the width only.
	draft.adjust(1)
	t.check(draft.footprint().is_equal_approx(Vector2(11.0 * DrawTool.PAD_ASPECT, 10.0)), "one notch is 10 %% of width (%s)" % draft.footprint())
	var thin := _pad(center, Vector2(0, 0.6))
	for i in 20:
		thin.adjust(-1)
	t.check(thin.footprint().is_equal_approx(Vector2(DrawTool.MIN_AREA, 1.2)) and thin.can_finish(), "a pad is never too narrow to place")
	var off := _pad(center, Vector2(3, 4))
	off.cursor = Vector3.INF
	t.check_eq(off.make_node(gen), null, "an off-terrain release places nothing")

func test_pad_click_places_a_default_pad_and_repeats_the_last_dragged_one() -> void:
	var gen := build(make_generator())
	var center := Vector3(0, 2, 0)
	var cam := _camera_over(gen, center)
	var tool := DrawTool.new("Flatten")
	var press := cam.unproject_position(center)
	tool.track(cam, press, center)
	tool.add_point(tool.cursor)
	t.check(tool.can_finish(), "a click is enough for a pad")
	t.check(tool.footprint().is_equal_approx(Vector2(DrawTool.PAD_LENGTH * DrawTool.PAD_ASPECT, DrawTool.PAD_LENGTH)), "the default pad: 8 by 12 m")
	t.check_eq(tool.pad_yaw(), 0.0, "facing north")
	# A shaky click seen from far up: two pixels on screen are two metres on the ground, and it is
	# still a click. The ground position is set by hand, so the test does not depend on the size of
	# the viewport it runs in.
	tool.track(cam, press + Vector2(2, 1), Vector3.INF)
	tool.cursor = center + Vector3(2, 0, 1)
	t.check_almost_eq(tool.footprint().y, DrawTool.PAD_LENGTH, "2 m on the ground but 2 px on screen is not a drag", 1e-4)
	t.check_eq(tool.pad_yaw(), 0.0, "so the direction does not jump")
	tool.track(cam, press + Vector2(8, 0), Vector3.INF)
	tool.cursor = center + Vector3(0.3, 0, 0)
	t.check_almost_eq(tool.footprint().y, DrawTool.PAD_LENGTH, "and seen from close up, 8 px that are 0.3 m are not one either", 1e-4)
	# A drag: length and direction from the pointer, on the plane of the centre.
	var target := center + Vector3(7, 0, 10)
	tool.track(cam, cam.unproject_position(target), Vector3(7, 30, 10))
	t.check_almost_eq(tool.footprint().y, 2.0 * Vector2(7, 10).length(), "the drag is half the length", 0.05)
	t.check_almost_eq(rad_to_deg(tool.pad_yaw()), rad_to_deg(atan2(7.0, 10.0)), "turned the way it is dragged", 0.2)
	tool.track(cam, cam.unproject_position(target), Vector3(7, 30, 10), true)
	t.check_almost_eq(rad_to_deg(tool.pad_yaw()), 30.0, "Ctrl holds the direction to 15 degree steps", 1e-3)
	t.check_almost_eq(tool.footprint().y, 2.0 * Vector2(7, 10).length(), "and leaves the length alone", 0.05)
	var dragged := tool.make_node(gen) as TerrainFlattenModifier
	t.check_almost_eq(rad_to_deg(dragged.rotation.y), 30.0, "the placed pad is turned", 1e-3)
	# The next click repeats it; reset() is what the plugin calls after placing.
	tool.reset()
	tool.track(cam, press, center)
	tool.add_point(tool.cursor)
	var clicked := tool.make_node(gen) as TerrainFlattenModifier
	t.check(clicked.footprint_size.is_equal_approx(dragged.footprint_size), "a click repeats the size of the last dragged pad")
	t.check(clicked.transform.basis.is_equal_approx(dragged.transform.basis), "and its direction")
	t.check(clicked.position.is_equal_approx(center), "at the clicked spot and height")
	var fresh := DrawTool.new("Flatten")
	fresh.add_point(center)
	fresh.cursor = center
	t.check_almost_eq(fresh.footprint().y, DrawTool.PAD_LENGTH, "picking the tool again starts from the default", 1e-5)
	# The outline the overlay draws is the footprint the node gets.
	var corners := tool.pad_corners(center, tool.footprint())
	t.check_eq(corners.size(), 5, "a closed rectangle")
	for i in 4:
		var local := clicked.transform.affine_inverse() * corners[i]
		t.check(Vector2(absf(local.x), absf(local.z)).is_equal_approx(clicked.footprint_size * 0.5), "outline corner %d is a corner of the pad" % i)
	dragged.free()
	clicked.free()

func test_a_drawn_pad_levels_its_turned_rectangle_and_stays_above_the_paths() -> void:
	var gen := build(make_generator())
	var history := History.new()
	# Dragged along the (+x, +z) diagonal: 28.3 m long, 8.8 m wide, level over the inner three quarters.
	var draft := _pad(Vector3(0, 5, 0), Vector2(10, 10))
	for i in 8:
		draft.adjust(-1)
	var pad := _draw(history, gen, draft) as TerrainFlattenModifier
	t.check_almost_eq(pad.footprint_size.x, 8.8, "the narrowed width", 0.05)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "level at the clicked height in the middle", 0.01)
	t.check_almost_eq(h_at(gen, 6, 6), 5.0, "and along the drag", 0.01)
	t.check_almost_eq(h_at(gen, -7, -7), 5.0, "on both sides of the centre", 0.01)
	t.check_almost_eq(h_at(gen, 6, -6), 0.0, "not across it: the rectangle really is turned", 0.01)
	t.check_almost_eq(h_at(gen, 0, 8), 0.0, "and not where the same pad would lie unturned", 0.01)
	var bank := h_at(gen, 9, 9)
	t.check(bank > 0.5 and bank < 4.5, "the embankment meets the ground past the level part (%.2f)" % bank)
	t.check_almost_eq(h_at(gen, 11, 11), 0.0, "and ends at the footprint", 0.01)
	# The grab tool points at the same turned footprint.
	t.check(GrabTool.coverage(pad, 6, 6) > 0.0 and GrabTool.coverage(pad, 6, -6) == 0.0, "the viewport grabs the pad by its turned footprint")
	# Control: the same pad dragged straight north.
	var straight := _pad(Vector3(0, 5, 0), Vector2(0, Vector2(10, 10).length()))
	for i in 8:
		straight.adjust(-1)
	var upright := straight.make_node(gen) as TerrainFlattenModifier
	t.check(upright.footprint_size.is_equal_approx(pad.footprint_size), "the direction does not change the size")
	pad.enabled = false
	gen.add_child(upright)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 8), 5.0, "unturned it levels along Z", 0.01)
	t.check_almost_eq(h_at(gen, 6, 6), 0.0, "and leaves the diagonal alone", 0.01)
	gen.remove_child(upright)
	upright.free()
	pad.enabled = true
	# A road drawn later goes below the pad, as below any Flatten.
	var road := _draw(history, gen, _shape("Road", Vector3(0, 1, 0)))
	t.check_eq(gen.get_children(), [road, pad] as Array[Node], "the road goes below the pad")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "the pad is still level", 0.01)
	t.check_almost_eq(h_at(gen, 6, -6), 0.0, "and nothing is levelled beside it", 0.2)
	t.check_eq(DrawTool.new("Canyon").placement_note(gen), "placed below Flatten", "the hint names the pad a path goes under")

# --- Grabbing landforms in the viewport ------------------------------------------------------------

const GrabTool = preload("res://addons/terrainy/editor/grab_tool.gd")

func _owned(gen: TerrainGenerator, field: TerrainFieldNode, field_name: String) -> TerrainFieldNode:
	field.name = field_name
	gen.add_child(field)
	field.owner = gen
	return field

func test_grab_points_at_the_smallest_landform_under_the_pointer() -> void:
	var gen := make_generator(64, 128.0)
	var mountain := _owned(gen, make_field(20.0, Vector2(60, 60)), "Mountain")
	var hill := _owned(gen, make_field(4.0, Vector2(10, 10), Vector3(12, 0, 12)), "Hill")
	var base := _owned(gen, make_field(1.0), "Base")
	base.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	var draft := DrawTool.new("Road")
	draft.add_point(Vector3(-40, 0, -20))
	draft.add_point(Vector3(40, 0, -20))
	var road := _owned(gen, draft.make_node(gen) as TerrainFieldNode, "Road")
	build(gen)
	var grab := GrabTool.new()
	grab.generator = gen
	t.check(grab.node_at(Vector3(12, 0, 12)) == hill, "the hill on the mountain's flank")
	t.check(grab.node_at(Vector3(-15, 0, 10)) == mountain, "the mountain elsewhere")
	t.check(grab.node_at(Vector3(0, 0, -20)) == road, "the road crossing the mountain")
	t.check(grab.node_at(Vector3(55, 0, 55)) == null, "bare ground: whole-terrain fields are not pointed at")
	t.check(grab.node_at(Vector3.INF) == null, "a miss")
	hill.enabled = false
	t.check(grab.node_at(Vector3(12, 0, 12)) == mountain, "a disabled landform is not there")
	hill.enabled = true
	hill.owner = null
	t.check(grab.node_at(Vector3(12, 0, 12)) == mountain, "the draw tool's unowned preview is never grabbed")
	hill.owner = gen
	t.check_almost_eq(GrabTool.coverage(hill, 12, 12), 1.0, "centre", 1e-5)
	t.check_almost_eq(GrabTool.coverage(hill, 14.5, 12), 0.5, "halfway to the edge", 1e-5)
	t.check_eq(GrabTool.coverage(hill, 18, 12), 0.0, "outside")
	t.check_almost_eq(GrabTool.coverage(road, 0, -20), 1.0, "on the centre line", 1e-3)
	t.check_eq(GrabTool.coverage(road, 0, -20 + road.domain_width), 0.0, "beside the road")
	hill.region_shape = TerrainTypes.RegionShape.RECTANGLE
	var ring := GrabTool.outline_of(hill)
	t.check_eq(ring.size(), 65, "closed outline")
	var square := true
	for p in ring:
		square = square and is_equal_approx(maxf(absf(p.x - 12.0), absf(p.z - 12.0)), 5.0)
	t.check(square, "a rectangle's outline runs along its sides")
	t.check_eq(GrabTool.outline_of(road).size(), GrabTool.route_of(road).size(), "a corridor is outlined by its route")
	t.check(GrabTool.area_of(road) < GrabTool.area_of(mountain), "a long road is still smaller than the mountain it crosses")

func test_grab_wheel_and_drag_write_the_fields_own_properties() -> void:
	var gen := make_generator(64, 128.0)
	var hill := _owned(gen, make_field(10.0, Vector2(20, 20), Vector3(5, 0, 5)), "Hill")
	var road := _owned(gen, TerrainyPresets.instantiate_builtin_field("road"), "Road")
	var river := _owned(gen, TerrainyPresets.instantiate_builtin_field("river"), "River")
	build(gen)
	t.check_almost_eq(GrabTool.nudged(hill, "height", 1)["profile_height"], 10.0 * GrabTool.STEP, "one notch up", 1e-5)
	t.check_almost_eq(GrabTool.nudged(hill, "height", -2)["profile_height"], 10.0 / GrabTool.STEP / GrabTool.STEP, "two down", 1e-5)
	t.check_eq(GrabTool.nudged(hill, "size", 1)["region_size"], Vector2(20, 20) * GrabTool.STEP, "size keeps the proportions")
	t.check(GrabTool.nudged(hill, "size", 1).size() == 1 and not GrabTool.nudged(hill, "size", 1).has("profile_height"), "and only the size")
	hill.profile_height = 0.0
	t.check_eq(GrabTool.nudged(hill, "height", 1)["profile_height"], 0.25, "a flat field can still be raised")
	t.check_eq(GrabTool.nudged(hill, "height", -1)["profile_height"], -0.25, "or sunk")
	hill.profile_height = 10.0
	var width := road.domain_width
	t.check_almost_eq(GrabTool.nudged(road, "height", 1)["domain_width"], width * GrabTool.STEP, "a road has no height: the wheel widens it", 1e-5)
	t.check(GrabTool.nudged(river, "height", 1)["profile_height"] < river.profile_height, "a river gets deeper")
	t.check(GrabTool.nudged(river, "size", 1).has("domain_width"), "and wider with the size wheel")
	t.check_eq(GrabTool.height_word(hill), "height", "hint names the hill wheel")
	t.check_eq(GrabTool.height_word(river), "depth", "a cut reads as depth")
	t.check_eq(GrabTool.height_word(road), "width", "a road reads as width")
	for route in [road, river]:
		gen.remove_child(route)
		route.free()
	# A drag slides the landform on the plane through the grabbed point.
	var cam := _camera_over(gen, Vector3(5, 0, 5))
	var grab := GrabTool.new()
	grab.generator = gen
	var grabbed := Vector3(7, 6, 5)
	grab._drag = {"node": hill, "press": cam.unproject_position(grabbed), "grab": grabbed,
		"origin": hill.global_position, "moving": false}
	grab._move(cam, cam.unproject_position(grabbed) + Vector2(2, 0))
	t.check_eq(hill.global_position, Vector3(5, 0, 5), "a couple of pixels is a click, not a drag")
	grab._move(cam, cam.unproject_position(Vector3(17, 6, -3)))
	t.check(hill.global_position.is_equal_approx(Vector3(15, 0, -3)), "moved by the pointer's ground distance, height untouched (%s)" % hill.global_position)
	gen.rebuild_now()
	t.check(h_at(gen, 15, -3) > 8.0 and h_at(gen, 5, 5) < 5.0, "the terrain follows")
	grab.cancel()
	t.check_eq(hill.global_position, Vector3(5, 0, 5), "Esc puts it back")
	t.check(not grab.is_dragging(), "and ends the drag")

# --- Grabbing pads, masked modifiers, holes and scatter patches -----------------------------------

## A grab tool with a selection of its own: outside the editor there is none to ask. The transform
## gizmo is scaled down with the viewport, which is 64 pixels wide in a headless run.
class Grab extends GrabTool:
	var selected: Array[Node] = []

	func _selected_nodes() -> Array[Node]:
		return selected

	func _gizmo_reach() -> float:
		return 4.0

	func _select(node: Node) -> void:
		selected = [node]

## A gallery node of [param id] in the scene below [param gen]. With a [param mask_size] it acts
## through a region mask of that size, the way a drawn Smooth or Scatter does.
func _placed(gen: TerrainGenerator, id: String, pos: Vector3, mask_size: Vector2 = Vector2.ZERO) -> TerrainComposableNode:
	var node := NodeFactory.create_node(id) as TerrainComposableNode
	node.position = pos
	if mask_size != Vector2.ZERO:
		var mask := TerrainMaskRegion.new()
		mask.size = mask_size
		if node is TerrainScatterNode:
			node.masks = [mask] as Array[TerrainMaskResource]
		else:
			node.mask = mask
	gen.add_child(node)
	node.owner = gen
	return node

func _mouse(button: MouseButton, pressed: bool, at: Vector2, shift: bool = false, ctrl: bool = false) -> InputEventMouseButton:
	var e := InputEventMouseButton.new()
	e.button_index = button
	e.pressed = pressed
	e.position = at
	e.shift_pressed = shift
	e.ctrl_pressed = ctrl
	return e

func _motion(at: Vector2, buttons: int = 0) -> InputEventMouseMotion:
	var e := InputEventMouseMotion.new()
	e.position = at
	e.button_mask = buttons
	return e

func _key(code: Key, ctrl: bool = false) -> InputEventKey:
	var e := InputEventKey.new()
	e.keycode = code
	e.physical_keycode = code
	e.pressed = true
	e.ctrl_pressed = ctrl
	return e

func test_grab_points_at_pads_masked_modifiers_holes_and_scatter() -> void:
	var gen := make_generator(64, 128.0)
	var pad := _placed(gen, "flatten", Vector3(-40, 3, -40)) as TerrainFlattenModifier
	pad.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	pad.footprint_size = Vector2(12, 8)
	var smooth := _placed(gen, "smooth", Vector3(40, 0, -40), Vector2(20, 20)) as TerrainSmoothModifier
	var terrace := _placed(gen, "terrace", Vector3(0, 0, 40), Vector2(16, 10)) as TerrainTerraceModifier
	var terrace_mask := terrace.mask as TerrainMaskRegion
	terrace_mask.shape = TerrainTypes.RegionShape.RECTANGLE
	terrace_mask.offset = Vector2(6, 0)
	var hole := _placed(gen, "hole", Vector3(-40, 0, 40)) as TerrainHoleNode
	hole.size = Vector3(6, 200, 10)
	var scatter := _placed(gen, "scatter", Vector3(40, 0, 40), Vector2(24, 24)) as TerrainScatterNode
	scatter.placement_scope = TerrainTypes.Space.GLOBAL
	# None of these has a footprint to point at.
	var everywhere := _placed(gen, "smooth", Vector3(0, 0, 0))
	var pinned := _placed(gen, "clamp", Vector3(0, 0, -40), Vector2(10, 10)) as TerrainClampModifier
	pinned.max_height = 100.0
	(pinned.mask as TerrainMaskRegion).relative_to_owner = false
	var sloped := _placed(gen, "remap", Vector3(0, 0, -10))
	sloped.mask = TerrainMaskSlope.new()
	var group := _placed(gen, "group", Vector3(20, 0, 0))
	var two_masks := _placed(gen, "scatter", Vector3(-20, 0, 0), Vector2(8, 8)) as TerrainScatterNode
	two_masks.masks = [two_masks.masks[0], TerrainMaskRegion.new()] as Array[TerrainMaskResource]
	build(gen)
	var grab := GrabTool.new()
	grab.generator = gen
	t.check(grab.node_at(Vector3(-40, 0, -40)) == pad, "a Flatten pad by its own footprint")
	t.check(grab.node_at(Vector3(-35, 0, -37)) == pad, "out to the corner of its rectangle")
	t.check(grab.node_at(Vector3(-40, 0, -35)) == null, "but not beside it")
	t.check(grab.node_at(Vector3(40, 0, -40)) == smooth, "a Smooth by its region mask")
	t.check(grab.node_at(Vector3(52, 0, -40)) == null, "which ends where the mask does")
	t.check(grab.node_at(Vector3(13, 0, 40)) == terrace, "a mask's offset moves the footprint")
	t.check(grab.node_at(Vector3(-3, 0, 40)) == null, "away from the node")
	t.check(grab.node_at(Vector3(-40, 0, 44)) == hole, "a hole by its opening")
	t.check(grab.node_at(Vector3(-36, 0, 40)) == null, "an ellipse, narrower than it is long")
	t.check(grab.node_at(Vector3(45, 0, 45)) == scatter, "a scatter patch by its one mask")
	for nowhere in [Vector3(0, 0, 0), Vector3(0, 0, -40), Vector3(0, 0, -10), Vector3(20, 0, 0), Vector3(-20, 0, 0)]:
		t.check(grab.node_at(nowhere) == null, "nothing to point at at %s" % nowhere)
	for node: TerrainComposableNode in [everywhere, pinned, sloped, group, two_masks]:
		t.check(GrabTool.region_of(node).is_empty(), "%s has no footprint" % node.name)
		t.check_eq(GrabTool.coverage(node, node.position.x, node.position.z), 0.0, "%s covers nothing" % node.name)
		t.check_eq(GrabTool.area_of(node), INF, "and %s never wins a pick" % node.name)
		t.check(GrabTool.outline_of(node).is_empty(), "nor has %s an outline" % node.name)
	t.check(GrabTool.mask_of(pinned) == null, "a mask that stays with the generator would not follow a drag")
	t.check(GrabTool.mask_of(smooth) == smooth.mask, "the mask that follows its node is its footprint")
	pad.mask = TerrainMaskRegion.new()
	t.check(GrabTool.mask_of(pad) == null and GrabTool.region_of(pad)["size"] == Vector2(12, 8), "a Flatten is its own footprint, even with a mask")
	pad.mask = null
	t.check_almost_eq(GrabTool.coverage(pad, -40, -40), 1.0, "a pad's centre", 1e-5)
	t.check_almost_eq(GrabTool.coverage(pad, -37, -40), 0.5, "halfway to its edge", 1e-5)
	t.check_almost_eq(GrabTool.coverage(terrace, 6, 40), 1.0, "a mask's centre is at its offset", 1e-5)
	t.check_almost_eq(GrabTool.area_of(pad), 96.0, "a pad's area", 1e-4)
	t.check_almost_eq(GrabTool.area_of(hole), 60.0, "a hole's area is its opening, not its depth", 1e-4)
	var ring := GrabTool.outline_of(pad)
	var on_edge := ring.size() == 65
	for p in ring:
		on_edge = on_edge and is_equal_approx(maxf(absf(p.x + 40.0) / 6.0, absf(p.z + 40.0) / 4.0), 1.0)
	t.check(on_edge, "a pad's outline runs along its footprint")
	terrace.rotation.y = PI / 2.0
	t.check(grab.node_at(Vector3(0, 0, 27)) == terrace and grab.node_at(Vector3(13, 0, 40)) == null,
		"the footprint turns with the node")
	terrace.rotation.y = 0.0
	terrace_mask.rotation = PI / 2.0
	t.check(grab.node_at(Vector3(6, 0, 47)) == terrace and grab.node_at(Vector3(13, 0, 40)) == null,
		"and with the mask's own rotation")
	pad.enabled = false
	t.check(grab.node_at(Vector3(-40, 0, -40)) == null, "a disabled pad is not there")
	pad.enabled = true
	pad.owner = null
	t.check(grab.node_at(Vector3(-40, 0, -40)) == null, "the draw tool's unowned preview is never grabbed")

## Collects engine errors, which do not fail a case on their own (the harness counts script errors).
class EngineErrors extends Logger:
	var seen: Array[String] = []

	func _log_error(_function: String, _file: String, _line: int, code: String, _rationale: String,
			_editor_notify: bool, _error_type: int, _backtraces: Array[ScriptBacktrace]) -> void:
		seen.append(code)

func test_grab_keeps_the_selected_node_under_its_modifiers() -> void:
	var gen := make_generator(64, 128.0)
	var mountain := _owned(gen, make_field(20.0, Vector2(100, 100)), "Mountain")
	var hill := _owned(gen, make_field(4.0, Vector2(40, 40), Vector3(20, 0, 20)), "Hill")
	var smooth := _placed(gen, "smooth", Vector3(18, 0, 18), Vector2(50, 50))
	var pad := _placed(gen, "flatten", Vector3(30, 6, 28)) as TerrainFlattenModifier
	pad.footprint_size = Vector2(8, 8)
	build(gen)
	var grab := Grab.new()
	grab.generator = gen
	var on_pad := Vector3(31, 0, 29)
	var stack := grab.nodes_at(on_pad)
	t.check_eq(stack, [pad, hill, smooth, mountain] as Array[TerrainComposableNode], "everything under the pointer, smallest first")
	t.check_eq(grab.nodes_at(Vector3(-30, 0, 0)), [mountain] as Array[TerrainComposableNode], "only the mountain elsewhere")
	t.check(grab.nodes_at(Vector3(60, 0, 60)).is_empty() and grab.nodes_at(Vector3.INF).is_empty(), "nothing on bare ground or on a miss")
	t.check(grab.node_at(on_pad) == pad, "a click selects the smallest")
	t.check(GrabTool.held(stack, null) == pad, "with nothing selected the smallest also gets drag and wheel")
	var errors := EngineErrors.new()
	OS.add_logger(errors)
	t.check(GrabTool.held(stack, gen) == pad, "and with the generator selected")
	OS.remove_logger(errors)
	t.check_eq(errors.seen, [], "without an engine error: this runs on every mouse move")
	t.check(GrabTool.held(stack, pad) == pad, "a selected pad is the pad")
	t.check(GrabTool.held(stack, hill) == hill, "the selected hill keeps the pointer under its pad")
	t.check(GrabTool.held(stack, smooth) == hill, "a landform still wins over a selected modifier it is smaller than")
	t.check(GrabTool.held(stack, mountain) == hill, "and over a selected landform: the hill on the mountain is as before")
	var above_hill: Array[TerrainComposableNode] = [pad, smooth, mountain]
	t.check(GrabTool.held(above_hill, smooth) == smooth, "a selected Smooth keeps the pointer under a pad")
	t.check(GrabTool.held(above_hill, mountain) == mountain, "the selected mountain is not lost under two modifiers")
	t.check(GrabTool.held([] as Array[TerrainComposableNode], hill) == null, "nothing under the pointer")
	t.check_eq(GrabTool.hint_of(pad), "Flatten · Click selects · Drag moves · Shift+wheel: height · Ctrl+wheel: size", "the hint of a pad")
	t.check_eq(GrabTool.hint_of(hill, pad), "Hill · Drag moves · Shift+wheel: height · Ctrl+wheel: size · Click selects Flatten",
		"the hint says when a click selects something else")
	t.check_eq(GrabTool.hint_of(hill, hill), "Hill · Click selects · Drag moves · Shift+wheel: height · Ctrl+wheel: size", "the hint of a landform is as before")
	t.check_eq(GrabTool.hint_of(pad, null, true), "Flatten · Dragging · Esc cancels", "the hint during a drag")
	# The same through the input events. The camera looks straight down on the pad.
	var cam := _camera_over(gen, Vector3(30, 0, 28))
	var history := History.new()
	grab.undo_redo = history
	var at := cam.unproject_position(on_pad)
	t.check(not grab.handle_input(cam, _motion(at), on_pad), "pointing is not taken from the editor")
	t.check(grab.hover == pad and grab.pointed == pad, "nothing selected: the pad is pointed at")
	grab.selected = [hill]
	grab.handle_input(cam, _motion(at), on_pad)
	t.check(grab.hover == hill and grab.pointed == pad, "hill selected: it holds the pointer, a click would select the pad")
	t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, true, at), on_pad), "a press on it is taken")
	t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, false, at), Vector3.INF), "and so is the release")
	t.check_eq(grab.selected, [pad] as Array[Node], "a click selects the pad on the hill")
	t.check_eq(history.undo.get_history_count(), 0, "and moves nothing")
	t.check_eq(hill.global_position, Vector3(20, 0, 20), "the hill stays")
	grab.selected = [hill]
	grab.handle_input(cam, _motion(at), on_pad)
	grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, true, at), on_pad)
	var to := cam.unproject_position(on_pad + Vector3(-10, 0, 5))
	t.check(grab.handle_input(cam, _motion(to, MOUSE_BUTTON_MASK_LEFT), Vector3.INF), "the drag is taken")
	grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, false, to), Vector3.INF)
	t.check(hill.global_position.is_equal_approx(Vector3(10, 0, 25)), "a drag on the pad moves the selected hill (%s)" % hill.global_position)
	t.check_eq(pad.global_position, Vector3(30, 6, 28), "not the pad")
	t.check_eq(grab.selected, [hill] as Array[Node], "which stays selected")
	t.check_eq(history.undo.get_history_count(), 1, "one undo step")
	history.undo.undo()
	t.check(hill.global_position.is_equal_approx(Vector3(20, 0, 20)), "undo puts the hill back")
	# With something else selected, the viewport is that node's.
	var light := OmniLight3D.new()
	gen.add_child(light)
	grab.selected = [light]
	grab.handle_input(cam, _motion(at), on_pad)
	t.check(grab.hover == null and grab.pointed == null, "nothing is pointed at while another kind of node is selected")
	# The selected pad's own origin is the transform gizmo's.
	grab.selected = [pad]
	var origin := cam.unproject_position(pad.global_position)
	grab.handle_input(cam, _motion(origin), Vector3(30, 0, 28))
	t.check(grab.hover == pad, "the selected pad is pointed at")
	t.check(not grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, true, origin), Vector3(30, 0, 28)), "a press on the transform gizmo is left alone")
	t.check(not grab.is_dragging(), "and starts no drag")

func test_grab_wheel_and_drag_write_the_modifiers_own_properties() -> void:
	var gen := make_generator(64, 128.0)
	var pad := _placed(gen, "flatten", Vector3(10, 6, 10)) as TerrainFlattenModifier
	pad.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	pad.footprint_size = Vector2(12, 12)
	var smooth := _placed(gen, "smooth", Vector3(-40, 0, -40), Vector2(20, 10)) as TerrainSmoothModifier
	var terrace := _placed(gen, "terrace", Vector3(-40, 0, 0), Vector2(10, 10)) as TerrainTerraceModifier
	var clamp := _placed(gen, "clamp", Vector3(-40, 0, 40), Vector2(10, 10)) as TerrainClampModifier
	var remap := _placed(gen, "remap", Vector3(0, 0, -40), Vector2(10, 10)) as TerrainRemapModifier
	var hole := _placed(gen, "hole", Vector3(40, 0, -40)) as TerrainHoleNode
	var scatter := _placed(gen, "scatter", Vector3(40, 0, 40), Vector2(10, 10)) as TerrainScatterNode
	scatter.placement_scope = TerrainTypes.Space.GLOBAL
	build(gen)
	var step := GrabTool.STEP
	# Flatten: Shift+wheel is the level it flattens to.
	t.check_eq(GrabTool.nudged(pad, "height", 1), {"global_position": Vector3(10, 6.25, 10)}, "a pad's height is its node's: one notch lifts it a quarter metre")
	t.check_eq(GrabTool.nudged(pad, "height", -2), {"global_position": Vector3(10, 5.5, 10)}, "two notches down")
	t.check_eq(GrabTool.nudged(pad, "size", 1), {"footprint_size": Vector2(12, 12) * step}, "Ctrl+wheel grows the footprint, and only that")
	t.check(GrabTool.nudge_target(pad, "size") == pad and GrabTool.nudge_target(pad, "height") == pad, "both on the pad itself")
	pad.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	pad.target_height = -1.0
	t.check_eq(GrabTool.nudged(pad, "height", 1), {"target_height": -0.75}, "an absolute target moves instead of the node")
	pad.target_mode = TerrainFlattenModifier.TargetMode.NODE_HEIGHT
	t.check_eq(GrabTool.height_word(pad), "height", "hint names the pad wheel")
	# Smooth: strength, never the blur radius.
	t.check(GrabTool.nudged(smooth, "height", 1).is_empty(), "a Smooth at full strength has nowhere to go")
	t.check_eq(GrabTool.nudged(smooth, "height", -1).keys(), ["strength"], "Shift+wheel on a Smooth is its strength, not its radius")
	t.check_almost_eq(GrabTool.nudged(smooth, "height", -1)["strength"], 1.0 - GrabTool.STRENGTH_STEP, "one notch weaker", 1e-6)
	t.check_eq(GrabTool.nudged(smooth, "height", -40)["strength"], 0.0, "down to nothing and no further")
	t.check_eq(GrabTool.nudged(smooth, "size", 1), {"size": Vector2(20, 10) * step}, "Ctrl+wheel sizes the mask and keeps its proportions")
	t.check(GrabTool.nudge_target(smooth, "size") == smooth.mask, "the size is written to the mask")
	t.check(GrabTool.nudge_target(smooth, "height") == smooth, "the strength to the node")
	t.check_eq(GrabTool.height_word(smooth), "strength", "hint names the Smooth wheel")
	# Terrace, Clamp, Remap.
	t.check_eq(GrabTool.nudged(terrace, "height", 1), {"step_height": 4.0 * step}, "a Terrace gets taller steps")
	t.check_eq(GrabTool.height_word(terrace), "step height", "hint names the Terrace wheel")
	t.check_eq(GrabTool.nudged(clamp, "height", -1), {"max_height": 31.75}, "a Clamp's ceiling comes down")
	t.check_eq(GrabTool.height_word(clamp), "ceiling", "hint names the Clamp wheel")
	clamp.use_max = false
	t.check_eq(GrabTool.nudged(clamp, "height", 1), {"min_height": 0.25}, "without a ceiling it is the floor")
	t.check_eq(GrabTool.height_word(clamp), "floor", "and the hint says so")
	clamp.use_min = false
	t.check(GrabTool.nudged(clamp, "height", 1).is_empty() and GrabTool.height_word(clamp) == "", "a Clamp that clamps nothing has no wheel")
	remap.output_min = 2.0
	remap.output_max = 10.0
	var squeezed := GrabTool.nudged(remap, "height", -1)
	t.check_almost_eq(squeezed["output_max"] - squeezed["output_min"], 8.0 / step, "a Remap's relief shrinks", 1e-5)
	t.check_almost_eq(squeezed["output_max"] + squeezed["output_min"], 12.0, "around the middle of its output", 1e-5)
	t.check_eq(GrabTool.height_word(remap), "relief", "hint names the Remap wheel")
	for masked: TerrainModifier in [terrace, clamp, remap]:
		t.check_eq(GrabTool.nudged(masked, "size", -1), {"size": Vector2(10, 10) * pow(step, -1)}, "%s: Ctrl+wheel sizes the mask" % masked.name)
	# Hole and scatter patch: a size, no main effect.
	t.check_eq(GrabTool.nudged(hole, "size", 1), {"size": Vector3(8 * step, 200, 8 * step)}, "a hole gets wider, not deeper")
	t.check(GrabTool.nudged(hole, "height", 1).is_empty() and GrabTool.height_word(hole) == "", "and has no Shift+wheel")
	t.check_eq(GrabTool.hint_of(hole), "Hole · Click selects · Drag moves · Ctrl+wheel: size", "which its hint leaves out")
	t.check(GrabTool.nudge_target(scatter, "size") == scatter.masks[0] and GrabTool.nudged(scatter, "size", 1) == {"size": Vector2(10, 10) * step},
		"a scatter patch is sized by its mask")
	t.check(GrabTool.nudged(scatter, "height", 1).is_empty(), "and has no Shift+wheel either")
	var bare := NodeFactory.create_node("smooth") as TerrainSmoothModifier
	t.check(GrabTool.nudged(bare, "size", 1).is_empty(), "a modifier without a region mask has no size")
	bare.free()
	# Through the input events: pointing, the two wheels, a drag. The camera looks down on the pad.
	t.check_almost_eq(h_at(gen, 10, 10), 6.0, "the pad flattens the ground to its height", 0.05)
	var cam := _camera_over(gen, Vector3(10, 0, 10))
	var history := History.new()
	var grab := Grab.new()
	grab.generator = gen
	grab.undo_redo = history
	var on_pad := Vector3(14, 6, 7)
	var at := cam.unproject_position(on_pad)
	grab.handle_input(cam, _motion(at), on_pad)
	t.check(grab.hover == pad, "the pad is pointed at")
	for key in [_key(KEY_R), _key(KEY_DELETE), _key(KEY_D, true), _key(KEY_ESCAPE)]:
		t.check(not grab.handle_input(cam, key, Vector3.INF), "%s stays the editor's" % key.as_text())
	t.check(not grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_UP, true, at), Vector3.INF), "the plain wheel still zooms")
	t.check(not grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_UP, true, at, true, true), Vector3.INF), "and Shift+Ctrl+wheel is nobody's")
	for i in 3:
		t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_UP, true, at, true), Vector3.INF), "Shift+wheel is taken")
	t.check_eq(pad.global_position, Vector3(10, 6.75, 10), "three notches lift the pad")
	t.check_eq(history.undo.get_history_count(), 1, "in one undo step")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 10, 10), 6.75, "the terrain follows", 0.05)
	history.undo.undo()
	t.check_eq(pad.global_position, Vector3(10, 6, 10), "undo puts the pad back down")
	grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_DOWN, true, at, false, true), Vector3.INF)
	t.check_eq(pad.footprint_size, Vector2(12, 12) / step, "Ctrl+wheel shrinks the footprint")
	history.undo.undo()
	t.check_eq(pad.footprint_size, Vector2(12, 12), "and undoes")
	grab._nudge(smooth, "size", 2)
	t.check_eq((smooth.mask as TerrainMaskRegion).size, Vector2(20, 10) * pow(step, 2), "a mask's size is written to the mask")
	history.undo.undo()
	t.check_eq((smooth.mask as TerrainMaskRegion).size, Vector2(20, 10), "and undone on it")
	grab._nudge(smooth, "height", -2)
	t.check_almost_eq(smooth.strength, 1.0 - 2.0 * GrabTool.STRENGTH_STEP, "a Smooth's strength is written to the node", 1e-6)
	t.check_eq(smooth.radius, 3.0, "its radius is not touched")
	history.undo.undo()
	t.check_eq(smooth.strength, 1.0, "and undone")
	var version := history.undo.get_version()
	t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, true, at), on_pad), "a press on the pad is taken")
	t.check(grab.is_dragging(), "and starts a drag")
	t.check(grab.handle_input(cam, _key(KEY_ESCAPE), Vector3.INF) and not grab.is_dragging(), "Esc is taken only to cancel it")
	grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, true, at), on_pad)
	var to := cam.unproject_position(Vector3(-6, 6, 12))
	grab.handle_input(cam, _motion(to, MOUSE_BUTTON_MASK_LEFT), Vector3.INF)
	t.check(not grab.handle_input(cam, _key(KEY_R), Vector3.INF) and not grab.handle_input(cam, _key(KEY_D, true), Vector3.INF),
		"no other key is taken during a drag")
	t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_LEFT, false, to), Vector3.INF), "the release is taken")
	t.check(pad.global_position.is_equal_approx(Vector3(-10, 6, 15)), "the pad slides across the terrain and keeps its height (%s)" % pad.global_position)
	t.check_eq(history.undo.get_version(), version + 1, "one undo step for the drag")
	t.check_eq(history.undo.get_current_action_name(), "Terrainy: move Flatten", "named after the pad")
	t.check_eq(grab.selected, [pad] as Array[Node], "and the pad is selected")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -10, 15), 6.0, "the ground is flattened where the pad is now", 0.05)
	t.check_almost_eq(h_at(gen, 10, 10), 0.0, "and no longer where it was", 0.05)
	history.undo.undo()
	t.check(pad.global_position.is_equal_approx(Vector3(10, 6, 10)), "undo puts the pad back")
	# A hole has a size but no main effect: its Shift+wheel is not taken.
	var on_hole := Vector3(41, 0, -40)
	grab.selected = []
	grab.handle_input(cam, _motion(cam.unproject_position(on_hole)), on_hole)
	t.check(grab.hover == hole, "the hole is pointed at")
	t.check(not grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_UP, true, at, true), Vector3.INF), "Shift+wheel on a hole stays the editor's")
	t.check(grab.handle_input(cam, _mouse(MOUSE_BUTTON_WHEEL_UP, true, at, false, true), Vector3.INF), "Ctrl+wheel on it is taken")
	t.check_eq(hole.size, Vector3(8 * step, 200, 8 * step), "and widens the hole")
	history.undo.undo()
	t.check_eq(hole.size, Vector3(8, 200, 8), "in one undo step")
	# A masked modifier is dragged the same way: its mask follows the node.
	var on_smooth := Vector3(-36, 0, -40)
	grab._drag = {"node": smooth, "press": cam.unproject_position(on_smooth), "grab": on_smooth,
		"origin": smooth.global_position, "moving": false}
	grab._move(cam, cam.unproject_position(on_smooth + Vector3(30, 0, 20)))
	t.check(smooth.global_position.is_equal_approx(Vector3(-10, 0, -20)), "a Smooth slides too (%s)" % smooth.global_position)
	t.check(grab.node_at(Vector3(-10, 0, -20)) == smooth and grab.node_at(Vector3(-40, 0, -40)) == null, "and its footprint goes with it")
	grab.cancel()
	t.check_eq(smooth.global_position, Vector3(-40, 0, -40), "Esc puts it back")

# --- Roughen: the noise modifier in the editor ------------------------------------------------------

func _amounts(node: TerrainNoiseModifier) -> Array:
	var amounts := []
	for relief in node.relief_layers:
		amounts.append(relief.weight)
	return amounts

func test_roughen_is_drawn_as_a_patch_of_rocky_relief() -> void:
	var gen := build(make_generator(64, 128.0))
	var history := History.new()
	var draft := _shape("Roughen", Vector3(20, 0, -10))
	t.check_eq(draft.category(), DrawTool.SCULPT, "Roughen is a Sculpt tool")
	t.check(not draft.is_route() and not draft.is_live(), "dragged as an area, placed on release")
	var seed_drawn := draft.shape_seed()
	var rough := _draw(history, gen, draft) as TerrainNoiseModifier
	t.check(rough != null and rough.name == "Roughen", "it places a noise modifier named Roughen")
	t.check(rough.global_position.is_equal_approx(Vector3(20, 0, -10)), "at the centre of the drag")
	var mask := rough.mask as TerrainMaskRegion
	t.check(mask != null and mask.size == Vector2(20, 20) and mask.relative_to_owner, "acting inside a region mask of the dragged size")
	t.check_eq(Gizmos._area_mask(rough), mask, "which the gizmo's size handles edit")
	t.check_eq(Gizmos._effect_property(rough), "", "no effect handle: the amplitude is spread over the layers")
	t.check_eq(rough.relief_layers.size(), 1, "one relief layer to begin with")
	var relief := rough.relief_layers[0]
	var rocky := TerrainReliefSource.from_preset(NodeFactory.ROUGHEN_PRESET)
	t.check_eq(NoiseStack.style_of(relief.noise), NoiseStack.style_of(rocky.noise), "in the style of the rocky preset")
	t.check_almost_eq(relief.noise.frequency, rocky.noise.frequency, "at its feature size", 1e-9)
	t.check_eq(relief.weight, NodeFactory.ROUGHEN_AMOUNT, "at a modest amount")
	t.check(NodeFactory.ROUGHEN_AMOUNT < rocky.weight and rocky.weight == 5.0, "less than the preset's, which is left as it is")
	t.check(not relief.follow_profile, "and with no profile to follow")
	t.check_eq(relief.noise_seed, seed_drawn, "the layer carries the seed of this shape")
	t.check_eq(rough.strength, 1.0, "at full strength")
	t.check(rough._get_configuration_warnings().is_empty(), "without a scene-tree warning (%s)" % rough._get_configuration_warnings())
	# Two patches drawn in a row are not copies of each other: the noise is the node's own.
	_redraw(draft, Vector3(-30, 0, 30))
	var other := _draw(history, gen, draft) as TerrainNoiseModifier
	t.check(other.relief_layers[0] != relief and other.relief_layers[0].noise != relief.noise, "a second Roughen owns its layer and noise")
	t.check(other.relief_layers[0].noise_seed != relief.noise_seed, "and has a seed of its own")
	gen.rebuild_now()
	var differing := 0
	var moved := 0
	for offset in [Vector2(2, 1), Vector2(-3, 2), Vector2(4, -4), Vector2(-1, -5), Vector2(5, 3)]:
		var a := h_at(gen, 20 + offset.x, -10 + offset.y)
		var b := h_at(gen, -30 + offset.x, 30 + offset.y)
		moved += 1 if absf(a) > 0.01 else 0
		differing += 1 if absf(a - b) > 0.01 else 0
	t.check(moved >= 3, "the ground inside the patch is rough (%d of 5 probes)" % moved)
	t.check(differing >= 3, "and the two patches differ (%d of 5 probes)" % differing)
	t.check_eq(h_at(gen, 20, 10), 0.0, "the ground outside the patches is untouched")
	t.check_eq(h_at(gen, 0, 0), 0.0, "between them too")
	# Undo takes the patch out again.
	history.undo.undo()
	t.check(other.get_parent() == null and rough.get_parent() == gen, "undo removes the last patch only")
	# The Nodes dock makes the same node, without a mask: it then roughens everything below it.
	var bare := NodeFactory.create_node("roughen") as TerrainNoiseModifier
	t.check(bare != null and bare.mask == null and _amounts(bare) == [NodeFactory.ROUGHEN_AMOUNT], "the gallery's Roughen has the same layer and no mask")
	t.check(bare.relief_layers[0] != relief, "and layers of its own")
	bare.free()

func test_roughen_is_grabbed_like_the_other_masked_modifiers() -> void:
	var gen := make_generator(64, 128.0)
	var rough := _placed(gen, "roughen", Vector3(10, 0, 10), Vector2(20, 12)) as TerrainNoiseModifier
	var fine := TerrainReliefSource.new()
	fine.weight = -0.4
	rough.relief_layers = [rough.relief_layers[0], null, fine] as Array[TerrainReliefSource]
	build(gen)
	var step := GrabTool.STEP
	var layers := rough.relief_layers
	var first := layers[0]
	var noise := first.noise
	t.check_eq(GrabTool.height_word(rough), "roughness", "hint names the Roughen wheel")
	t.check_eq(GrabTool.hint_of(rough), "Roughen · Click selects · Drag moves · Shift+wheel: roughness · Ctrl+wheel: size", "the whole hint line")
	var rougher := GrabTool.nudged(rough, "height", 2)
	t.check_eq(rougher.keys(), ["relief_layers"], "Shift+wheel on a Roughen is the amount of its layers, not its strength")
	var scaled: Array[TerrainReliefSource] = rougher["relief_layers"]
	t.check_eq(scaled.size(), 3, "every slot is kept")
	t.check_almost_eq(scaled[0].weight, NodeFactory.ROUGHEN_AMOUNT * step * step, "two notches up", 1e-6)
	t.check_almost_eq(scaled[2].weight, -0.4 * step * step, "every layer by the same factor, sign kept", 1e-6)
	t.check(scaled[1] == null, "an empty slot stays empty")
	t.check(scaled[0] != first and scaled[0].noise != noise, "the layers and their noise are copies")
	t.check(first.weight == NodeFactory.ROUGHEN_AMOUNT and rough.relief_layers == layers, "the node is not touched until the step is committed")
	t.check_almost_eq(scaled[0].noise.frequency, noise.frequency, "the character of the noise is kept", 1e-9)
	t.check(GrabTool.nudge_target(rough, "height") == rough, "the layers are written to the node")
	t.check_eq(GrabTool.nudged(rough, "size", 1), {"size": Vector2(20, 12) * step}, "Ctrl+wheel sizes the mask")
	t.check(GrabTool.nudge_target(rough, "size") == rough.mask, "on the mask")
	var grab := Grab.new()
	grab.generator = gen
	var history := History.new()
	grab.undo_redo = history
	t.check(grab.node_at(Vector3(17, 0, 12)) == rough and grab.node_at(Vector3(17, 0, 20)) == null, "a Roughen is pointed at by its region mask")
	t.check_eq(StackSlots.slot_of(rough), StackSlots.Slot.SCULPT, "and sits with the Sculpt modifiers, below the paths")
	var probe := Vector2(13, 11)
	var before := h_at(gen, probe.x, probe.y)
	t.check(absf(before) > 0.005, "the probe is rough (%.3f)" % before)
	for i in 3:
		grab._nudge(rough, "height", 1)
	t.check_almost_eq(rough.relief_layers[0].weight, NodeFactory.ROUGHEN_AMOUNT * pow(step, 3), "three notches are written to the node", 1e-5)
	t.check_eq(history.undo.get_history_count(), 1, "in one undo step")
	t.check_eq(history.undo.get_current_action_name(), "Terrainy: roughness of Roughen", "named after what it changes")
	gen.rebuild_now()
	t.check(absf(h_at(gen, probe.x, probe.y)) > absf(before) * 1.1, "the terrain gets rougher")
	history.undo.undo()
	t.check(rough.relief_layers == layers and rough.relief_layers[0] == first and first.noise == noise, "undo restores the very layers that were there")
	t.check_eq(_amounts_or_null(rough), [NodeFactory.ROUGHEN_AMOUNT, null, -0.4], "with their amounts")
	gen.rebuild_now()
	t.check_eq(h_at(gen, probe.x, probe.y), before, "and the terrain is exactly as before")
	history.undo.redo()
	t.check_almost_eq(rough.relief_layers[0].weight, NodeFactory.ROUGHEN_AMOUNT * pow(step, 3), "redo applies the step again", 1e-5)
	history.undo.undo()
	# A stack with no amount has nothing to scale.
	var flat := NodeFactory.create_node("roughen") as TerrainNoiseModifier
	flat.relief_layers[0].weight = 0.0
	t.check(GrabTool.nudged(flat, "height", 1).is_empty(), "a Roughen without an amount has no wheel step")
	flat.relief_layers = [] as Array[TerrainReliefSource]
	t.check(GrabTool.nudged(flat, "height", 1).is_empty(), "nor has one without layers")
	flat.free()
	# A drag slides it, and its noise with it.
	var cam := _camera_over(gen, Vector3(10, 0, 10))
	var on_patch := Vector3(14, 0, 11)
	grab._drag = {"node": rough, "press": cam.unproject_position(on_patch), "grab": on_patch,
		"origin": rough.global_position, "moving": false}
	grab._move(cam, cam.unproject_position(on_patch + Vector3(-20, 0, 6)))
	t.check(rough.global_position.is_equal_approx(Vector3(-10, 0, 16)), "a Roughen slides across the terrain (%s)" % rough.global_position)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, probe.x - 20, probe.y + 6), before, "and takes its relief along", 1e-3)
	t.check_eq(h_at(gen, probe.x, probe.y), 0.0, "leaving flat ground behind")
	grab.cancel()
	t.check_eq(rough.global_position, Vector3(10, 0, 10), "Esc puts it back")

func _amounts_or_null(node: TerrainNoiseModifier) -> Array:
	var amounts := []
	for relief in node.relief_layers:
		amounts.append(relief.weight if relief else null)
	return amounts

func test_roughen_layer_edits_are_one_undo_step_each() -> void:
	var gen := make_generator(64, 128.0)
	var rough := _placed(gen, "roughen", Vector3(-8, 0, 6), Vector2(24, 24)) as TerrainNoiseModifier
	build(gen)
	var history := History.new()
	var original := rough.relief_layers
	var first := original[0]
	var noise := first.noise
	var probe := Vector2(-5, 8)
	var heights := [h_at(gen, probe.x, probe.y)]
	# The edits the Noise stack makes, each through the same commit as its widgets.
	var steps := [
		["amount", 3.0, "noise layer 1 amount"],
		["size", 12.0, "noise layer 1 size"],
		["style", "Lumpy", "change noise style"],
		["seed", 4711, "reroll noise"],
	]
	for step in steps:
		NoiseStack.commit(rough, NoiseStack.changed(rough.relief_layers, 0, step[0], step[1]), step[2], history)
		gen.rebuild_now()
		var h := h_at(gen, probe.x, probe.y)
		t.check(not heights.has(h), "%s changes the terrain" % step[2])
		heights.append(h)
	t.check_eq(history.undo.get_history_count(), steps.size(), "one undo step per edit")
	t.check(first.weight == NodeFactory.ROUGHEN_AMOUNT and first.noise == noise, "the first layer object was never edited in place")
	var edited := rough.relief_layers[0]
	t.check_eq([edited.weight, NoiseStack.style_of(edited.noise), edited.noise_seed], [3.0, "Lumpy", 4711], "the node holds the edited layer")
	t.check_almost_eq(NoiseStack.value_of(edited, "size"), 12.0, "at its new feature size", 1e-3)
	for i in range(steps.size() - 1, -1, -1):
		history.undo.undo()
		gen.rebuild_now()
		t.check_eq(h_at(gen, probe.x, probe.y), heights[i], "undoing '%s' restores the terrain exactly" % steps[i][2])
	t.check(rough.relief_layers == original and rough.relief_layers[0] == first and first.noise == noise,
		"after undoing everything the node holds its first layer object again")
	history.undo.redo()
	t.check_eq(rough.relief_layers[0].weight, 3.0, "redo applies an edit again")
	history.undo.undo()
	# A slider drag: successive commits under one label merge into one step.
	var count := history.undo.get_history_count()
	for amount in [1.6, 1.9, 2.4]:
		NoiseStack.commit(rough, NoiseStack.changed(rough.relief_layers, 0, "amount", amount), "noise layer 1 amount", history, true)
	t.check_eq(rough.relief_layers[0].weight, 2.4, "a drag ends on its last value")
	history.undo.undo()
	t.check(rough.relief_layers[0] == first, "and is undone in one step, back to the layer it started on")
	t.check(count == steps.size() and history.undo.get_history_count() == 1, "having made one history entry (the undone steps are dropped)")
	# Adding, reordering and removing layers.
	var added := NoiseStack.new_layer(rough, "Rolling")
	t.check_almost_eq(NoiseStack.value_of(added, "size"), NoiseStack.value_of(first, "size") / 3.0, "a further layer is a finer octave of the finest one", 1e-3)
	t.check_almost_eq(added.weight, NodeFactory.ROUGHEN_AMOUNT * 0.4, "and weaker", 1e-6)
	t.check(not added.follow_profile and added.noise_seed == first.noise_seed + 1, "with no profile to follow and a seed of its own")
	NoiseStack.commit(rough, [first, added] as Array[TerrainReliefSource], "add rolling noise", history)
	NoiseStack.commit(rough, NoiseStack.moved(rough.relief_layers, 1, -1), "reorder noise", history)
	t.check(rough.relief_layers[0] == added and rough.relief_layers[1] == first, "layers reorder")
	NoiseStack.commit(rough, NoiseStack.removed(rough.relief_layers, 0), "remove noise layer", history)
	t.check(rough.relief_layers.size() == 1 and rough.relief_layers[0] == first, "and are removed")
	for i in 3:
		history.undo.undo()
	t.check(rough.relief_layers.size() == 1 and rough.relief_layers[0] == first, "three undos later the stack is the first one")
	# The first layer of an empty stack is sized by the area the modifier acts in.
	rough.relief_layers = [] as Array[TerrainReliefSource]
	var fresh := NoiseStack.new_layer(rough, "Ridged")
	t.check_almost_eq(NoiseStack.value_of(fresh, "size"), 6.0, "a first layer spans a quarter of the mask", 1e-3)
	t.check_almost_eq(fresh.weight, 1.2, "at a twentieth of its width", 1e-6)
	t.check_eq(NoiseStack.extent_of(rough), 24.0, "the extent of a Roughen is its region mask")
	rough.mask = null
	t.check_eq(NoiseStack.extent_of(rough), 32.0, "or a default patch when it acts everywhere")
	var field := make_field()
	var smooth := TerrainSmoothModifier.new()
	t.check(NoiseStack.supports(rough) and NoiseStack.supports(field) and not NoiseStack.supports(smooth),
		"fields and noise modifiers have a noise stack, other modifiers have none")
	field.free()
	smooth.free()

# --- Create Terrain: the base picker ----------------------------------------------------------------

const BaseTerrain = preload("res://addons/terrainy/editor/base_terrain.gd")
const NOISE_BASES := ["Gentle", "Rolling", "Rocky"]

## Amount and feature size (m) of every layer of [param field], top to bottom.
func _layer_shapes(field: TerrainFieldNode) -> Array:
	var shapes := []
	for relief in field.relief_layers:
		shapes.append([relief.weight, snappedf(NoiseStack.value_of(relief, "size"), 0.01)])
	return shapes

## A terrain on [param base] with the generator settings of the tests, built. The heights of a
## base do not depend on the generator it was created with.
func _terrain_on(base: String, noise_seed: int = 7) -> TerrainGenerator:
	return build(make_generator(128, 256.0), [BaseTerrain.make_base(base, noise_seed)])

## Lowest and highest height and the mean step between samples 2 m apart, over the terrain.
func _relief_of(gen: TerrainGenerator) -> Dictionary:
	var lo := INF
	var hi := -INF
	var steps := 0.0
	var count := 0
	for z in range(-120, 121, 8):
		for x in range(-120, 120, 2):
			var h := h_at(gen, x, z)
			lo = minf(lo, h)
			hi = maxf(hi, h)
			steps += absf(h_at(gen, x + 2, z) - h)
			count += 1
	return {"lo": lo, "hi": hi, "step": steps / count}

func test_base_table_and_the_create_terrain_menu() -> void:
	t.check_eq(BaseTerrain.names(), ["Flat", "Gentle", "Rolling", "Rocky", "Heightmap"] as Array[String], "the bases, in menu order")
	t.check_eq(BaseTerrain.DEFAULT, "Flat", "a plain Create Terrain stays what it was: flat")
	for base in BaseTerrain.names():
		t.check(not String(BaseTerrain.base_info(base)["tooltip"]).is_empty(), base + " has a tooltip")
		t.check_eq(BaseTerrain.needs_source(base), base == "Heightmap", base + ": only a heightmap asks for a file")
	t.check(BaseTerrain.base_info("Nope").is_empty(), "an unknown base has no row")
	var popup := PopupMenu.new()
	var bases := PopupMenu.new()
	PluginScript._populate_create_items(popup, bases, true)
	t.check_eq(popup.item_count, 2, "Create Terrain and the list of bases")
	t.check_eq(popup.get_item_text(0), "Create Terrain", "the default is the first item: one click")
	t.check_eq(popup.get_item_metadata(0), BaseTerrain.DEFAULT, "and carries the default base")
	t.check(popup.get_item_submenu_node(0) == null and popup.get_item_submenu_node(1) == bases, "the bases are a submenu under it")
	t.check(not popup.is_item_disabled(0) and not popup.is_item_disabled(1), "both usable in an open scene")
	var listed := []
	for i in bases.item_count:
		if bases.is_item_separator(i):
			continue
		var base: String = bases.get_item_metadata(i)
		listed.append(base)
		t.check_eq(bases.get_item_tooltip(i), BaseTerrain.base_info(base)["tooltip"], base + " shows its tooltip")
		t.check_eq(bases.get_item_text(i), "Heightmap…" if base == "Heightmap" else base, base + " is labelled by its name")
	t.check_eq(listed, Array(BaseTerrain.names()), "every base is listed, identified by metadata")
	PluginScript._populate_create_items(popup, bases, false)
	t.check_eq([popup.item_count, listed.size()], [2, 5], "reopening the menu rebuilds it")
	t.check(popup.is_item_disabled(0) and popup.is_item_disabled(1), "without a scene nothing can be created")
	popup.free()

func test_each_base_creates_the_expected_nodes() -> void:
	var flat := BaseTerrain.make_terrain("Flat", 7)
	t.check(flat is TerrainGenerator and flat.get_child_count() == 0, "Flat is the generator alone")
	t.check(BaseTerrain.base_of(flat) == null and BaseTerrain.make_base("Flat", 7) == null, "with no Base node")
	var plain := NodeFactory.create_node("generator") as TerrainGenerator
	t.check_eq([flat.name, flat.terrain_size, flat.cell_size], [plain.name, plain.terrain_size, plain.cell_size], "the generator the Nodes dock adds")
	flat.free()
	plain.free()
	var expected := {
		"Gentle": [[3.0, 125.0]],
		"Rolling": [[10.0, 160.0]],
		"Rocky": [[6.0, 160.0], [5.0, 40.0]],
	}
	for base in NOISE_BASES:
		var gen := BaseTerrain.make_terrain(base, 7)
		t.check_eq(gen.get_child_count(), 1, base + ": the generator and one node")
		var ground := gen.get_child(0) as TerrainFieldNode
		t.check(ground != null and not ground is TerrainHeightmapNode, base + ": a field")
		t.check_eq(String(ground.name), "Base", base + ": named Base")
		t.check(BaseTerrain.base_of(gen) == ground, base + ": found as the base of its generator")
		t.check_eq(ground.domain_kind, TerrainTypes.DomainKind.WHOLE_TERRAIN, base + ": over the whole terrain")
		t.check_eq(StackSlots.slot_of(ground), StackSlots.Slot.BASE, base + ": in the base slot")
		t.check_eq([ground.blend_mode, ground.profile_height, ground.transform], [TerrainTypes.BlendMode.ADD, 0.0, Transform3D.IDENTITY],
			base + ": noise added to level ground, at the generator's origin")
		t.check_eq(_layer_shapes(ground), expected[base], base + ": amount and feature size of its layers")
		t.check_eq(_seeds(ground), range(7, 7 + ground.relief_layers.size()), base + ": seeded, one apart per layer")
		for relief in ground.relief_layers:
			t.check(relief.enabled and not relief.follow_profile and relief.resource_path.is_empty(),
				base + ": its layers are its own, with no profile to follow")
			t.check(NoiseStack.style_of(relief.noise) != NoiseStack.CUSTOM, base + ": each layer shows as a style in the Noise stack")
		var again := BaseTerrain.make_base(base, 7)
		t.check(again.relief_layers[0] != ground.relief_layers[0] and again.relief_layers[0].noise != ground.relief_layers[0].noise,
			base + ": two terrains share no layer")
		again.free()
		gen.free()
	var gentle := TerrainReliefSource.from_preset("gentle")
	t.check(gentle.weight == 3.0 and is_equal_approx(gentle.noise.frequency, 0.008) and gentle.noise_seed == 0
		and TerrainReliefSource.from_preset("rocky").follow_profile, "the relief presets are left as they ship")
	t.check_eq(_names_of_relief_presets(), ["dunes", "gentle", "rocky"], "and no preset was added for a base")
	# A heightmap base is a whole-terrain heightmap of the chosen image.
	var mapped := BaseTerrain.make_terrain("Heightmap", 7, "res://logo.png")
	var image := mapped.get_child(0) as TerrainHeightmapNode
	t.check(mapped.get_child_count() == 1 and image != null and BaseTerrain.base_of(mapped) == image, "Heightmap: the generator and a heightmap node")
	t.check_eq([String(image.name), image.source_path, image.domain_kind, image.blend_mode],
		["Base", "res://logo.png", TerrainTypes.DomainKind.WHOLE_TERRAIN, TerrainTypes.BlendMode.REPLACE], "named Base, of that image, over the whole terrain")
	t.check_eq(StackSlots.slot_of(image), StackSlots.Slot.BASE, "in the base slot")
	mapped.free()
	t.check(BaseTerrain.make_terrain("Heightmap", 7) == null, "no heightmap terrain without a file: nothing is made by halves")
	t.check(BaseTerrain.make_terrain("Nope", 7) == null, "nor one on an unknown base")
	var seeds := {}
	for i in 8:
		seeds[BaseTerrain.random_seed()] = true
	t.check(seeds.size() > 1 and not seeds.has(0), "a new terrain gets a seed of its own, never the presets' 0")

func _names_of_relief_presets() -> Array:
	return TerrainyPresets.list(TerrainyPresets.KIND_RELIEF) \
		.filter(func(e): return e["builtin"]).map(func(e): return e["name"])

func test_creating_a_terrain_is_one_undo_step_for_the_generator_and_its_base() -> void:
	for base in BaseTerrain.names():
		# A scene in the tree, as in the editor: a node that leaves it gives up its owner. Nothing is
		# built: the scene is gone again before a frame passes.
		var scene := Node3D.new()
		var light := DirectionalLight3D.new()
		scene.add_child(light)
		spawn(scene)
		var history := History.new()
		var gen := BaseTerrain.make_terrain(base, 7, "res://logo.png")
		var ground := BaseTerrain.base_of(gen)
		BaseTerrain.place(history, scene, gen, scene, base)
		t.check_eq(scene.get_children(), [light, gen] as Array[Node], base + ": the terrain is added after what is there")
		t.check_eq(gen.owner, scene, base + ": owned by the scene")
		t.check_eq(history.undo.get_history_count(), 1, base + ": one undo step")
		t.check_eq(gen.get_child_count(), 0 if base == "Flat" else 1, base + ": the generator and its base, nothing else")
		if base == "Flat":
			t.check(ground == null, "Flat creates only the generator")
			t.check_eq(history.undo.get_current_action_name(), "Terrainy: create terrain", "Flat: named as before")
		else:
			t.check(ground.get_parent() == gen and ground.owner == scene, base + ": the Base is under it and saved with the scene")
			t.check_eq(history.undo.get_current_action_name(), "Terrainy: create terrain (%s base)" % base.to_lower(), base + ": the step names the base")
		history.undo.undo()
		t.check_eq(scene.get_children(), [light] as Array[Node], base + ": undo removes everything")
		t.check(is_instance_valid(gen) and gen.get_parent() == null, base + ": the generator is kept for redo")
		t.check(ground == null or (is_instance_valid(ground) and ground.get_parent() == gen), base + ": with its base")
		t.check(not history.undo.has_undo(), base + ": nothing else was recorded")
		history.undo.redo()
		t.check_eq(scene.get_children(), [light, gen] as Array[Node], base + ": redo brings it back")
		t.check(gen.owner == scene and (ground == null or ground.owner == scene), base + ": owned again")
		# Under a selected node instead of the scene root.
		history.undo.undo()
		var folder := Node3D.new()
		scene.add_child(folder)
		var second := BaseTerrain.make_terrain(base, 8, "res://logo.png")
		BaseTerrain.place(history, folder, second, scene, base)
		t.check(second.get_parent() == folder and second.owner == scene, base + ": under the selected node, owned by the scene")
		history = null
		scene.free()

func test_the_bases_shape_the_terrain_as_named() -> void:
	var relief := {}
	for base in NOISE_BASES:
		var gen := _terrain_on(base)
		var warnings := []
		for w in BaseTerrain.base_of(gen)._get_configuration_warnings():
			warnings.append(w)
		t.check_eq(warnings, [], base + ": no scene-tree warning")
		relief[base] = _relief_of(gen)
		gen.queue_free()
	var limits := {"Gentle": 3.0, "Rolling": 10.0, "Rocky": 11.0}
	for base in NOISE_BASES:
		var r: Dictionary = relief[base]
		t.check(r["lo"] >= -limits[base] - 0.01 and r["hi"] <= limits[base] + 0.01,
			"%s stays within ±%.0f m (%.2f … %.2f)" % [base, limits[base], r["lo"], r["hi"]])
		t.check(r["hi"] - r["lo"] > limits[base] * 0.5, "%s has relief worth the name (%.2f m)" % [base, r["hi"] - r["lo"]])
	t.check(relief["Rolling"]["hi"] - relief["Rolling"]["lo"] > 1.5 * (relief["Gentle"]["hi"] - relief["Gentle"]["lo"]),
		"rolling ground rises and falls much more than gentle ground")
	t.check(relief["Rolling"]["step"] > 1.3 * relief["Gentle"]["step"],
		"and is steeper (%.3f vs %.3f m per 2 m)" % [relief["Rolling"]["step"], relief["Gentle"]["step"]])
	t.check(relief["Rocky"]["step"] > 2.0 * relief["Rolling"]["step"],
		"rocky ground is much rougher than rolling ground (%.3f vs %.3f m per 2 m)" % [relief["Rocky"]["step"], relief["Rolling"]["step"]])
	# The seed is the pattern: the same one gives the same ground, another one different ground.
	var a := _terrain_on("Rolling", 7)
	var b := _terrain_on("Rolling", 7)
	var c := _terrain_on("Rolling", 8)
	t.check_eq(_heights(a), _heights(b), "the same seed is the same ground")
	t.check(_heights(a) != _heights(c), "another seed is other ground")
	for gen in [a, b, c]:
		gen.queue_free()
	# A heightmap base spans the terrain, edge to edge, at its 0 to 64 m.
	var path := "user://terrainy_test_base_heightmap.exr"
	t.check_eq(make_ramp_image(Vector2i(65, 65), 1.0).save_exr(path, true), OK, "a heightmap file to start on")
	var mapped := build(make_generator(64, 256.0), [BaseTerrain.make_base("Heightmap", 0, path)])
	t.check_almost_eq(h_at(mapped, -128, -128), 0.0, "black is 0 m, at one corner of the terrain", 0.05)
	t.check_almost_eq(h_at(mapped, 128, 128), 64.0, "white is 64 m, at the opposite corner", 0.05)
	t.check_almost_eq(h_at(mapped, 0, 0), 32.0, "and the image is stretched over all of it", 0.2)
	mapped.queue_free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

func test_drawing_on_a_base_goes_above_it() -> void:
	var gen := _terrain_on("Rolling")
	var ground := BaseTerrain.base_of(gen)
	var history := History.new()
	var before := h_at(gen, 60, 60)
	var road := _draw(history, gen, _shape("Road", Vector3(0, 2, 0)))
	var hill := _draw(history, gen, _shape("Hill", Vector3.ZERO))
	var smooth := _draw(history, gen, _area("Smooth", Vector3.ZERO))
	var pad := _draw(history, gen, _area("Flatten", Vector3(40, 3, 40)))
	t.check_eq(gen.get_children(), [ground, hill, smooth, road, pad] as Array[Node], "the base stays at the bottom of the stack")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "a road cuts through the base to its grade", 0.01)
	t.check_almost_eq(h_at(gen, 40, 40), 3.0, "a pad levels it", 0.01)
	t.check_eq(h_at(gen, 60, 60), before, "and away from what was drawn the base is untouched")
	# A base added to a terrain that has landforms already goes below them.
	t.check_eq(StackSlots.insert_index(gen, StackSlots.Slot.BASE), 1, "a second base would go next to the first, below the hill")
	gen.queue_free()

## A whole-terrain base cannot be recomposed in a window: every edit of its noise is a full
## compose. What keeps a slider drag from costing one compose per tick is the rebuild request:
## it only marks the terrain as due, so any number of edits before the next compose are one compose.
func test_base_noise_edits_are_one_compose_and_one_undo_step_per_drag() -> void:
	var gen := _terrain_on("Rolling")
	var ground := BaseTerrain.base_of(gen)
	var history := History.new()
	var original := ground.relief_layers
	var before := _heights(gen)
	var id := gen.get_rebuild_id()
	# A slider drag in the Noise stack: one commit per tick, merged under one label.
	for amount in [10.5, 11.0, 12.5, 14.0, 16.0, 18.0, 20.0]:
		NoiseStack.commit(ground, NoiseStack.changed(ground.relief_layers, 0, "amount", amount), "noise layer 1 amount", history, true)
	t.check_eq(ground.relief_layers[0].weight, 20.0, "the drag ends on its last value")
	t.check(rebuild_of(gen).requested and gen.get_rebuild_id() == id, "seven ticks queued one rebuild and composed nothing yet")
	t.check(settle(gen), "the terrain settles")
	t.check_eq(gen.get_rebuild_id(), id + 1, "seven ticks cost one compose")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("full_composes", 0)), 1, "a full one: the base reaches the whole terrain")
	var raised := _heights(gen)
	var doubled := true
	for i in before.size():
		doubled = doubled and is_equal_approx(raised[i], before[i] * 2.0)
	t.check(doubled and raised != before, "which shows the last value: twice the amount, twice the relief")
	t.check_eq(history.undo.get_history_count(), 1, "and the drag is one undo step")
	history.undo.undo()
	t.check(ground.relief_layers == original, "undo puts the first stack back")
	t.check(settle(gen), "the terrain settles again")
	t.check_eq(gen.get_rebuild_id(), id + 2, "with one more compose")
	t.check_eq(_heights(gen), before, "to exactly the ground it started as")
	gen.queue_free()
