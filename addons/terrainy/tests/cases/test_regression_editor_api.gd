extends "res://addons/terrainy/tests/framework/test_case.gd"

## R11 deep regression: editor integration, public API, signals, bake/image export.
##
## Scope: plugin_terrainy.gd, editor/** (context menu, brush, gizmos, docks), api/**,
## gen/build/bake_exporter.gd, gen/build/gpu/**.
##
## What runs headless and what cannot (established by probes, see
## D:/Repos/Terrainy-audit/regression/editor-api.md):
##   * `EditorNode3DGizmo`, `EditorNode3DGizmoPlugin`, `EditorPlugin` and
##     `EditorContextMenuPlugin` are editor-only classes in Godot 4.7.2 ("Class can only be
##     instantiated by editor"), so the gizmo handle path and the context-menu popup are not
##     reachable here. Their *declared* surface is pinned from the script text instead, and the
##     interactive half is reported UNTESTABLE with the manual steps.
##   * `paint_dock.setup()` reaches `EditorInterface.get_editor_theme()` and instantiates
##     `EditorResourcePicker`, i.e. it raises script errors without an editor. Encoded as a skip.
##   * A wrong-arity signal connection is accepted by `connect()` and only fails inside `emit()`,
##     which the harness records as a script error -> a red suite. The arity contract is pinned
##     from `get_signal_list()` and from the connected callables' `get_argument_count()` instead.

const BrushTool = preload("res://addons/terrainy/editor/brush/brush_tool.gd")
const GizmoPlugin = preload("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")
const PluginScript = preload("res://addons/terrainy/plugin_terrainy.gd")
const ApiScript = preload("res://addons/terrainy/api/terrainy_api.gd")

# --- helpers --------------------------------------------------------------------------------

## Text of a script in the project (used to pin a surface that headless code cannot instantiate).
func _source(path: String) -> String:
	return FileAccess.get_file_as_string(path)

## All group-1 matches of [param pattern] in [param text].
func _matches(text: String, pattern: String) -> Array:
	var re := RegEx.new()
	re.compile(pattern)
	var out: Array = []
	for m in re.search_all(text):
		out.append(m.get_string(1) if m.get_group_count() > 0 else m.get_string())
	return out

## Call a static method dynamically, so a coroutine returns instead of being a parse error.
func _dyn(script, method: String, args: Array):
	return script.callv(method, args)

func _api_heights_all(field: Heightfield2D, value: float, tolerance: float = 1e-5) -> bool:
	for h in field.heights:
		if absf(h - value) > tolerance:
			return false
	return true

# --- 1. API surface -------------------------------------------------------------------------

func test_api_public_surface_matches_the_documented_contract() -> void:
	var src := _source("res://addons/terrainy/api/terrainy_api.gd")
	var names := _matches(src, "(?m)^static func ([a-zA-Z_0-9]+)\\(")
	var public_methods: Array = []
	for name in names:
		if not String(name).begins_with("_"):
			public_methods.append(name)
	t.check_eq(public_methods.size(), 17, "the facade exposes exactly 17 public statics")
	for want in ["register", "unregister", "get_terrains", "find_terrain_at", "get_height_at",
			"get_normal_at", "get_hole_at", "get_paint_at", "get_texture_blend_at", "get_fields_at",
			"sample_region", "sample_region_async", "get_painted_region_aabb", "is_rebuilding",
			"is_ready", "wait_for_settle", "get_diagnostics"]:
		t.check(public_methods.has(want), "%s is still public" % want)
	# The facade is read-only: every mutation goes through the node's exported properties.
	t.check(not src.contains("static func set_"), "no property mutator on the API (queries only)")
	t.check(names.has("_valid"), "the only non-public static is the validity guard")
	# Two coroutines: a synchronous caller cannot get a value out of them (documented GDScript rule).
	t.check(_matches(src, "(?m)^static func (.*)").size() >= 16, "signatures are static")
	t.check(src.contains("await wait_for_settle(terrain)"), "sample_region_async awaits the settle")

func test_api_public_methods_carry_a_doc_comment() -> void:
	var src := _source("res://addons/terrainy/api/terrainy_api.gd")
	var lines := src.split("\n")
	var undocumented: Array = []
	for i in lines.size():
		var line: String = lines[i]
		if not line.begins_with("static func "):
			continue
		var method := line.substr(12).split("(")[0]
		if method.begins_with("_"):
			continue
		# A doc comment is the `##` block immediately above the declaration.
		var j := i - 1
		var documented := false
		while j >= 0 and lines[j].strip_edges().begins_with("##"):
			documented = true
			j -= 1
		if not documented:
			undocumented.append(method)
	t.check_eq(undocumented.size(), 0, "every public method carries a doc comment (%s)" % str(undocumented))

func test_api_queries_on_a_settled_terrain() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(6, 100, 6)
	var layer := TerrainPaintLayer.new()
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator):
		g.base_height = 1.5
		g.texture_layers = [TerrainyTextureLayer.new(), TerrainyTextureLayer.new()])
	gen.add_child(layer)
	gen.add_child(hole)
	gen.add_child(make_field(4.0, Vector2(20, 20)))
	spawn(gen)
	gen.rebuild_now()
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(-20, 0, 10), 4.0, 2.0)])
	gen.rebuild_now()
	var gy: float = gen.global_position.y
	t.check_almost_eq(TerrainyAPI.get_height_at(gen, Vector3.ZERO), gy + 1.5 + 4.0, "height = y + base + field", 1e-3)
	t.check(TerrainyAPI.get_hole_at(gen, Vector3.ZERO), "hole reported at the centre")
	t.check(not TerrainyAPI.get_hole_at(gen, Vector3(20, 0, 20)), "solid away from the hole")
	t.check(TerrainyAPI.get_normal_at(gen, Vector3(8, 0, 0)).y > 0.5, "normal is up on a flat plate")
	t.check_almost_eq(TerrainyAPI.get_paint_at(gen, layer, Vector3(-20, 0, 10)), 2.0, "paint delta", 0.05)
	t.check(TerrainyAPI.get_fields_at(gen, Vector3.ZERO).size() == 1, "one field at the centre")
	t.check(TerrainyAPI.get_fields_at(gen, Vector3(28, 0, -28)).is_empty(), "no field outside its region")
	var blend := TerrainyAPI.get_texture_blend_at(gen, Vector3.ZERO)
	t.check(not blend.is_empty(), "texture blend weights are reported")
	var diag := TerrainyAPI.get_diagnostics(gen)
	t.check(diag.has("rebuild_id") and diag.has("gpu") and diag.has("stats"), "diagnostics shape")
	t.check_eq(TerrainyAPI.get_diagnostics(gen)["rebuild_id"], gen.get_rebuild_id(), "rebuild id is the node's")

func test_api_queries_never_rebuild_an_unsettled_terrain() -> void:
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator): g.base_height = 1.0)
	gen.add_child(make_field(4.0, Vector2(20, 20)))
	spawn(gen)
	var id_before: int = gen.get_rebuild_id()
	t.check(TerrainyAPI.is_rebuilding(gen), "a rebuild is queued right after _ready")
	t.check(not gen.has_terrain(), "nothing composed yet")
	t.check_almost_eq(TerrainyAPI.get_height_at(gen, Vector3.ZERO), 1.0, "unsettled: y + base_height")
	t.check(TerrainyAPI.get_fields_at(gen, Vector3.ZERO).is_empty(), "unsettled: no plan yet")
	t.check(not TerrainyAPI.get_hole_at(gen, Vector3.ZERO), "unsettled: no holes")
	t.check(TerrainyAPI.get_texture_blend_at(gen, Vector3.ZERO).is_empty(), "unsettled: no palette")
	t.check_eq(TerrainyAPI.get_painted_region_aabb(gen).size, Vector3.ZERO, "unsettled: empty paint AABB")
	t.check_eq(TerrainyAPI.get_diagnostics(gen)["rebuild_id"], id_before, "queries did not open a rebuild")
	t.check(TerrainyAPI.is_rebuilding(gen), "queries did not settle or cancel the rebuild")
	t.check(settle(gen), "the queued rebuild still completes after the queries")

func test_api_empty_plan_on_a_single_chunk_grid() -> void:
	var gen := build(make_generator(32, 32.0, func(g: TerrainGenerator): g.base_height = 0.75))
	t.check_eq(int(TerrainyAPI.get_diagnostics(gen)["chunks"]), 1, "degenerate grid: one chunk")
	var gy: float = gen.global_position.y
	t.check_almost_eq(TerrainyAPI.get_height_at(gen, Vector3.ZERO), gy + 0.75, "empty plan = base height", 1e-6)
	t.check(TerrainyAPI.get_fields_at(gen, Vector3.ZERO).is_empty(), "empty plan: no fields")
	t.check(not TerrainyAPI.get_hole_at(gen, Vector3.ZERO), "empty plan: no holes")
	t.check_eq(TerrainyAPI.get_painted_region_aabb(gen).size, Vector3.ZERO, "empty plan: no paint")
	t.check(TerrainyAPI.get_texture_blend_at(gen, Vector3.ZERO).is_empty(), "empty plan: no palette")
	var field: Heightfield2D = TerrainyAPI.sample_region(gen, Rect2(-16, -16, 32, 32), Vector2i(5, 5))
	t.check(_api_heights_all(field, gy + 0.75), "sample_region returns the base height everywhere")
	t.check(field.min_max().is_equal_approx(Vector2(gy + 0.75, gy + 0.75)), "min_max of a flat block")
	var one: Heightfield2D = TerrainyAPI.sample_region(gen, Rect2(0, 0, 8, 8), Vector2i(1, 1))
	t.check_eq(one.heights.size(), 1, "1x1 region does not divide by zero")
	t.check_eq(one.world_position(0, 0), Vector3(0, one.get_height(0, 0), 0), "1x1 sample position")

func test_api_out_of_bounds_and_misuse_inputs() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator):
		g.base_height = 2.0
		g.position = Vector3(4000, 0, 0)), [make_field(4.0, Vector2(20, 20))])
	var gy: float = gen.global_position.y
	t.check_almost_eq(TerrainyAPI.get_height_at(gen, Vector3(1000, 0, 1000)), gy + 2.0, "outside: y + base")
	t.check(TerrainyAPI.find_terrain_at(Vector3(99999, 0, 0)) == null, "no terrain far outside")
	t.check(TerrainyAPI.find_terrain_at(Vector3(4002, 0, 2)) == gen, "inside the terrain rect")
	# null / invalid terrain: every query must answer without crashing or triggering work.
	t.check(is_nan(TerrainyAPI.get_height_at(null, Vector3.ZERO)), "null: NAN")
	t.check_eq(TerrainyAPI.get_normal_at(null, Vector3.ZERO), Vector3.UP, "null: up")
	t.check_eq(TerrainyAPI.get_hole_at(null, Vector3.ZERO), false, "null: no hole")
	t.check(TerrainyAPI.get_fields_at(null, Vector3.ZERO).is_empty(), "null: no fields")
	t.check(TerrainyAPI.get_texture_blend_at(null, Vector3.ZERO).is_empty(), "null: no blend")
	t.check_eq(TerrainyAPI.get_painted_region_aabb(null), AABB(), "null: empty AABB")
	t.check_eq(TerrainyAPI.is_rebuilding(null), false, "null: not rebuilding")
	t.check(TerrainyAPI.get_diagnostics(null).is_empty(), "null: no diagnostics")
	var null_field: Heightfield2D = TerrainyAPI.sample_region(null, Rect2(0, 0, 4, 4), Vector2i(2, 2))
	t.check_eq(null_field.resolution, Vector2i(2, 2), "null terrain still reports the requested resolution")
	t.check_eq(null_field.heights.size(), 4, "and carries one sample per advertised resolution")
	t.check(is_nan(null_field.get_height(0, 0)), "the samples are NAN, like get_height_at(null)")
	t.check_eq(null_field.is_hole(1, 1), false, "and no sample claims a hole")
	# A paint layer of another generator is not this terrain's paint.
	var other := build(make_generator())
	var foreign := TerrainPaintLayer.new()
	other.add_child(foreign)
	t.check_almost_eq(TerrainyAPI.get_paint_at(gen, foreign, Vector3.ZERO), 0.0, "foreign layer: 0")
	t.check_almost_eq(TerrainyAPI.get_paint_at(gen, null, Vector3.ZERO), 0.0, "null layer: 0")

func test_heightfield2d_matches_get_height_at_at_samples() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 100, 8)
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.base_height = 0.5),
		[make_field(5.0, Vector2(30, 30)), hole])
	var rect := Rect2(-32, -32, 64, 64)
	var field: Heightfield2D = TerrainyAPI.sample_region(gen, rect, Vector2i(9, 9))
	t.check_eq(field.resolution, Vector2i(9, 9), "resolution honoured")
	t.check_eq(field.heights.size(), 81, "9x9 samples")
	t.check_eq(field.rect, rect, "rect kept")
	var worst := 0.0
	for y in 9:
		for x in 9:
			var world: Vector3 = field.world_position(x, y)
			worst = maxf(worst, absf(field.get_height(x, y) - TerrainyAPI.get_height_at(gen, world)))
			t.check(world.is_equal_approx(Vector3(rect.position.x + x * 8.0, field.get_height(x, y), rect.position.y + y * 8.0)),
				"sample (%d,%d) sits on the documented grid" % [x, y])
	t.check_almost_eq(worst, 0.0, "cell samples equal get_height_at", 1e-4)
	# Cell centres: a 17x17 block over the same rect lands exactly between the 9x9 samples.
	var fine: Heightfield2D = TerrainyAPI.sample_region(gen, rect, Vector2i(17, 17))
	var centre_worst := 0.0
	for y in 8:
		for x in 8:
			var world: Vector3 = fine.world_position(2 * x + 1, 2 * y + 1)
			centre_worst = maxf(centre_worst,
				absf(fine.get_height(2 * x + 1, 2 * y + 1) - TerrainyAPI.get_height_at(gen, world)))
	t.check_almost_eq(centre_worst, 0.0, "cell-centre samples equal get_height_at", 1e-4)
	# Hole flags travel with the block.
	t.check_eq(field.holes.size(), 81, "hole flags sized like the block")
	t.check_eq(field.is_hole(4, 4), true, "centre flagged as hole")
	t.check_eq(field.is_hole(0, 0), false, "corner is solid")
	# Image round trip is lossless (FORMAT_RF floats, no quantisation).
	var image := field.to_image()
	t.check(image != null and image.get_format() == Image.FORMAT_RF, "to_image is FORMAT_RF")
	t.check_eq(image.get_data(), field.heights.to_byte_array(), "to_image pixels equal the heights exactly")
	t.check_eq(image.get_size(), Vector2i(9, 9), "image resolution")
	t.check_almost_eq(field.min_max().y, 5.5, "min_max reports the composed maximum", 1e-4)
	# Clamped accessors keep their promise at the borders.
	t.check_eq(field.get_height(-3, 99), field.get_height(0, 8), "get_height clamps out of range")

func test_heightfield2d_default_object_is_unsafe() -> void:
	var empty := Heightfield2D.new()
	t.check_eq(empty.resolution, Vector2i.ZERO, "default resolution is zero")
	t.check(empty.to_image() == null, "to_image guards the empty block")
	t.check_eq(empty.min_max(), Vector2(INF, -INF), "min_max of an empty block is INF/-INF")
	# get_height(0, 0) on this object indexes clampi(0, 0, -1) = -1 and raises
	# "Out of bounds get index '-1'" (probe evidence in the report), which the harness would
	# count as a script error, so it is not called here.
	t.skip("KNOWN GAP: Heightfield2D.get_height()/is_hole() on a default-constructed field raise "
		+ "'Out of bounds get index -1' instead of a defined value; only to_image() is guarded")

func test_wait_for_settle_and_sample_region_async_contract() -> void:
	var gen := build(make_generator(32, 32.0, func(g: TerrainGenerator): g.base_height = 1.0))
	t.check_eq(_dyn(ApiScript, "wait_for_settle", [gen]), OK, "settled terrain returns OK")
	t.check_eq(_dyn(ApiScript, "wait_for_settle", [null]), ERR_INVALID_PARAMETER, "invalid terrain")
	var orphan := make_generator(32, 32.0)
	t.check_eq(_dyn(ApiScript, "wait_for_settle", [orphan]), ERR_INVALID_PARAMETER, "outside the tree")
	orphan.free()
	# A settled terrain lets sample_region_async run to completion without suspending.
	var async_field = _dyn(ApiScript, "sample_region_async", [gen, Rect2(-8, -8, 16, 16), Vector2i(3, 3)])
	t.check(async_field is Heightfield2D, "sample_region_async returns a block on a settled terrain")
	if async_field is Heightfield2D:
		t.check_eq((async_field as Heightfield2D).heights.size(), 9, "same resolution as sample_region")
	# A terrain that is still rebuilding can only answer through the timeout path (the wait itself
	# suspends; that half needs an `await`, see the report's UNTESTABLE row).
	var busy := make_generator(32, 32.0)
	spawn(busy)
	var err = _dyn(ApiScript, "wait_for_settle", [busy, -1.0])
	t.check_eq(err, ERR_TIMEOUT, "an unsettled terrain with a spent budget returns ERR_TIMEOUT")
	t.check(settle(busy), "and the rebuild still completes")

## An invalid terrain gives a block that honours its own contract: `resolution.x * resolution.y`
## samples, all NAN (the same answer `get_height_at(null)` gives), so a caller can tell "no terrain"
## from "terrain at height 0" and `get_height()` cannot raise "Out of bounds".
func test_sample_region_without_a_terrain_is_consistent() -> void:
	var block: Heightfield2D = TerrainyAPI.sample_region(null, Rect2(0, 0, 4, 4), Vector2i(3, 3))
	t.check_eq(block.resolution, Vector2i(3, 3), "resolution is set")
	t.check_eq(block.heights.size(), 9, "heights match the advertised resolution")
	t.check(is_nan(block.get_height(0, 0)), "get_height answers instead of raising")
	t.check(is_nan(block.get_height(2, 2)), "and does so for the far corner")
	t.check_eq(block.holes.size(), 0, "no hole flags are invented")

# --- 2. Signals -----------------------------------------------------------------------------

func test_signal_hub_arity_is_pinned() -> void:
	var hub := TerrainyAPI.signals
	var declared := {}
	var types := {}
	for s in hub.get_signal_list():
		declared[s["name"]] = (s["args"] as Array).size()
		types[s["name"]] = s["args"]
	t.check_eq(declared.get("region_changed", -1), 2, "region_changed(terrain, aabb)")
	t.check_eq(declared.get("terrain_added", -1), 1, "terrain_added(terrain)")
	t.check_eq(declared.get("terrain_removed", -1), 1, "terrain_removed(terrain)")
	var add_args: Array = types.get("terrain_added", [])
	t.check_eq(add_args.size(), 1, "one declared argument")
	if add_args.size() == 1:
		t.check_eq(int(add_args[0]["type"]), TYPE_OBJECT, "typed as an object")
		t.check(String(add_args[0]["class_name"]) == "TerrainGenerator", "typed as TerrainGenerator")
	# What would catch the 1-arg `parameters_changed` pitfall: the connected handler must not take
	# a different number of arguments than the signal declares. connect() accepts a mismatch and
	# only emit() fails, so the arity is pinned here instead of by triggering the error.
	var two := func(_terrain, _aabb): pass
	var one := func(_terrain): pass
	var bound: Callable = two.bind(null)
	t.check_eq(two.get_argument_count(), 2, "2-arg handler matches region_changed")
	t.check_eq(one.get_argument_count(), 1, "1-arg handler matches terrain_added/removed")
	t.check_eq(bound.get_argument_count(), 1, "bind() consumes an argument")
	hub.region_changed.connect(two)
	var connected_argc := -1
	for connection in hub.region_changed.get_connections():
		if connection["callable"] == two:
			connected_argc = (connection["callable"] as Callable).get_argument_count()
	hub.region_changed.disconnect(two)
	t.check_eq(connected_argc, 2, "the connected callable keeps the signal's arity")

func test_signal_hub_fires_once_per_event_and_never_per_frame() -> void:
	var hub := TerrainyAPI.signals
	t.check_eq(hub, TerrainyAPI.signals, "signals live on one statically reachable hub")
	t.check(hub != TerrainySignalHub.new(), "the hub is an instance, not a static singleton per call")
	# Registry events: exactly once per transition, never for a no-op.
	var added: Array = []
	var removed: Array = []
	var on_add := func(tt): added.append(tt)
	var on_remove := func(tt): removed.append(tt)
	hub.terrain_added.connect(on_add)
	hub.terrain_removed.connect(on_remove)
	var gen := build(make_generator())
	TerrainyAPI.register(gen)
	TerrainyAPI.register(null)
	t.check_eq(added.size(), 1, "a duplicate register emits nothing")
	tree.root.remove_child(gen)
	TerrainyAPI.unregister(gen)
	t.check_eq(removed.size(), 1, "a duplicate unregister emits nothing")
	tree.root.add_child(gen)
	hub.terrain_added.disconnect(on_add)
	hub.terrain_removed.disconnect(on_remove)
	# Region events: one per applied dirty region, and none for idle frames. A fresh generator is
	# used because a re-entered one cannot rebuild at all (see test_reentered_generator_is_detached).
	var region_gen := build(make_generator())
	var regions: Array = []
	var on_region := func(tt, aabb): regions.append([tt, aabb])
	hub.region_changed.connect(on_region)
	region_gen.force_rebuild()
	var pumps := 0
	while region_gen.is_rebuilding() and pumps < 4000:
		step(region_gen)
		pumps += 1
		OS.delay_usec(200)
	var chunks := int(region_gen.get_diagnostics()["chunks"])
	t.check(not region_gen.is_rebuilding(), "the forced rebuild finished")
	t.check_eq(regions.size(), chunks, "one region_changed per chunk of a full rebuild")
	var idle_before := regions.size()
	for i in 50:
		step(region_gen)
	t.check_eq(regions.size(), idle_before, "50 idle frames emit no region_changed")
	if regions.size() > 0:
		t.check(regions[0][0] == region_gen, "the signal carries the terrain")
		t.check((regions[0][1] as AABB).size.x > 0.0, "and a non-empty dirty AABB")
	hub.region_changed.disconnect(on_region)

func test_reentered_generator_revives() -> void:
	var gen := build(make_generator(32, 32.0))
	t.check(applier_of(gen).is_detached() == false, "a live generator owns its applier")
	t.check(applier_of(gen).scheduler != null, "and its scheduler")
	tree.root.remove_child(gen)
	t.check(applier_of(gen).is_detached(), "_exit_tree detaches the applier")
	t.check_eq(applier_of(gen).scheduler, null, "the scheduler reference is dropped")
	tree.root.add_child(gen)
	t.check(not applier_of(gen).is_detached(), "re-entry revives the applier")
	t.check(applier_of(gen).scheduler != null, "the scheduler and the LOD controller are rebuilt")
	t.check(TerrainyAPI.get_terrains().has(gen), "the re-entered generator is registered again")
	# The end-to-end half: a rebuild after re-entry used to raise
	# "Nonexistent function 'enqueue' in base 'Nil'" and never settle.
	gen.force_rebuild()
	t.check(settle(gen), "a re-parented generator rebuilds instead of freezing")
	t.check(is_finite(h_at(gen, 4, 4)), "and produces heights")

# --- 3. Editor tools ------------------------------------------------------------------------

func test_editor_debounce_coalesces_two_rapid_edits() -> void:
	t.check_eq(RebuildController.EDITOR_DEBOUNCE_MS, 150, "the documented editor debounce is 150 ms")
	var gen := build(make_generator())
	var rc = rebuild_of(gen)
	var id_before: int = int(gen.get_diagnostics()["rebuild_id"])
	# Outside the editor there is no debounce: a property edit is due immediately.
	var now := Time.get_ticks_msec()
	gen.base_height = 1.0
	t.check_in_range(float(rc.due_msec - now), 0.0, 2.0, "a game build does not debounce")
	t.check(rc.requested, "the edit queued a rebuild")
	step(gen)
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), id_before + 1, "one edit, one rebuild id")
	t.check(settle(gen), "settles")
	# Now simulate the editor window: two edits inside the 150 ms window must collapse into one
	# rebuild, and nothing may start before the deadline.
	id_before = int(gen.get_diagnostics()["rebuild_id"])
	gen.min_height = -100.0
	gen.max_height = 100.0
	t.check_eq(rc.requested, true, "both edits folded into one pending request")
	rc.due_msec = Time.get_ticks_msec() + RebuildController.EDITOR_DEBOUNCE_MS
	step(gen)
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), id_before, "nothing starts before the deadline")
	rc.due_msec = Time.get_ticks_msec() - 1
	step(gen)
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), id_before + 1, "both edits produce one rebuild")
	t.check(settle(gen), "the coalesced rebuild settles")
	step(gen)
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), id_before + 1, "no extra rebuild afterwards")

func test_brush_stroke_touches_only_the_target_layer() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator):
		g.texture_layers = [TerrainyTextureLayer.new(), TerrainyTextureLayer.new()]))
	var height_layer := TerrainPaintLayer.new()
	height_layer.name = "Sculpt"
	height_layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_DELTA
	var texture_layer := TerrainPaintLayer.new()
	texture_layer.name = "Texture0"
	texture_layer.kind = TerrainPaintLayer.PaintKind.TEXTURE
	texture_layer.texture_layer_index = 0
	gen.add_child(height_layer)
	gen.add_child(texture_layer)
	gen.rebuild_now()
	var cam := Camera3D.new()
	gen.add_child(cam)
	cam.global_position = Vector3(0, 40, 0.001)
	cam.look_at(Vector3.ZERO, Vector3.FORWARD)
	var brush = BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.layer = texture_layer  # deliberately the wrong kind for a height op
	brush.radius = 6.0
	brush.strength = 1.0
	brush.height_scale = 2.0
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.pressed = true
	press.position = cam.get_viewport().get_visible_rect().size * 0.5
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.pressed = false
	release.position = press.position
	t.check(brush.handle_input(cam, press), "press consumed")
	t.check(brush.handle_input(cam, release), "release consumed")
	t.check_eq(brush.layer, height_layer, "the op resolved a height-delta layer, not the texture layer")
	t.check(height_layer.has_data(), "the height layer received the stroke")
	t.check(not texture_layer.has_data(), "the texture layer is untouched")
	t.check(h_at(gen, 0, 0) > 1.5, "the stroke raised the terrain")
	t.check_eq(gen.get_paint_layers().size(), 2, "no extra layer was created")

func test_brush_finishes_on_target_or_tool_change() -> void:
	var first := build(make_generator())
	var second := build(make_generator())
	var brush := BrushTool.new()
	brush.generator = first
	brush.op = BrushStamp.StrokeOp.RAISE
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	brush._begin_stroke(Vector3.ZERO, false)
	var painted := brush.layer
	brush.generator = second
	t.check_eq(brush.last_stroke_grid, first.paint_layer_grid, "committed on the original canvas")
	t.check(painted.has_data(), "the first terrain keeps its stroke")
	t.check(brush.layer == null, "selection does not carry a layer across terrains")
	t.check(not brush.handle_input(null, release), "no stroke to release on the new terrain")
	t.check(second.get_paint_layers().is_empty(), "the new terrain is untouched")

	brush._begin_stroke(Vector3.ZERO, false)
	brush.op = -1
	brush.op = BrushStamp.StrokeOp.MASK
	t.check(not brush.handle_input(null, release), "reactivating cannot resume a previous stroke")

func test_brush_is_inert_without_a_generator() -> void:
	var brush = BrushTool.new()
	t.check_eq(brush.op, -1, "brush starts off")
	t.check(not brush.is_active(), "inactive without a generator")
	t.check_eq(brush.get_cursor(), Vector3.INF, "no cursor yet")
	var click := InputEventMouseButton.new()
	click.button_index = MOUSE_BUTTON_LEFT
	click.pressed = true
	t.check_eq(brush.handle_input(null, click), false, "input is not consumed")
	t.check_eq(brush.raycast(null, Vector2.ZERO), Vector3.INF, "raycast without a generator misses")
	brush.op = BrushStamp.StrokeOp.RAISE
	t.check(not brush.is_active(), "an op alone does not activate the tool")
	# There is no is_editor_hint() guard in the tool: it only stays out of a game build because
	# nothing instantiates it there (report row: PARTIAL).
	t.check(not Engine.is_editor_hint(), "this suite runs as a game build")
	t.check(not _source("res://addons/terrainy/editor/brush/brush_tool.gd").contains("is_editor_hint"),
		"the brush has no editor guard of its own")

func test_paint_dock_requires_an_editor_session() -> void:
	var src := _source("res://addons/terrainy/editor/panel/paint_dock.gd")
	t.check(src.contains("EditorInterface.get_editor_theme()"), "the dock reads the editor theme")
	t.check(src.contains("EditorResourcePicker.new()"), "and instantiates an editor-only control")
	t.skip("KNOWN GAP: paint_dock.setup() calls EditorInterface.get_editor_theme() and "
		+ "EditorResourcePicker.new(); headless that is 'Nonexistent function get_editor_theme' plus "
		+ "'Class EditorResourcePicker can only be instantiated by editor', followed by a null "
		+ "dereference in _sync_from_brush (paint_dock.gd:348). Needs a real editor session")

func test_context_menu_items() -> void:
	var src := _source("res://addons/terrainy/editor/context_menu.gd")
	var items := _matches(src, "add_context_menu_item\\(\"([^\"]+)\"")
	t.check_eq(items.size(), 3, "the scene-tree context menu names three items")
	t.check(items.has("Save as Terrainy Preset…"), "save-as-preset item")
	t.check(items.has("Isolate Terrain Preview"), "isolate-preview item")
	t.check(items.has("Show Whole Terrain"), "its way back")
	# The scene tree owns delete and duplicate.
	t.check(not src.contains("delete") and not src.contains("duplicate"), "no delete/duplicate items")
	t.skip("UNTESTABLE: EditorContextMenuPlugin is an editor-only class in 4.7.2, so _popup_menu() "
		+ "and both item callbacks need an open editor. Manual: right-click a TerrainFieldNode in the "
		+ "Scene tree -> both items must appear and toggle preview_isolate_node")

func test_gizmo_plugin_is_editor_only() -> void:
	var src := _source("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
	var handles := _matches(src, "enum Handle \\{ ([^}]+)\\}")
	t.check_eq(handles.size(), 1, "one handle enum")
	if handles.size() == 1:
		for id in ["SIZE_X", "SIZE_Z", "HEIGHT", "FALLOFF", "BASE_HEIGHT", "EDGE_A", "EDGE_B", "FIRST_GRADE"]:
			t.check(String(handles[0]).contains(id), "handle ID %s" % id)
	t.check(src.contains("node is TerrainGenerator or node is TerrainFieldNode"), "generator + field gizmos")
	t.check(src.contains("node is TerrainFlattenModifier") and src.contains("node is TerrainHoleNode"),
		"flatten + hole gizmos")
	# A handle drag may change a property or a curve point (and push an undo action) - never
	# bake or export a scene.
	t.check(not src.contains("bake_to_scene") and not src.contains("BakeExporter")
		and not src.contains("export_terrain"), "no gizmo path bakes or exports")
	for prop in ["\"region_size\"", "\"profile_height\"", "\"domain_falloff\"", "\"base_height\"",
			"\"target_height\"", "\"footprint_size\""]:
		t.check(src.contains(prop), "handle commits %s through the property" % prop)
	t.check(src.contains("undo_redo.create_action"), "a committed handle is one undo action")
	t.skip("UNTESTABLE: EditorNode3DGizmoPlugin cannot be instantiated outside the editor "
		+ "('Class can only be instantiated by editor'), so _set_handle/_commit_handle need an open "
		+ "editor. Manual: drag each handle, including the road edges and pins, and check one undo per drag")

func test_editor_plugin_entry_statics() -> void:
	t.check_eq(PluginScript._find_generator(null), null, "no generator for a null node")
	var box := Node3D.new()
	var gen := TerrainGenerator.new()
	var field := TerrainFieldNode.new()
	var deep := Node3D.new()
	box.add_child(gen)
	gen.add_child(field)
	field.add_child(deep)
	t.check_eq(PluginScript._find_generator(deep), gen, "walk up to the owning generator")
	t.check_eq(PluginScript._find_generator(field), gen, "from a composable node")
	t.check_eq(PluginScript._find_generator(box), null, "no generator above the root")
	t.check_eq(PluginScript._generators_in(box).size(), 1, "collects nested generators")
	var second := TerrainGenerator.new()
	field.add_child(second)
	t.check_eq(PluginScript._generators_in(box).size(), 2, "collects one level deeper as well")
	t.check_eq(PluginScript._generators_in(null).size(), 0, "null subtree is empty")
	var src := _source("res://addons/terrainy/plugin_terrainy.gd")
	for label in ["Create Terrain", "Draw…", "Bake to Scene", "More…", "Paint and brush"]:
		t.check(src.contains(label), "editor action '%s'" % label)
	var startup := src.get_slice("func _enter_tree()", 1).get_slice("func _exit_tree()", 0)
	t.check(not startup.contains("add_control_to_dock("), "no permanent Terrainy docks at startup")
	t.check(src.contains("add_node_3d_gizmo_plugin") and src.contains("add_context_menu_plugin"),
		"registers the gizmo and context-menu plugins")
	t.check_eq(_matches(src, "(?m)^\\s*add_control_to_dock\\(").size(), 1, "the paint dock remains available")
	t.check_eq(_matches(src, "(?m)^\\s*add_custom_type\\(").size(), 0, "no custom-type list to keep in sync")
	box.free()
	t.skip("UNTESTABLE: EditorPlugin cannot be instantiated outside the editor; _enter_tree(), "
		+ "the toolbar wiring and _handles()/_edit() need an open editor session")

# --- 4. Bake / image export -----------------------------------------------------------------

func test_bake_exporter_is_scene_only() -> void:
	var src := _source("res://addons/terrainy/gen/build/bake_exporter.gd")
	var funcs := _matches(src, "(?m)^static func ([a-zA-Z_0-9]+)\\(")
	t.check_eq(funcs.size(), 2, "one public export entry point plus the material helper")
	t.check(funcs.has("export_terrain"), "export_terrain is the entry point")
	t.check(not src.contains("Image."), "the baker writes no image")
	# The height/image export that the card describes lives on the generator and the API:
	t.check(_source("res://addons/terrainy/gen/terrain_generator.gd").contains("func get_final_image() -> Image:"),
		"the composed heightmap is exported by get_final_image()")
	t.check(_source("res://addons/terrainy/api/heightfield_2d.gd").contains("func to_image() -> Image:"),
		"Heightfield2D.to_image() exports a sampled block")

func test_composed_heights_round_trip_through_the_image() -> void:
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.base_height = 0.5),
		[make_field(5.0, Vector2(30, 30))])
	var final_map = gen.get_final_map()
	var image: Image = gen.get_final_image()
	t.check(image != null, "the composed map has an image")
	t.check_eq(image.get_format(), Image.FORMAT_RF, "FORMAT_RF (no 8-bit quantisation)")
	t.check_eq(image.get_size(), final_map.rect.size, "image size == grid samples")
	t.check_eq(image.get_data(), final_map.data.to_byte_array(),
		"pixels equal the composed heights exactly (0 LSB, the format is float32)")
	# Reading a texel back through the public query: world height = generator y + texel.
	var centre: int = int(final_map.rect.size.x / 2)
	var texel: float = image.get_pixel(centre, centre).r
	t.check_almost_eq(gen.global_position.y + texel, gen.get_height_at(Vector3.ZERO), "texel -> world height", 1e-4)
	# Exporting twice is idempotent.
	var again: Image = gen.get_final_image()
	t.check_eq(again.get_data(), image.get_data(), "a second export is byte identical")

func test_heightfield_image_has_no_normalisation_or_target_path() -> void:
	var gen := build(make_generator(32, 32.0, func(g: TerrainGenerator): g.base_height = 100.0),
		[make_field(5.0, Vector2(20, 20))])
	var field: Heightfield2D = TerrainyAPI.sample_region(gen, Rect2(-16, -16, 32, 32), Vector2i(5, 5))
	var image := field.to_image()
	var mm := field.min_max()
	t.check_almost_eq(mm.x, 100.2, "min is the world height, not 0", 0.5)
	t.check_almost_eq(mm.y, 105.2, "max is the world height, not 1", 0.5)
	t.check(image.get_pixel(2, 2).r > 100.0, "pixels are metres above the origin (no min/max normalisation)")
	# The doc comment promises "a single channel FORMAT_RF image of the heights" and nothing else:
	# there is no min/max normalisation, no filename and no output resolution parameter.
	var src := _source("res://addons/terrainy/api/heightfield_2d.gd")
	t.check(not src.contains("normalis") and not src.contains("normaliz"), "no normalisation code")
	t.check_eq(_matches(src, "(?m)^func to_image\\(([^)]*)\\)").size(), 1, "to_image takes no arguments")
	t.skip("GAP: no heightmap image export with min/max normalisation, a requested filename or an "
		+ "output resolution - to_image() returns a raw FORMAT_RF Image and the caller saves it. "
		+ "The bake dialog only offers *.tscn/*.scn")

func test_bake_to_scene_is_content_idempotent() -> void:
	var scatter := TerrainScatterNode.new()
	scatter.mesh = BoxMesh.new()
	scatter.density = 1.0
	var gen := build(make_generator(64, 64.0, func(g: TerrainGenerator): g.custom_material = StandardMaterial3D.new()),
		[make_field(5.0, Vector2(30, 30)), scatter])
	var path := "user://terrainy_r11_bake.tscn"
	t.check_eq(gen.bake_to_scene(path), OK, "first bake")
	var first := FileAccess.get_file_as_string(path)
	t.check_eq(gen.bake_to_scene(path), OK, "second bake")
	var second := FileAccess.get_file_as_string(path)
	t.check(first.length() > 0 and second.length() > 0, "both files were written")
	# Godot assigns fresh sub-resource ids and per-pack node unique_ids, so the bytes differ; the
	# content must not.
	var normalise := func(text: String) -> String:
		var out := text
		var patterns := [
			["id=\"[A-Za-z0-9]+_[a-z0-9]+\"", "id=\"*\""],
			["SubResource\\(\"[A-Za-z0-9]+_[a-z0-9]+\"\\)", "SubResource(\"*\")"],
			["unique_id=\\d+", "unique_id=*"],
		]
		for pair in patterns:
			var re := RegEx.new()
			re.compile(pair[0])
			out = re.sub(out, pair[1], true)
		return out
	t.check_eq(normalise.call(first), normalise.call(second), "identical content modulo resource ids")
	t.check_eq(first == second, false, "raw bytes differ (resource ids and unique_ids are re-generated)")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	# The file honours the requested name and lives where it was asked to live.
	var other := "user://terrainy_r11_bake_named.tscn"
	t.check_eq(gen.bake_to_scene(other), OK, "bake to a requested filename")
	t.check(FileAccess.file_exists(other), "the requested file exists")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(other))
	t.check_eq(gen.bake_to_scene("user://no_such_dir/bake.tscn") == OK, false, "an impossible path fails")

# --- 5. GPU path ----------------------------------------------------------------------------

# --- 6. Editor vs runtime -------------------------------------------------------------------

func test_runtime_build_ignores_editor_debounce_and_auto_update() -> void:
	t.check(not Engine.is_editor_hint(), "the suite runs as a game build")
	var gen := make_generator(32, 32.0, func(g: TerrainGenerator): g.auto_update = false)
	spawn(gen)
	t.check(gen.is_rebuilding(), "a game build always builds on _ready, even with auto_update off")
	t.check(settle(gen), "settles")
	t.check(gen.has_terrain(), "terrain exists")
	var id_before := int(gen.get_diagnostics()["rebuild_id"])
	gen.base_height = 4.0
	t.check(not rebuild_of(gen).requested, "after the first build auto_update=false ignores edits")
	t.check_eq(int(gen.get_diagnostics()["rebuild_id"]), id_before, "and does not rebuild")
	t.check_eq(bool(diagnostics_of(gen).warn_enabled), bool(gen.debug_diagnostics),
		"warnings are not force-enabled outside the editor")
	gen.debug_diagnostics = true
	t.check(bool(diagnostics_of(gen).warn_enabled), "the explicit switch still turns them on")
	# A manual rebuild is the documented escape hatch for auto_update=false.
	gen.force_rebuild()
	t.check(gen.is_rebuilding(), "force_rebuild() bypasses auto_update")
	t.check(settle(gen), "the manual rebuild settles")

func test_editor_only_paths_need_a_real_editor_session() -> void:
	var src := _source("res://addons/terrainy/gen/build/rebuild_controller.gd")
	t.check(src.contains("EDITOR_DEBOUNCE_MS if Engine.is_editor_hint()"),
		"the debounce is gated on is_editor_hint()")
	t.check_eq(RebuildController.EDITOR_DEBOUNCE_MS, 150, "and is 150 ms")
	var gen_src := _source("res://addons/terrainy/gen/terrain_generator.gd")
	t.check(gen_src.contains("_diagnostics.warn_enabled = debug_diagnostics or Engine.is_editor_hint()"),
		"warnings are force-enabled in the editor")
	t.check(gen_src.contains("if auto_update or not Engine.is_editor_hint():"),
		"auto_update=false suppresses the scene-load rebuild in the editor only")
	t.skip("UNTESTABLE: the is_editor_hint() == true branch (150 ms debounce, forced warnings, "
		+ "auto_update=false skipping the load rebuild) needs an open editor. Manual: open the demo, "
		+ "set auto_update off, save+reload -> no rebuild; drag a slider -> one rebuild after 150 ms")
