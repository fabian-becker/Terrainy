extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X10**: the editor lifecycle (`auto_update`, the 150 ms debounce, the
## `debug_*` flags, `preview_isolate_node`, the resample prompt, the scene-save paint hook, the
## undo action a stroke commits) × the tool surface (brush `radius` / `strength` / `height_scale` /
## `texture_index`, the gallery presets, bake, the scene round trip).
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x10.md (rows X10-01..X10-14) plus the eight
## bullets the card body names on top of it (X10-15..X10-21) and the binding-cap row X10-22.
##
## HOW THE EDITOR IS APPROXIMATED - read this before trusting a verdict
##   `Engine.is_editor_hint()` is **false** in this suite, so every editor branch is driven the only
##   way it can be: through the same gate with the clock and the flags the editor would supply, and
##   the editor-only residue is named in the case and in `editor.md` with a manual recipe.
##   - debounce: `RebuildController.request()` adds `EDITOR_DEBOUNCE_MS` only when
##     `Engine.is_editor_hint()` (rebuild_controller.gd:75). A case therefore sets
##     `_rebuild.due_msec` itself - exactly the state the editor window leaves behind - and pumps
##     `_process()` on both sides of it. The gate is real; only the application of the 150 ms
##     constant is editor-only, and that is asserted as a source fact beside it.
##   - undo: `BrushTool.undo_redo` is typed `EditorUndoRedoManager` and
##     `ClassDB.can_instantiate("EditorUndoRedoManager")` is **false** in this build, so neither the
##     manager nor an action can exist here. X10-15 drives the two methods the action stores
##     (`TerrainPaintLayer.copy_rect` / `paste_rect`, brush_tool.gd:207-213) in the order the
##     undo and the redo would, and says so.
##   - gizmo / plugin / docks: `EditorNode3DGizmoPlugin`, `EditorPlugin`, `EditorContextMenuPlugin`
##     and `EditorResourcePicker` are all `can_instantiate == false`, so X10-10 and X10-11 are
##     UNTESTABLE with the manual recipe; the pure-function parts are still asserted.
##   - X10-21 is the inventory of everything that only exists in the editor, with the check a human
##     has to perform for each.
##
## Conventions: one case per scope row, both members live in the same scene, the observable is never
## "the export holds the number" but a rebuild id, the plan signature, `unit_weights`, a layer
## revision, layer pixels, a claim plane, a bundle section or a baked mesh count. A defect is
## `t.skip("KNOWN GAP: …")` beside the measured value - never a red test. The fixtures stay at
## <= 256 cells.

const BrushTool = preload("res://addons/terrainy/editor/brush/brush_tool.gd")
const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const PaintStage = preload("res://addons/terrainy/gen/paint/paint_stage.gd")
## The paint dock's script, for the one seam its opacity control calls. Loading it is fine headless;
## INSTANTIATING it is not (editor theme + EditorResourcePicker).
const PaintDock = preload("res://addons/terrainy/editor/panel/paint_dock.gd")
# BrushStamp is inherited from the framework's test_case.gd.
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")

# =================================================================================================
# fixtures and observation
# =================================================================================================

## Deterministic generator: no worker threads (so a rebuild is finished when the call returns), no
## navigation, no LOD, a 64 px paint grid over the terrain. [param configure] runs before the tree.
func _gen(resolution: int = 64, size: float = 64.0, configure: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false
		g.paint_layer_grid = 64
		if configure.is_valid():
			configure.call(g)
	)

## A hard-edged additive region field (no falloff): `profile_height` metres inside, 0 outside.
func _field(height: float = 6.0, extents: float = 20.0, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = "Hill"
	f.domain_falloff = null
	f.region_size = Vector2(extents, extents)
	f.profile_height = height
	f.position = pos
	return f

## A paint layer child of [param gen] (data allocates at the generator's paint grid on first use).
func _layer(gen: TerrainGenerator, kind: int = TerrainPaintLayer.PaintKind.HEIGHT_DELTA,
		layer_name: String = "Sculpt") -> TerrainPaintLayer:
	var l := TerrainPaintLayer.new()
	l.name = layer_name
	l.kind = kind
	gen.add_child(l)
	return l

## The brush's own stamp (the real `strength * height_scale` multiplication from brush_tool.gd:194),
## with the brush's default smoothstep falloff.
func _brush_stamp(brush, pos: Vector3) -> RefCounted:
	return brush._make_stamp(pos)

func _rebuild_id(gen: TerrainGenerator) -> int:
	return int(gen.get_diagnostics()["rebuild_id"])

func _signature(gen: TerrainGenerator) -> String:
	return String(gen.get_plan().signature) if gen.get_plan() != null else ""

func _unit_ids(gen: TerrainGenerator) -> Array:
	var out: Array = []
	for unit in gen.get_plan().all_units():
		out.append(unit.node_id)
	return out

## How often the compose was skipped because nothing that shapes the terrain changed.
func _compose_reused(gen: TerrainGenerator) -> int:
	return diagnostics_of(gen).counter("compose_reused")

## Paint pixels of [param layer] that carry a non-zero value (the whole image, not just its content
## rect - a stroke rect that overstates its own footprint is exactly what X10-04 measures).
func _painted_px(layer: TerrainPaintLayer) -> int:
	var n := 0
	for v in layer.get_float_data():
		if absf(v) > 0.0:
			n += 1
	return n

## Total value a stroke deposited over the whole layer, summed in paint pixels. A brush smaller than
## a paint pixel has to lay down the same amount of it wherever its centre sits inside a pixel (IX28).
func _energy(layer: TerrainPaintLayer) -> float:
	var total := 0.0
	for v in layer.get_float_data():
		total += v
	return total

## TEXTURE paint layers of [param gen] (the fixture may also hold height layers).
func _texture_layers(gen: TerrainGenerator) -> Array:
	var out: Array = []
	for l in gen.get_paint_layers():
		if int(l.kind) == int(TerrainPaintLayer.PaintKind.TEXTURE):
			out.append(l)
	return out

func _plane(gen: TerrainGenerator, index: int) -> Image:
	var claims: Array = gen.get_weight_planes()["claims"]
	if index < 0 or index >= claims.size():
		return null
	return claims[index]

## Maximum byte of a claim plane (R8), i.e. the strongest claim any pixel carries, in 0..1.
func _plane_max(gen: TerrainGenerator, index: int) -> float:
	var img := _plane(gen, index)
	if img == null:
		return -1.0
	var peak := 0
	for b in img.get_data():
		peak = maxi(peak, b)
	return float(peak) / 255.0

func _max_of(buf: PackedFloat32Array) -> float:
	var m := -1e30
	for v in buf:
		m = maxf(m, v)
	return m

## Number of nodes of [param cls] in a subtree (`get_children()` hides nothing here - a baked scene
## has no internal children).
func _count_of(node: Node, cls: String) -> int:
	var n := 1 if node.is_class(cls) else 0
	for child in node.get_children():
		n += _count_of(child, cls)
	return n

## An editor save sets `owner` on every descendant; `PackedScene.pack()` keeps only owned nodes.
func _own(node: Node, owner_node: Node) -> void:
	for child in node.get_children(true):
		child.owner = owner_node
		_own(child, owner_node)

func _save_scene(root_node: Node, path: String) -> Error:
	_own(root_node, root_node)
	var packed := PackedScene.new()
	var err := packed.pack(root_node)
	if err != OK:
		return err
	return ResourceSaver.save(packed, path)

func _rm(path: String) -> void:
	var abs_path := ProjectSettings.globalize_path(path)
	if FileAccess.file_exists(abs_path):
		DirAccess.remove_absolute(abs_path)

func _source(path: String) -> String:
	return FileAccess.get_file_as_string(path)

# =================================================================================================
# X10-01 — auto_update = false x the editor debounce
# =================================================================================================

## X10-01 - `auto_update = false` × the editor debounce (`EDITOR_DEBOUNCE_MS = 150`).
##
## Binding: `_request_rebuild()` returns early once `_built_once` is set and the request is not
## immediate (terrain_generator.gd:676-680), while `RebuildController.request()` adds the 150 ms
## only behind `Engine.is_editor_hint()` (rebuild_controller.gd:73-77). Both members live in one
## generator: the same `base_height` edit is made with the flag off and with it on, and the queued
## request is then pumped across the editor deadline.
## Broken shape: `auto_update = false` that still queues - the rebuild id climbs and the surface
## moves while the author thinks nothing is happening; or a "debounce" that is not a gate at all, so
## dragging a slider composes once per frame and the terrain never settles.
func test_x10_01_auto_update_false_vs_the_editor_debounce() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.auto_update = false
		g.add_child(_field(6.0)))
	build(gen)
	t.check_eq(_rebuild_id(gen), 1, "the first build ran even with auto_update off (the game path)")
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "the field is composed", 1e-3)

	var id_before := _rebuild_id(gen)
	gen.base_height = 2.0
	t.check(not rebuild_of(gen).requested, "auto_update off: the edit queued nothing")
	settle(gen)
	t.check_eq(_rebuild_id(gen), id_before, "…and nothing was built")
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "…so the surface is where it was", 1e-3)
	t.check_almost_eq(gen.base_height, 2.0, "while the property itself did take the new value", 1e-6)

	gen.auto_update = true
	gen.base_height = 3.0
	t.check(rebuild_of(gen).requested, "auto_update on: the same edit is queued")
	var now := Time.get_ticks_msec()
	t.check_in_range(float(rebuild_of(gen).due_msec - now), 0.0, 2.0,
		"a game build is due immediately - the 150 ms delay is editor-only")
	step(gen)
	t.check_eq(_rebuild_id(gen), id_before + 1, "one edit, one rebuild")
	t.check(settle(gen), "settles")
	t.check_almost_eq(h_at(gen, 0, 0), 9.0, "3.0 base + 6.0 field", 1e-3)

	# The editor window itself: two edits inside 150 ms must collapse into one rebuild, and nothing
	# may start before the deadline. `due_msec` is the only thing is_editor_hint() changes here.
	t.check_eq(RebuildController.EDITOR_DEBOUNCE_MS, 150, "the documented editor debounce is 150 ms")
	id_before = _rebuild_id(gen)
	gen.min_height = -200.0
	gen.max_height = 200.0
	t.check(rebuild_of(gen).requested, "both edits folded into one pending request")
	rebuild_of(gen).due_msec = Time.get_ticks_msec() + RebuildController.EDITOR_DEBOUNCE_MS
	step(gen)
	t.check_eq(_rebuild_id(gen), id_before, "nothing starts before the 150 ms deadline")
	rebuild_of(gen).due_msec = Time.get_ticks_msec() - 1
	step(gen)
	t.check_eq(_rebuild_id(gen), id_before + 1, "two edits inside the window produce one rebuild")
	t.check(settle(gen), "the coalesced rebuild settles")
	step(gen)
	t.check_eq(_rebuild_id(gen), id_before + 1, "no extra rebuild after the window closes")

	var src := _source("res://addons/terrainy/gen/build/rebuild_controller.gd")
	t.check(src.contains("EDITOR_DEBOUNCE_MS if Engine.is_editor_hint() and not immediate else 0"),
		"the 150 ms is applied only behind is_editor_hint() - the gate above is the same one")

# =================================================================================================
# X10-02 — auto_update = false x opening the scene
# =================================================================================================

## X10-02 - `auto_update = false` × opening a saved scene.
##
## Binding: `_ready()` requests the load rebuild as `if auto_update or not Engine.is_editor_hint():`
## and passes `immediate = not Engine.is_editor_hint()` (terrain_generator.gd:563-567): "off"
## suppresses the scene-load rebuild in the **editor only**, and an immediate request bypasses the
## flag in either mode. The scene below carries the flag off through a real save/load.
## Broken shape: a saved scene that reopens flat because the flag is off (the editor branch leaking
## into the game path), or a flag that also suppresses the game build (invisible terrain at runtime
## with nothing queued, and no way back but `force_rebuild()`).
func test_x10_02_auto_update_false_vs_opening_the_scene() -> void:
	var path := "user://x10_auto_update.tscn"
	_rm(path)
	var src_gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.auto_update = false
		g.add_child(_field(5.0)))
	build(src_gen)
	t.check_eq(_save_scene(src_gen, path), OK, "the scene was saved with auto_update off")

	var reopened = (load(path) as PackedScene).instantiate()
	t.check_eq(bool(reopened.auto_update), false, "the flag survived the round trip")
	spawn(reopened)
	t.check(reopened.is_rebuilding(), "a game build always builds on _ready, flag or not")
	t.check(settle(reopened), "settles")
	t.check_eq(_rebuild_id(reopened), 1, "exactly one load rebuild")
	t.check_almost_eq(h_at(reopened, 0, 0), 5.0, "and the terrain is there", 1e-3)

	# The immediate request is the editor's toolbar contract (X10-08): it bypasses the flag in both
	# modes, which is what makes "off" workable at all.
	var id_before := _rebuild_id(reopened)
	var field: TerrainFieldNode = reopened.get_node("Hill")
	field.profile_height = 7.0
	t.check(not rebuild_of(reopened).requested, "auto_update off: a later edit is ignored again")
	reopened.force_rebuild()
	t.check(reopened.is_rebuilding(), "force_rebuild() is the documented escape hatch")
	t.check(settle(reopened), "settles")
	t.check_eq(_rebuild_id(reopened), id_before + 1, "one manual rebuild")
	t.check_almost_eq(h_at(reopened, 0, 0), 7.0, "the manual rebuild saw the edit", 1e-3)
	_rm(path)
	t.skip("UNTESTABLE: the is_editor_hint() == true half of X10-02 - an auto_update=false generator"
		+ " must NOT rebuild when the scene is opened in the editor. Manual: open the demo scene, set"
		+ " auto_update off on the generator, Ctrl+S, close and reopen the scene -> rebuild id 0 and"
		+ " an empty viewport until the toolbar 'Rebuild Terrain' is pressed once")

# =================================================================================================
# X10-03 — debug_diagnostics x debug_logging
# =================================================================================================

## X10-03 - `debug_diagnostics` × `debug_logging`.
##
## Binding: `debug_logging` is bound to `Diagnostics.set_report_enabled()` (the report *print*),
## `debug_diagnostics` to `warn_enabled`, and `warn_enabled` is forced on in the editor
## (`value or Engine.is_editor_hint()`, terrain_generator.gd:196 and :545). Both flags are set on one
## live generator across the four combinations, each followed by a real edit and rebuild.
## Broken shape: either flag reaching the geometry (a rebuild that produces different heights or a
## different rebuild count with tracing on), or `debug_diagnostics` being what enables the report
## (so the author turns on "warnings" and gets no report, or turns on "logging" and gets a warning
## flood whose count is the editor's, not the export's).
func test_x10_03_debug_diagnostics_vs_debug_logging() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.add_child(_field(4.0)))
	build(gen)
	var rows: Array = []
	var heights: Array = []
	var ids: Array = []
	for diag_on in [false, true]:
		for log_on in [false, true]:
			gen.debug_diagnostics = diag_on
			gen.debug_logging = log_on
			gen.base_height = 1.0 + float(rows.size())
			t.check(settle(gen), "the rebuild settles")
			var diag: Dictionary = gen.get_diagnostics()
			rows.append({
				"diag": diag_on, "log": log_on,
				"warn": bool(diagnostics_of(gen).warn_enabled),
				"report_enabled": bool(diagnostics_of(gen).is_report_enabled()),
				"report_len": String(diag.get("last_report", "")).length(),
			})
			heights.append(h_at(gen, 0, 0))
			ids.append(_rebuild_id(gen))
	for row in rows:
		t.check_eq(row["warn"], row["diag"],
			"warn_enabled follows debug_diagnostics only (diag=%s log=%s)" % [row["diag"], row["log"]])
		t.check_eq(row["report_enabled"], row["log"],
			"the report print follows debug_logging only (diag=%s log=%s)" % [row["diag"], row["log"]])
		t.check(row["report_len"] > 0,
			"the report itself is produced either way (diag=%s log=%s)" % [row["diag"], row["log"]])
	t.check_eq(rows[1]["warn"], rows[0]["warn"], "debug_logging alone does not force warnings")
	t.check_eq(rows[2]["report_enabled"], rows[0]["report_enabled"],
		"debug_diagnostics alone does not enable the report")
	for i in heights.size():
		t.check_almost_eq(heights[i], 5.0 + float(i), "the flags change nothing but the logging", 1e-3)
	t.check_eq(ids[3], ids[0] + 3, "four edits, four rebuilds - no flag re-triggers a build")
	t.skip("UNTESTABLE: the editor forces warn_enabled on (`debug_diagnostics or"
		+ " Engine.is_editor_hint()`), so a warning count taken in the editor measures the editor and"
		+ " not the export. Manual: run the demo headless with debug_diagnostics off/on and count"
		+ " '[Terrainy] …' warnings per rebuild (off -> 0, on -> the slow-phase lines)")

# =================================================================================================
# X10-04 — brush radius x paint_layer_grid
# =================================================================================================

## X10-04 - brush `radius` × `paint_layer_grid` (binding: a radius below one paint pixel).
##
## Binding: a stamp's px rect is `radius / (terrain_size / paint_layer_grid)` wide and the kernel
## deposits the falloff over each pixel's **footprint** (mean over an 8x8 subsample grid, blended to
## the pixel-centre sample from 1 px of radius to 3 px - IX28). Fixture: 64 cells over 64 m and
## `paint_layer_grid = 64`, i.e. 1 m per paint pixel, so `radius = 0.5` is half a pixel.
## Broken shape: a sub-pixel stamp that paints its whole rect (a 2x2 or 3x3 block for a 1 m disc),
## which is what a stamper that rounds the radius up to one pixel does - a small brush would smear
## a block and a stroke's `content_rect` would overstate what it touched. The opposite failure is the
## one IX28 fixed: a stamp that paints only the one pixel centre it happens to contain, so the same
## brush deposits a full pixel from one position and nothing at all from half a pixel away.
func test_x10_04_brush_radius_vs_paint_layer_grid() -> void:
	var gen := _gen(64, 64.0)
	spawn(gen)
	gen.rebuild_now()
	var layer := _layer(gen)
	var world: Rect2 = gen.get_terrain_world_rect()
	t.check_eq(layer.grid_size(), 64, "1 m per paint pixel")
	t.check_almost_eq(world.size.x / float(layer.grid_size()), 1.0, "px = terrain_size / grid", 1e-6)

	# Centre of paint pixel (32,32) is world (0.5, 0.5). The 1 m wide disc covers 78.5 % of that
	# pixel and none of the neighbours, whatever the quadrature's few-percent boundary error.
	var s := BrushStamp.new(BrushStamp.StrokeOp.RAISE, Vector3(0.5, 0, 0.5), 0.5, 0.5)
	s.falloff_lut = PackedFloat32Array([1.0, 1.0])
	var rect := gen.paint_stamps(layer, [s])
	t.check_eq(rect, Rect2i(32, 32, 2, 2), "the stamp rect claims 2x2 px for a 1 m wide disc")
	t.check_eq(_painted_px(layer), 1, "the disc overlaps one pixel footprint")
	t.check_almost_eq(layer.sample_world(Vector2(0.5, 0.5)), 0.5 * 0.8125,
		"painted with the area fraction of the disc (was: the full stamp strength)", 1e-4)
	t.check_almost_eq(layer.sample_world(Vector2(1.5, 0.5)), 0.0, "the neighbour in the same rect is empty",
		1e-6)
	var centred_energy := _energy(layer)

	# A stamp on a pixel corner: no pixel centre is inside the radius, yet the disc covers a quarter of
	# each of the four pixels - so it deposits, and it deposits the same total as the centred one.
	var corner := BrushStamp.new(BrushStamp.StrokeOp.RAISE, Vector3(0.0, 0, 0.0), 0.5, 0.5)
	corner.falloff_lut = PackedFloat32Array([1.0, 1.0])
	var rect2 := gen.paint_stamps(layer, [corner])
	t.check_eq(rect2, Rect2i(31, 31, 3, 3), "the corner stamp claims 3x3 px")
	t.check_eq(_painted_px(layer), 4, "and paints the four pixels it covers (was: nothing at all)")
	t.check_eq(layer.content_rect, Rect2i(31, 31, 3, 3), "the content rect is the block it touched")
	t.check_almost_eq(_energy(layer) - centred_energy, centred_energy,
		"a quarter-pixel shift moves no energy: the corner stamp deposits what the centred one did", 1e-3)

	# A radius above the pixel size reaches several footprints: the 6x6 claimed rect carries deposit in
	# 21 px, the pixel centres it contains in only 9 of them.
	var wide_layer := _layer(gen, TerrainPaintLayer.PaintKind.HEIGHT_DELTA, "Wide")
	var wide := BrushStamp.new(BrushStamp.StrokeOp.RAISE, Vector3(0.5, 0, 0.5), 2.0, 0.5)
	wide.falloff_lut = PackedFloat32Array([1.0, 1.0])
	gen.paint_stamps(wide_layer, [wide])
	t.check_eq(_painted_px(wide_layer), 21, "a 2 m radius on 1 m pixels touches 21 px (9 contain a centre)")
	t.check_almost_eq(wide_layer.sample_world(Vector2(0.5, 0.5)), 0.5,
		"fully covered pixels carry the full stamp", 1e-3)
	t.check_almost_eq(wide_layer.sample_world(Vector2(2.5, 0.5)), 0.125,
		"the first pixel outside the disc carries the sliver of it (0.5 x 0.25)", 1e-3)

# =================================================================================================
# X10-05 — brush strength x height_scale x TerrainPaintLayer.opacity
# =================================================================================================

## X10-05 - brush `strength` × `height_scale` against `TerrainPaintLayer.opacity`.
##
## Binding: `_make_stamp()` stores `strength * height_scale` in the stamp (brush_tool.gd:193-194) and
## the height stage multiplies the stored value by the layer's `opacity` (paint_stage.gd:88). The
## dock shows the brush product only, so (strength 0.5, opacity 1.0) and (strength 1.0, opacity 0.5)
## look different in the panel and are identical on the surface - while their **layer data** differs
## by 2x, which is what a later opacity edit or a resample sees.
## Broken shape: a stamper that folds opacity into the stored value (or ignores it), so lowering the
## layer opacity does not lower the surface, or the two panels that read "half" produce half and a
## quarter.
func test_x10_05_brush_strength_height_scale_vs_terrainpaintlayer() -> void:
	var cases := [
		{"strength": 0.5, "scale": 1.0, "opacity": 1.0},
		{"strength": 1.0, "scale": 0.5, "opacity": 1.0},
		{"strength": 0.5, "scale": 1.0, "opacity": 0.5},
		{"strength": 1.0, "scale": 1.0, "opacity": 0.5},
	]
	var heights: Array = []
	var stored: Array = []
	# A 64 px paint grid over 64 m puts every px CENTRE at ±0.5 m, so a stamp at (0.5, 0.5) lands on
	# exactly one centre and the stored value is read back exactly instead of as a blend of four.
	var centre := Vector3(0.5, 0, 0.5)
	for c in cases:
		var gen := _gen(64, 64.0)
		spawn(gen)
		var layer := _layer(gen)
		layer.opacity = c["opacity"]
		gen.rebuild_now()
		var brush := BrushTool.new()
		brush.generator = gen
		brush.op = BrushStamp.StrokeOp.RAISE
		brush.radius = 10.0
		brush.strength = c["strength"]
		brush.height_scale = c["scale"]
		gen.paint_stamps(layer, [_brush_stamp(brush, centre)])
		gen.rebuild_now()
		heights.append(h_at(gen, centre.x, centre.z))
		stored.append(layer.sample_world(Vector2(centre.x, centre.z)))
	t.check_almost_eq(stored[0], 0.5, "the layer stores the brush product (0.5 x 1.0)", 1e-6)
	t.check_almost_eq(stored[1], 0.5, "height_scale is already in the stamp (1.0 x 0.5)", 1e-6)
	t.check_almost_eq(stored[2], 0.5, "opacity is NOT in the stored value", 1e-6)
	t.check_almost_eq(stored[3], 1.0, "…so (1.0, 0.5) stores twice what (0.5, 1.0) stores", 1e-6)
	t.check_in_range(heights[0], 0.2, 0.55,
		"the surface moved by about the brush's half metre (the sample point is between px centres)")
	t.check_almost_eq(heights[1], heights[0], "strength 1.0 x height_scale 0.5 == strength 0.5", 1e-4)
	t.check_almost_eq(heights[2], heights[0] * 0.5, "half the layer opacity, half the surface", 1e-4)
	t.check_almost_eq(heights[3], heights[0], "a 1.0 brush on a 0.5 layer == a 0.5 brush on 1.0", 1e-4)

	# The panel, not the maths: the dock exposes the brush product (strength x height per stamp) and
	# nothing else, so the two settings that both read "half" are indistinguishable there while their
	# layer DATA differs 2x. Required shape: the layer's own opacity is in the dock too, next to the
	# brush strength, and it is the control that halves the surface.
	#
	# The dock cannot be built headless (`EditorInterface.get_editor_theme()` and
	# `EditorResourcePicker.new()` are editor-only), so what is driven is the seam its spin calls -
	# `PaintDock.apply_layer_opacity()` - plus the source facts that put that spin in the panel.
	var fresh := _gen(64, 64.0)
	spawn(fresh)
	fresh.rebuild_now()
	var flayer := _layer(fresh)
	var fbrush := BrushTool.new()
	fbrush.generator = fresh
	fbrush.op = BrushStamp.StrokeOp.RAISE
	fbrush.radius = 10.0
	fbrush.strength = 0.5
	fbrush.height_scale = 1.0
	fresh.paint_stamps(flayer, [_brush_stamp(fbrush, centre)])
	fresh.rebuild_now()
	var h_full := h_at(fresh, centre.x, centre.z)
	var stored_full := flayer.sample_world(Vector2(centre.x, centre.z))
	var rev := flayer.revision
	t.check_almost_eq(h_full, heights[0], "the dock's own 0.5 brush reproduces the first row", 1e-4)
	t.check(PaintDock.apply_layer_opacity(flayer, 0.5),
		"the dock's layer-opacity control writes the layer (apply_layer_opacity)")
	t.check_almost_eq(flayer.opacity, 0.5, "the layer carries the value", 1e-6)
	t.check_eq(flayer.revision, rev + 1, "it is an edit, so the revision moved and a rebuild is queued")
	fresh.rebuild_now()
	t.check_almost_eq(h_at(fresh, centre.x, centre.z), h_full * 0.5,
		"half the layer opacity, half the surface", 1e-4)
	t.check_almost_eq(flayer.sample_world(Vector2(centre.x, centre.z)), stored_full,
		"while the stored stroke is untouched", 1e-6)
	t.check(not PaintDock.apply_layer_opacity(flayer, 0.5), "setting the value it already has is a no-op")
	t.check_eq(flayer.revision, rev + 1, "with no second revision bump")
	t.check(not PaintDock.apply_layer_opacity(null, 0.5), "and no layer means nothing to write")

	var dock_src := _source("res://addons/terrainy/editor/panel/paint_dock.gd")
	t.check(dock_src.contains("_opacity = _spin(\"Layer opacity\""),
		"the dock has a Layer opacity spin")
	t.check(dock_src.contains("apply_layer_opacity(_opacity_target(), value)"),
		"wired to the layer through the seam driven above")
	t.check(dock_src.contains("_sync_opacity()") and dock_src.contains("_opacity.set_value_no_signal"),
		"and it follows the selected layer")
	t.check(dock_src.contains("Strength (per stamp)"),
		"the brush strength is labelled as a per-stamp multiplier")
	t.check(not dock_src.contains("_spin(\"Strength\""),
		"not the bare 'Strength' label that made it look like the layer's control")

# =================================================================================================
# X10-06 — brush texture_index x texture_layers.size()
# =================================================================================================

## X10-06 - brush `texture_index` × `TerrainGenerator.texture_layers.size()`.
##
## Binding: `_resolve_layer()` creates a TEXTURE layer with the brush's index even when the palette is
## smaller (brush_tool.gd:122-131), so the stroke lands on a slice no claim plane exists for. Fixture:
## a one-entry palette and `texture_index = 3`.
## Broken shape: a stroke that silently paints nothing (a weight plane for slice 3 that the plane
## builder never allocates, so the layer is invisible and its data is dead weight in the bundle), or
## the opposite - a plane array indexed by the paint layer instead of by the palette, so the stroke
## paints a *different* layer's slice.
func test_x10_06_brush_texture_index_vs_texture_layers_size() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		var l := TerrainyTextureLayer.new()
		l.layer_name = "Rock"
		g.texture_layers = [l] as Array[TerrainyTextureLayer])
	spawn(gen)
	gen.rebuild_now()
	t.check_eq(gen.texture_layers.size(), 1, "a one-entry palette")
	t.check_eq(gen.palette_size(), 1, "and one addressable palette slot")
	t.check_eq(gen.get_weight_planes()["claims"].size(), 1, "one claim plane")

	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.TEXTURE
	brush.texture_index = 3
	brush.radius = 8.0
	var hit := Vector3(0.0, gen.get_height_at(Vector3(0, 0, 0)), 0.0)
	brush._begin_stroke(hit, false)
	brush._end_stroke()
	t.check_eq(gen.get_paint_layers().size(), 0, "index 3 past a 1-entry palette creates no paint layer")
	t.check_eq(paint_of(gen).refused_strokes, 1, "the stroke was refused, and counted")
	t.check_eq(paint_of(gen).refused_targets.size(), 1, "one target was reported")
	if paint_of(gen).refused_targets.size() == 1:
		var refusal: Dictionary = paint_of(gen).refused_targets[0]
		t.check_eq(int(refusal["index"]), 3, "the refusal names the index the brush carried")
		t.check_eq(int(refusal["palette"]), 1, "and the palette it did not match")
	t.check_eq(gen.get_weight_planes()["claims"].size(), 1, "the planes were never touched")

	# The same brush on a slot that exists paints, and binds the layer it painted for.
	brush.texture_index = 0
	brush._begin_stroke(hit, false)
	brush._end_stroke()
	var layers: Array = gen.get_paint_layers()
	t.check_eq(layers.size(), 1, "index 0 creates exactly one paint layer")
	var painted: TerrainPaintLayer = layers[0]
	t.check_eq(int(painted.kind), int(TerrainPaintLayer.PaintKind.TEXTURE), "of TEXTURE kind")
	t.check(painted.texture_layer == gen.texture_layers[0], "bound to the palette layer itself")
	t.check_eq(painted.resolved_texture_index(), 0, "resolving to slot 0")
	t.check(_painted_px(painted) > 0, "and the brush painted into it (%d px)" % _painted_px(painted))
	brush._begin_stroke(hit, false)
	brush._end_stroke()
	t.check_eq(gen.get_paint_layers().size(), 1, "a second stroke reuses the bound layer")

	# Insert a layer in front of it: the stroke stays on the layer it was painted for.
	var extra := TerrainyTextureLayer.new()
	extra.layer_name = "Sand"
	var typed: Array[TerrainyTextureLayer] = [extra, gen.texture_layers[0]]
	gen.texture_layers = typed
	gen.rebuild_now()
	t.check_eq(gen.get_palette().size(), 2, "the palette grew to two")
	t.check_eq(painted.resolved_texture_index(), 1, "the bound layer moved to slot 1")
	var planes: Dictionary = gen.get_weight_planes()
	t.check_eq(planes["claims"].size(), 2, "two claim planes")
	t.check_eq(gen.get_paint_layers().size(), 1, "still one paint layer - no second slice was invented")

# =================================================================================================
# X10-07 — a stroke in flight x a terrain_size / paint_layer_grid change
# =================================================================================================

## X10-07 - a stroke in flight × a `terrain_size` / `paint_layer_grid` change.
##
## Binding: `_begin_stroke()` captures the "before" image and the stroke's px rect on the layer's
## canvas and `_end_stroke()` stores the undo/redo pair as `paste_rect(image, rect.position, content)`
## in **pixel** coordinates of that canvas. A resample in between reallocates the image at a new grid,
## so one px rect now denotes a different world rect - and the captured `_before_content` is the content
## rect of the *old* canvas, which the undo would write back onto the new image (blanking it, so
## `has_data()` goes false and the next rebuild drops a stroke whose bytes are still there).
## Required shape: the open stroke re-anchors on the new canvas, so the committed action describes the
## grid it actually committed into; a cancel is the safe path and must stay that way.
func test_x10_07_a_stroke_in_flight_vs_a_terrain_size_pai() -> void:
	# (a) the resize is answered with Cancel: nothing moves, the stroke survives.
	var gen := _gen(64, 64.0)
	spawn(gen)
	gen.rebuild_now()
	var layer := _layer(gen)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.radius = 6.0
	brush.strength = 2.0
	var hit := Vector3(10.0, gen.get_height_at(Vector3(10, 0, 10)), 10.0)
	brush._begin_stroke(hit, false)
	t.check_eq(brush._before.get_width(), 64, "the stroke captured its 'before' image at 64 px")
	t.check_eq(layer.grid_size(), 64, "the layer is on the same grid")
	var prompts: Array = []
	gen.paint_resample_requested.connect(func(o: float, n: float, og: int, ng: int) -> void:
		prompts.append([o, n, og, ng]))
	gen.paint_layer_grid = 192
	t.check_eq(prompts, [[64.0, 64.0, 64, 192]], "the prompt carries both grids")
	t.check(paint_of(gen).has_pending(), "and the resample waits for the answer")
	t.check_eq(layer.grid_size(), 64, "the layer is untouched while the dialog is up")
	brush._end_stroke()
	t.check_eq(layer.revision, 1, "the stroke committed into the old grid")
	t.check_eq(brush.stroke_grid_changes, 0, "nothing was re-anchored - the canvas never moved")
	t.check_eq(brush.last_stroke_grid, 64, "and the action describes the 64 px grid it committed into")
	t.check(paint_of(gen).has_pending_save(), "and asked for a bundle save")
	gen.cancel_paint_resample()
	t.check_eq(gen.paint_layer_grid, 64, "Cancel restored the paint grid")
	t.check(not paint_of(gen).has_pending(), "and dropped the pending resample")
	t.check_in_range(layer.sample_world(Vector2(10, 10)), 1.5, 2.001,
		"the stroke is still where it was painted (the sample is a px-corner blend of the falloff)")

	# (b) the resize is confirmed while the stroke is still open. The resample carries the painted
	# pixels world-anchored, but it reallocates the canvas: the brush has to re-anchor, and the undo
	# action it builds must describe the grid it actually commits into.
	var gen2 := _gen(64, 64.0)
	spawn(gen2)
	gen2.rebuild_now()
	var layer2 := _layer(gen2)
	var brush2 := BrushTool.new()
	brush2.generator = gen2
	brush2.op = BrushStamp.StrokeOp.RAISE
	brush2.radius = 6.0
	brush2.strength = 2.0
	brush2._begin_stroke(Vector3(10.0, gen2.get_height_at(Vector3(10, 0, 10)), 10.0), false)
	var stroke_rect: Rect2i = brush2._stroke_rect
	var world_at_capture := PaintStage.paint_rect_to_world(stroke_rect, 64, gen2.get_terrain_world_rect())
	t.check_eq(brush2._stroke_grid, 64, "the open stroke is anchored on the 64 px canvas")
	gen2.paint_resample_requested.connect(func(_o: float, _n: float, _og: int, _ng: int) -> void: pass)
	gen2.paint_layer_grid = 192
	t.check_eq(paint_of(gen2).pending()["old_grid"], 64, "the prompt remembers the original grid")
	gen2.resample_pending_paint_layers()
	t.check_eq(layer2.grid_size(), 192, "Resample reallocated the layer at 192 px")
	t.check_eq(brush2._stroke_rect, stroke_rect, "the open stroke still holds its 64 px rect")
	var world_after_resize := PaintStage.paint_rect_to_world(stroke_rect, 192, gen2.get_terrain_world_rect())
	t.check(not is_equal_approx(world_after_resize.position.x, world_at_capture.position.x),
		"and that rect now means a different world rect (%.1f m vs %.1f m)" % [
			world_at_capture.position.x, world_after_resize.position.x])

	# The next motion event: the brush notices the canvas moved and re-anchors on the 192 px grid.
	brush2._stroke_to(Vector3(14.0, gen2.get_height_at(Vector3(14, 0, 14)), 14.0))
	t.check_eq(brush2.stroke_grid_changes, 1, "the brush noticed the grid change under the stroke")
	t.check_eq(brush2._stroke_grid, 192, "and re-anchored on the 192 px canvas")
	var new_rect: Rect2i = brush2._stroke_rect
	t.check(new_rect.size.x > 0, "the part painted after the change has its own rect (%s)" % str(new_rect))
	var new_world := PaintStage.paint_rect_to_world(new_rect, 192, gen2.get_terrain_world_rect())
	t.check(new_world.has_point(Vector2(14, 14)),
		"and it covers the stroke, not a rect that slid to -20 m (%.1f m)" % new_world.position.x)
	# The pair the action stores, taken the way `_end_stroke()` takes it.
	t.check_eq(brush2._before.get_width(), 192, "the undo's 'before' image is the 192 px canvas")
	var before_px: Image = brush2._before.get_region(new_rect)
	var before_content: Rect2i = brush2._before_content
	brush2._end_stroke()
	t.check_eq(brush2.last_stroke_grid, 192, "the committed action describes the grid it committed into")
	gen2.rebuild_now()
	t.check(h_at(gen2, 10, 10) > 3.0,
		"the surface accumulated the stamps of the stroke (%.2f m over world 10 m)" % h_at(gen2, 10, 10))
	t.check_in_range(h_at(gen2, 14, 14), 1.0, 6.0, "and its tail reaches the end of the drag")

	# Apply the undo the way the editor's undo manager would: paste the captured 'before' back at the
	# captured rect, on the canvas the action was built for.
	layer2.paste_rect(before_px, new_rect.position, before_content)
	t.check(layer2.has_data(), "the applied undo does NOT blank the layer's content rect (was: %s)"
		% str(before_content))
	t.check(layer2.content_rect.size.x > 0, "the content rect still describes painted data")
	t.check_in_range(layer2.sample_world(Vector2(10, 10)), 1.5, 2.001,
		"and the stroke painted before the resize is still in the layer")
	t.check(layer2.sample_world(Vector2(14, 14)) < 0.2,
		"while the stamps painted after the resize are undone - in the right place")
	gen2.rebuild_now()
	t.check_in_range(h_at(gen2, 10, 10), 1.5, 2.001,
		"the rebuild keeps the stroke (was: an empty content rect flattened the whole layer)")
	t.check(h_at(gen2, 14, 14) < 0.2, "and drops only what the action covered")

# =================================================================================================
# X10-08 — preview_isolate_node x the toolbar rebuild
# =================================================================================================

## X10-08 - `preview_isolate_node` × the toolbar's "Rebuild Terrain" (`force_rebuild()`).
##
## Binding: the isolate is read at plan time (`PlanBuilder.build` replaces the whole unit list with
## the isolated subtree, plan_builder.gd:21-27) and `force_rebuild()` clears every cache and requests
## an **immediate** rebuild (terrain_generator.gd:875-887) - the button is the only way to see the
## isolate change under `auto_update = false`, and it must re-run the plan, not just the compose.
## Broken shape: a toolbar rebuild that re-uses the cached plan (the isolate appears to do nothing
## until something else invalidates), or a cleared isolate that leaves the terrain showing one field.
func test_x10_08_preview_isolate_node_vs_the_toolbar_rebuil() -> void:
	var gen := _gen(64, 64.0)
	var keep := _field(8.0)
	keep.name = "Keep"
	var drop := _field(-3.0)
	drop.name = "Drop"
	gen.add_child(keep)
	gen.add_child(drop)
	spawn(gen)
	gen.rebuild_now()
	t.check_eq(gen.get_plan().unit_count, 2, "two units without an isolate")
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "8 - 3", 1e-3)

	gen.preview_isolate_node = keep
	gen.force_rebuild()
	t.check(settle(gen), "the toolbar rebuild settles")
	t.check_eq(gen.get_plan().unit_count, 1, "the isolate leaves one unit")
	t.check_eq(_unit_ids(gen), [keep.get_instance_id()], "and it is the selected subtree")
	t.check_almost_eq(h_at(gen, 0, 0), 8.0, "the surface is the isolated field alone", 1e-3)

	gen.preview_isolate_node = null
	gen.force_rebuild()
	t.check(settle(gen), "clearing it settles")
	t.check_eq(gen.get_plan().unit_count, 2, "both fields are back")
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "and so is the composite", 1e-3)

	var usage := 0
	for p in gen.get_property_list():
		if String(p["name"]) == "preview_isolate_node":
			usage = int(p["usage"])
	t.check_eq(usage & PROPERTY_USAGE_STORAGE, 0,
		"and carries no STORAGE bit - it can never reach the scene file")

# =================================================================================================
# X10-09 — paint_layer_grid change x paint_resample_requested
# =================================================================================================

## X10-09 - `paint_layer_grid` / `terrain_size` change × `paint_resample_requested`.
##
## Binding: `_on_sizing_changed()` resamples inline when nothing is connected and otherwise stores
## the sizing and emits the prompt (terrain_generator.gd:718-734); the editor's Cancel runs
## `cancel_paint_resample()`, which restores size **and** grid. The stroke itself is anchored in
## world XZ, so a confirmed resample has to keep it where it was painted, at the new pixel size.
## Broken shape: a resample that scales the stroke with the grid (the stroke slides toward the
## origin), a Cancel that restores only the size, or a prompt that fires although no layer holds data.
func test_x10_09_paint_layer_grid_change_vs_paint_resample_req() -> void:
	var gen := _gen(64, 64.0)
	spawn(gen)
	gen.rebuild_now()
	var layer := _layer(gen)
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(16, 0, 16), 6.0, 3.0)])
	gen.rebuild_now()
	t.check_almost_eq(layer.sample_world(Vector2(16, 16)), 3.0, "the stroke stored 3 m", 1e-6)
	t.check_almost_eq(h_at(gen, 16, 16), 3.0, "and the surface shows it", 1e-3)
	t.check_eq(layer.content_rect.size.x, 13, "13 px for a 6 m radius at 1 m/px")

	var reqs: Array = []
	gen.paint_resample_requested.connect(func(o: float, n: float, og: int, ng: int) -> void:
		reqs.append([o, n, og, ng]))
	gen.terrain_size = 128.0
	t.check_eq(reqs, [[64.0, 128.0, 64, 64]], "with a listener the resize asks instead of resampling")
	t.check(paint_of(gen).has_pending(), "the pending sizing is stored")
	t.check_eq(layer.content_rect.size.x, 13, "and the layer keeps its old grid meanwhile")
	gen.resample_pending_paint_layers()
	t.check(not paint_of(gen).has_pending(), "confirming clears the prompt")
	t.check_eq(layer.content_rect.size.x, 6, "13 px at 1 m/px become 6 px at 2 m/px")
	gen.rebuild_now()
	t.check_almost_eq(layer.sample_world(Vector2(16, 16)), 3.0, "the stroke stayed at the same world XZ",
		1e-3)
	t.check_almost_eq(h_at(gen, 16, 16), 3.0, "and so did the surface", 1e-3)
	t.check_almost_eq(h_at(gen, 48, 48), 0.0, "nothing smeared into the half that did not exist before",
		1e-3)

	# Cancel on the next prompt: size and grid go back, the data is left alone.
	gen.terrain_size = 256.0
	t.check_eq(reqs.size(), 2, "the size change asked")
	gen.cancel_paint_resample()
	t.check_almost_eq(gen.terrain_size, 128.0, "Cancel restored the terrain size", 1e-6)
	t.check_eq(gen.paint_layer_grid, 64, "and the paint grid")
	t.check(not paint_of(gen).has_pending(), "with nothing pending")
	t.check_almost_eq(layer.sample_world(Vector2(16, 16)), 3.0, "and the stroke untouched", 1e-3)

	# One property change per prompt: the snapshot is that property's own "before".
	gen.paint_layer_grid = 192
	t.check_eq(reqs.size(), 3, "the grid change asked as well")
	t.check_eq(reqs[2], [128.0, 128.0, 64, 192], "carrying the grid it starts from")
	gen.cancel_paint_resample()
	t.check_almost_eq(gen.terrain_size, 128.0,
		"Cancel after a single property change restores what was there", 1e-6)
	t.check_eq(gen.paint_layer_grid, 64, "…both properties")

	# Two sizing changes inside one dialog. The snapshot must be the sizing before the FIRST change,
	# not the intermediate one the second prompt saw: with `paint_layer_grid` alone reverting, the
	# terrain would stay at 256 m while the pixels are laid out for 128 m, so a 3 m stroke at world
	# (16,16) reads 0.0 (IX29).
	gen.terrain_size = 256.0
	t.check_eq(reqs.size(), 4, "the size change asked")
	gen.paint_layer_grid = 192
	t.check_eq(reqs.size(), 5, "the grid change asked inside the same dialog")
	t.check_eq(reqs[4], [128.0, 256.0, 64, 192],
		"and the second prompt still names the sizing before the first change")
	t.check_eq(paint_of(gen).pending()["old_size"], 128.0, "which is what is stored for the answer")
	gen.cancel_paint_resample()
	t.check_almost_eq(gen.terrain_size, 128.0,
		"Cancel rolls back to the sizing before the first prompt", 1e-6)
	t.check_eq(gen.paint_layer_grid, 64, "…both properties")
	t.check(not paint_of(gen).has_pending(), "with nothing pending")
	t.check_almost_eq(layer.sample_world(Vector2(16, 16)), 3.0,
		"so the 3 m stroke is still under its own pixels", 1e-3)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 16, 16), 3.0, "and the surface still shows it", 1e-3)

	# No listener (the export / headless path): the resample runs inline.
	var quiet := _gen(64, 64.0)
	spawn(quiet)
	quiet.rebuild_now()
	var qlayer := _layer(quiet)
	quiet.paint_stamps(qlayer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(16, 0, 16), 6.0, 3.0)])
	quiet.terrain_size = 128.0
	t.check(quiet.paint_resample_requested.get_connections().is_empty(), "no listener is attached")
	t.check(not paint_of(quiet).has_pending(), "so no prompt state was created")
	t.check_eq(qlayer.content_rect.size.x, 6, "the layer was resampled inline")

# =================================================================================================
# X10-10 — _handles() / _edit() x selecting a child
# =================================================================================================

## X10-10 - `_handles()` / `_edit()` × selecting a **child** of a generator.
##
## Binding: the toolbar follows any node whose ancestor chain contains a generator
## (`_handles` → `_find_generator`, plugin_terrainy.gd:139-155) and `_set_generator()` returns early
## only when the *resolved generator* is unchanged (plugin_terrainy.gd:161-166), so a selection that
## moves between two generators' children must switch the dock and the toolbar.
## Broken shape: the walk stops at the first plain `Node3D` container (the toolbar hides although a
## field of a generator is selected), or `_set_generator` compares the selected node instead of the
## generator, so the paint dock keeps generator A while the user edits B's child.
func test_x10_10_handles_edit_vs_selecting_a_child() -> void:
	var plugin = load("res://addons/terrainy/plugin_terrainy.gd")
	var world := Node3D.new()
	var gen_a := TerrainGenerator.new()
	gen_a.name = "A"
	var gen_b := TerrainGenerator.new()
	gen_b.name = "B"
	world.add_child(gen_a)
	world.add_child(gen_b)
	var holder := Node3D.new()
	holder.name = "Holder"
	gen_a.add_child(holder)
	var deep := Node3D.new()
	deep.name = "Deep"
	holder.add_child(deep)
	var child_b := TerrainFieldNode.new()
	child_b.name = "F"
	gen_b.add_child(child_b)
	t.check_eq(plugin._find_generator(deep), gen_a, "a child under a plain Node3D resolves to its generator")
	t.check_eq(plugin._find_generator(child_b), gen_b, "and the other generator's child to the other one")
	t.check(plugin._find_generator(world) == null, "above both generators nothing resolves")
	var first = plugin._find_generator(deep)
	var second = plugin._find_generator(child_b)
	t.check_not_eq(first, second, "a selection that crosses generators resolves a different generator")
	t.check_eq(plugin._find_generator(deep), first, "and coming back resolves the first one again")
	var src := _source("res://addons/terrainy/plugin_terrainy.gd")
	t.check(src.contains("return object is TerrainGenerator or (object is Node and _find_generator(object) != null)"),
		"_handles() accepts any descendant of a generator")
	t.check(src.contains("if gen == _generator:") and src.contains("_generator = gen"),
		"_set_generator() only returns early for the same generator")
	world.free()
	t.skip("UNTESTABLE: EditorPlugin cannot be instantiated outside the editor"
		+ " (ClassDB.can_instantiate('EditorPlugin') is false), so _handles()/_edit()/_set_generator()"
		+ " and the toolbar's visibility cannot be driven here. Manual: open a scene with two"
		+ " generators A and B, select a field under A (toolbar + docks show A), then a field under B"
		+ " (they must switch to B), then a plain Node3D under A (toolbar hides)")

# =================================================================================================
# X10-11 — a gizmo handle x the property it writes
# =================================================================================================

## X10-11 - a gizmo handle (`_set_handle`) × the property it writes (`region_size`,
## `profile_height`, `target_height`, `base_height`, `domain_falloff`).
##
## Binding: one handle id maps to exactly one exported property, written into `_commit_handle()` as
## one undo action per drag (field_gizmo_plugin.gd:302-440); a handle that writes a derived value
## desynchronises from what the plan and the shader read.
## Broken shape: two handles writing the same property (a drag on Width also changing Depth), a
## handle writing a *copy* of the curve so the field keeps the old falloff, or the datum handle
## writing a local y instead of the generator-local `base_height`.
func test_x10_11_a_gizmo_handle_set_handle_vs_the_property_it_wr() -> void:
	t.check_eq(ClassDB.can_instantiate("EditorNode3DGizmoPlugin"), false,
		"the gizmo plugin class cannot be instantiated outside the editor")
	t.check_eq(ClassDB.can_instantiate("EditorNode3DGizmo"), false,
		"and neither can the gizmo object _set_handle() takes")
	var src := _source("res://addons/terrainy/editor/gizmos/field_gizmo_plugin.gd")
	var handles := src.split("enum Handle {")
	t.check_eq(handles.size(), 2, "one handle enum")
	var ids := String(handles[1].split("}")[0]).split(",")
	t.check_eq(ids.size(), 8, "five original handles, two corridor edges and the grade ID range")
	# One property per handle, and the property must be an export the plan/shaders read.
	var props := {
		"domain_width": "corridor width",
		"region_size": "field footprint",
		"profile_height": "field elevation",
		"domain_falloff": "field falloff curve",
		"base_height": "generator datum",
		"target_height": "flatten target",
		"footprint_size": "flatten footprint",
	}
	for prop in props:
		t.check(src.contains("\"%s\"" % prop), "a handle commits '%s' (%s)" % [prop, props[prop]])
	t.check(src.contains("undo_redo.add_undo_property(node, prop, restore)"),
		"property commits store the previous value as one undo property")
	t.check(src.contains('undo_redo.add_undo_method(curve, "set_point_position", index, restore)'),
		"grade undo restores the original curve point")
	t.check(not src.contains("bake_to_scene") and not src.contains("save_scene"),
		"no handle drag bakes or saves")
	t.skip("UNTESTABLE: a handle drag needs an EditorNode3DGizmo and a viewport camera in an open"
		+ " editor. Manual: select a TerrainFieldNode, drag Width / Depth / Height / Falloff and the"
		+ " generator's Base Height datum one at a time - each drag must move exactly one inspector"
		+ " value, produce exactly one undo step, and the composed height must follow immediately")

# =================================================================================================
# X10-12 — a gallery preset x domain_kind / blend_mode
# =================================================================================================

## X10-12 - a gallery preset × the `domain_kind` / `blend_mode` it writes.
##
## Binding: `NodeFactory.create_node("field_corridor")` writes `domain_kind = CORRIDOR` and brings
## its own `Path3D` route ; the corridor's domain is derived from that route
## at snapshot time, so a preset dropped without its child is the empty-corridor row (X1-01), not a
## corridor. `blend_mode` is the second half: the preset keeps the default ADD, and whatever the
## author sets has to survive the preset round trip (`TerrainyPresets.pack_node` packs a duplicate).
## Broken shape: a preset that only sets the enum (a CORRIDOR field with no route, so the -2 m cut
## silently applies nowhere - or, worse, everywhere), or a round trip that drops blend_mode and turns
## a MAX field back into ADD.
##
## `TerrainyPresets.save_node()` writes into `res://terrainy_presets/`, so this case performs the
## same duplicate → own → pack → load steps into `user://` instead of leaving a file in the repo.
func test_x10_12_a_gallery_preset_vs_domain_kind_blend() -> void:
	var corridor: TerrainFieldNode = NodeFactory.create_node("field_corridor")
	t.check_eq(int(corridor.domain_kind), int(TerrainTypes.DomainKind.CORRIDOR),
		"the preset writes domain_kind = CORRIDOR")
	t.check_eq(corridor.get_child_count(), 1, "and brings its own route")
	t.check_almost_eq(corridor.profile_height, -2.0, "with a -2 m cut", 1e-6)
	t.check_eq(int(corridor.blend_mode), int(TerrainTypes.BlendMode.ADD), "blend_mode stays the default")

	var gen := _gen(64, 64.0)
	gen.add_child(corridor)
	spawn(gen)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), -2.0, "applied: the route is cut 2 m deep", 1e-3)
	t.check_almost_eq(h_at(gen, 0, 20), 0.0, "…along a strip, not over the whole terrain", 1e-3)

	# The preset round trip (what the dock's "Save selected…" → "Insert" does).
	var copy: TerrainFieldNode = corridor.duplicate()
	copy.blend_mode = TerrainTypes.BlendMode.MAX
	copy.position = Vector3.ZERO
	_own(copy, copy)
	var packed := PackedScene.new()
	t.check_eq(packed.pack(copy), OK, "the configuration packs")
	var path := "user://x10_gallery_config.tscn"
	t.check_eq(ResourceSaver.save(packed, path), OK, "and saves")
	copy.free()
	var loaded: TerrainFieldNode = (load(path) as PackedScene).instantiate()
	t.check_eq(int(loaded.domain_kind), int(TerrainTypes.DomainKind.CORRIDOR),
		"domain_kind survived the configuration round trip")
	t.check_eq(int(loaded.blend_mode), int(TerrainTypes.BlendMode.MAX), "and so did blend_mode")
	t.check_eq(loaded.get_child_count(), 1, "with its route")
	loaded.free()
	_rm(path)

	# The empty-corridor row: the same preset with its route taken away.
	var route := corridor.get_child(0)
	corridor.remove_child(route)
	route.free()
	gen.force_rebuild()
	t.check(settle(gen), "settles")
	t.check_almost_eq(h_at(gen, 0, 0), 0.0,
		"a CORRIDOR without a Path3D cuts nothing - the preset's enum alone is not a corridor", 1e-3)
	t.check_almost_eq(h_at(gen, 20, 20), 0.0, "and it does not leak onto the whole terrain", 1e-3)

# =================================================================================================
# X10-13 — bake_to_scene writes the surface, its collision and its holes
# =================================================================================================

func test_x10_13_bake_to_scene_holds_the_terrain_and_its_holes() -> void:
	var extents := 64.0
	var hole := TerrainHoleNode.new()
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	hole.size = Vector3(16, 100, 16)
	var gen := _gen(64, extents, func(g: TerrainGenerator) -> void:
		# A plain material keeps the baked file small; the auto material embeds texture arrays
		# the headless dummy renderer cannot read back.
		g.custom_material = StandardMaterial3D.new()
		g.add_child(_field(4.0))
		g.add_child(hole))
	spawn(gen)
	gen.rebuild_now()
	var path := "user://x10_bake.tscn"
	_rm(path)
	t.check_eq(gen.bake_to_scene(path), OK, "the bake reports success")
	var inst = (load(path) as PackedScene).instantiate()
	var meshes: Array = inst.find_children("*", "MeshInstance3D", true, false)
	t.check_eq(meshes.size(), 4, "one mesh instance per chunk")
	t.check_eq(inst.find_children("*", "CollisionShape3D", true, false).size(), 4, "with its collision")
	var box: AABB = meshes[0].get_parent().transform * (meshes[0].mesh as Mesh).get_aabb()
	for m in meshes:
		box = box.merge(m.get_parent().transform * (m.mesh as Mesh).get_aabb())
	t.check_almost_eq(box.size.x, extents, "the baked surface spans the terrain in X", 0.01)
	t.check_almost_eq(box.size.z, extents, "and in Z", 0.01)
	t.check(box.size.y > 0.5 and box.size.y < 4.5, "and carries the field's relief (%.2f m)" % box.size.y)
	var triangles := 0
	for m in meshes:
		triangles += (m.mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
	t.check(triangles < 2 * 64 * 64, "the hole is cut out of it (%d of %d triangles)" % [triangles, 2 * 64 * 64])
	inst.free()
	_rm(path)
	# The toolbar prints its success line for err == OK only.
	var plugin_src := _source("res://addons/terrainy/plugin_terrainy.gd")
	t.check(plugin_src.contains("if err == OK:") and plugin_src.contains("Baked terrain saved"),
		"the toolbar prints its success line only for err == OK")

# =================================================================================================
# X10-14 — scene save (_save_external_data) x paint_bundle_path resolution
# =================================================================================================

## X10-14 - the scene-save paint hook (`plugin_terrainy._save_external_data`) ×
## `paint_bundle_path` resolution.
##
## Binding: on every scene save the plugin loops over the edited scene's generators and calls
## `save_paint()` each (plugin_terrainy.gd:253-259). Both resolve the *same* derived path from the
## scene file (`<scene>_terrainy.tpaint`, paint_controller.gd:201-219) and each does its own
## `take_over_path()` + `set_section()`; the sections differ per generator (`paint_section` is a
## random `gen_xxxxxxxx` per instance), so the file has to hold both and a second save has to be
## idempotent.
## Broken shape: the second generator's save overwrites the file (one section, the first stroke
## gone), or every save rewrites the bytes (a `.tpaint` that shows up modified in git on every
## scene save).
func test_x10_14_scene_save_save_external_dat_vs_paint_bundle_path() -> void:
	var path := "user://x10_two_gens.tscn"
	var bundle_path := "user://x10_two_gens_terrainy.tpaint"
	_rm(path)
	_rm(bundle_path)
	var scene_root := Node3D.new()
	scene_root.name = "World"
	var a := _gen(64, 64.0)
	a.name = "A"
	a.position = Vector3(-40, 0, 0)
	var b := _gen(64, 64.0)
	b.name = "B"
	b.position = Vector3(40, 0, 0)
	scene_root.add_child(a)
	scene_root.add_child(b)
	spawn(scene_root)
	a.rebuild_now()
	b.rebuild_now()
	t.check_eq(_save_scene(scene_root, path), OK, "the scene was saved")
	scene_root.free()

	var inst = (load(path) as PackedScene).instantiate()
	spawn(inst)
	var gen_a: TerrainGenerator = inst.get_node("A")
	var gen_b: TerrainGenerator = inst.get_node("B")
	t.check_eq(gen_a.resolve_paint_bundle_path(), bundle_path,
		"the bundle path is derived from the scene file")
	t.check_eq(gen_b.resolve_paint_bundle_path(), gen_a.resolve_paint_bundle_path(),
		"both generators of one scene resolve to the same file - two take_over_path() calls")
	t.check_not_eq(String(gen_a.paint_section), String(gen_b.paint_section),
		"their paint sections are distinct (random per instance)")

	for pair in [[gen_a, Vector3(-40, 0, 0)], [gen_b, Vector3(40, 0, 0)]]:
		var gen: TerrainGenerator = pair[0]
		var at: Vector3 = pair[1]
		var layer := _layer(gen)
		gen.rebuild_now()
		gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE, at, 5.0, 2.0)])
		t.check(layer.has_data(), "%s holds paint" % gen.name)
	t.check_eq(gen_a.save_paint(), OK, "the first generator wrote its section")
	t.check_eq(gen_b.save_paint(), OK, "the second wrote its own into the same file")
	var bundle := TerrainPaintBundle.load_from_file(bundle_path)
	t.check_eq(bundle.sections.size(), 2, "one file, both sections")
	t.check(bundle.get_section(gen_a.paint_section).size() == 1, "section A holds one layer")
	t.check(bundle.get_section(gen_b.paint_section).size() == 1, "section B holds one layer")
	var bytes_before := FileAccess.get_file_as_bytes(bundle_path).size()
	t.check(bytes_before > 0, "the file is not empty (%d bytes)" % bytes_before)
	var bytes_first := FileAccess.get_file_as_bytes(bundle_path)
	# The NEXT scene save: the hook saves the generators one after another, so every save has to
	# merge its own section into the file on disk instead of rewriting it from a cached view.
	t.check_eq(gen_a.save_paint(), OK, "saving A again succeeds")
	var after_second_save := TerrainPaintBundle.load_from_file(bundle_path)
	t.check_eq(after_second_save.sections.size(), 2, "and keeps BOTH sections (the save merges)")
	t.check(not after_second_save.get_section(gen_a.paint_section).is_empty(),
		"A's own stroke is still there")
	t.check_eq(after_second_save.get_section(gen_b.paint_section).size(), 1,
		"and B's stroke survived A's save")
	t.check_eq(gen_b.save_paint(), OK, "saving B again succeeds too")
	var after_third := TerrainPaintBundle.load_from_file(bundle_path)
	t.check_eq(after_third.sections.size(), 2, "still two sections after every generator saved")
	# Nothing changed, so the merges are byte-identical: the format stays deterministic.
	var bytes_after := FileAccess.get_file_as_bytes(bundle_path)
	t.check_eq(bytes_after.size(), bytes_before, "a no-op merge writes the same bytes (%d)" % bytes_after.size())
	t.check(bytes_after == bytes_first, "and the file is byte-identical to the two-save state")

	# A corrupt file on disk must abort the save instead of being overwritten.
	var garbage := PackedByteArray()
	garbage.resize(24)
	for i in garbage.size():
		garbage[i] = 0x41 + i
	var file := FileAccess.open(bundle_path, FileAccess.WRITE)
	file.store_buffer(garbage)
	file.close()
	t.check_not_eq(gen_a.save_paint(), OK, "saving over an unreadable bundle fails")
	t.check_eq(FileAccess.get_file_as_bytes(bundle_path), garbage,
		"and the unreadable file was left exactly as it was")
	_rm(path)
	_rm(bundle_path)

# =================================================================================================
# X10-15 — undo / redo of a paint stroke
# =================================================================================================

## X10-15 - undo / redo of a paint stroke × the revision × the plane content × the bundle state.
##
## Binding: the stroke's undo action stores `(before image, rect, before content)` and the redo the
## matching `after` triple (brush_tool.gd:202-215); both call `TerrainPaintLayer.paste_rect()`, which
## bumps `revision`, restores `content_rect` and re-emits the paint rect so the host repaints
## (paint_layer.gd:363-372). `EditorUndoRedoManager` cannot be instantiated here, so the case drives
## those two calls in the order the manager would and checks the four observables a stroke's undo
## has to move.
## Broken shape: an undo that restores the pixels but not `content_rect` (the layer stops
## contributing, X10-07's shape), one that leaves `revision` alone (the compose signature still
## matches, so the next rebuild reuses a cached composite that contains the stroke), or a bundle
## that keeps the pre-undo revision.
func test_x10_15_undo_redo_of_a_paint_stroke() -> void:
	t.check_eq(ClassDB.can_instantiate("EditorUndoRedoManager"), false,
		"there is no undo manager outside the editor")
	var gen := _gen(64, 64.0)
	spawn(gen)
	gen.rebuild_now()
	var layer := _layer(gen)
	var brush := BrushTool.new()
	brush.generator = gen
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.radius = 6.0
	brush.strength = 2.0
	t.check(brush.undo_redo == null, "the brush has no manager, so _end_stroke() commits no action")
	brush._begin_stroke(Vector3(10.0, gen.get_height_at(Vector3(10, 0, 10)), 10.0), false)
	var rect: Rect2i = brush._stroke_rect
	var before_px: Image = brush._before.get_region(rect)
	var before_content: Rect2i = brush._before_content
	brush._end_stroke()
	t.check_eq(layer.revision, 1, "the stroke bumped the layer revision")
	t.check(paint_of(gen).has_pending_save(), "and asked for a debounced bundle save")
	var after_px: Image = layer.copy_rect(rect)
	var after_content: Rect2i = layer.content_rect
	gen.rebuild_now()
	t.check_in_range(h_at(gen, 10, 10), 1.5, 2.001, "the surface is raised by the stroke")

	# UNDO: the action's undo method.
	layer.paste_rect(before_px, rect.position, before_content)
	t.check_eq(layer.revision, 2, "undo bumped the revision again")
	t.check_eq(layer.content_rect, before_content, "and restored the content rect")
	t.check(paint_of(gen).has_pending_save(), "undo asked for another save")
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 10, 10), 0.0, "the surface is back down", 1e-3)
	var bundle_path := "user://x10_undo.tpaint"
	_rm(bundle_path)
	gen.paint_bundle_path = bundle_path
	gen.save_paint()
	var record: Dictionary = TerrainPaintBundle.load_from_file(bundle_path).get_section(
		gen.paint_section).get(layer.layer_uid, {})
	t.check(record.is_empty(),
		"the undone layer has NO bundle record (has_data() is false, so save() skips it)")
	# ... which is the point: a reload must show no paint at all, not the pre-undo pixels.
	var reload := _gen(64, 64.0)
	reload.paint_bundle_path = bundle_path
	reload.paint_section = gen.paint_section
	var reload_layer := TerrainPaintLayer.new()
	reload_layer.name = "Sculpt"
	reload_layer.layer_uid = layer.layer_uid
	reload.add_child(reload_layer)
	build(reload)
	t.check(not reload_layer.has_data(), "and the reloaded layer carries no data")
	t.check_almost_eq(h_at(reload, 10, 10), 0.0, "so the reloaded terrain is flat there", 1e-3)

	# REDO: the action's do method.
	layer.paste_rect(after_px, rect.position, after_content)
	t.check_eq(layer.revision, 3, "redo bumps the revision")
	gen.rebuild_now()
	t.check_in_range(h_at(gen, 10, 10), 1.5, 2.001, "the stroke is back")
	gen.save_paint()
	record = TerrainPaintBundle.load_from_file(bundle_path).get_section(gen.paint_section).get(
		layer.layer_uid, {})
	t.check_eq(int(record.get("revision", -1)), 3, "the bundle follows the redo")
	t.check_eq(record.get("content_rect", Rect2i(-9, -9, 9, 9)), after_content,
		"and the redo's content rect is back")
	_rm(bundle_path)
	t.skip("UNTESTABLE: `BrushTool.undo_redo` is typed EditorUndoRedoManager and the class cannot be"
		+ " instantiated headless, so the action object itself (one action per stroke, its label and"
		+ " its UndoRedo merge behaviour) is only exercised by the two paste_rect calls above. Manual:"
		+ " paint a stroke, Ctrl+Z once (pixels, revision, bundle all move once), Ctrl+Y once")

# =================================================================================================
# X10-16 — node added / removed / re-parented x signature x unit_weights
# =================================================================================================

## X10-16 - a node added / removed / re-parented × the plan signature × `unit_weights` of the
## survivors × a contribution's weight map.
##
## Binding: the plan signature is the join of the unit signatures, each of which starts with the
## node id (`PlanBuilder._make_unit`, plan_builder.gd:72-108), and the compose is skipped when the
## signature is unchanged (`RebuildController.start`, rebuild_controller.gd:184-189). `unit_weights`
## is keyed by `node.get_instance_id()`, so a re-parent that does not move a node must keep both its
## key and its map, while a duplicate is a new key and a new signature.
## Broken shape: a survivor's weight map being rebuilt from the *new* plan and coming out
## bit-different (a region field would shift with its neighbours), or a re-parent forcing a full
## recompose although nothing that shapes the terrain changed.
func test_x10_16_node_added_removed_reparented_vs_plan_signature() -> void:
	var gen := _gen(64, 64.0)
	var rock := TerrainyTextureLayer.new()
	rock.layer_name = "Rock"
	var grass := TerrainyTextureLayer.new()
	grass.layer_name = "Grass"
	gen.texture_layers = [rock, grass]
	var f1 := _field(6.0, 20.0, Vector3(-12, 0, 0))
	f1.name = "F1"
	var contrib := TerrainySurfaceContribution.new()
	contrib.texture_layer = grass
	var typed_contribs: Array[TerrainySurfaceContribution] = [contrib]
	f1.surface_contributions = typed_contribs
	var f2 := _field(4.0, 12.0, Vector3(12, 0, 0))
	f2.name = "F2"
	gen.add_child(f1)
	gen.add_child(f2)
	spawn(gen)
	gen.rebuild_now()
	var signature := _signature(gen)
	t.check_eq(gen.get_plan().unit_count, 2, "two units")
	t.check_eq(_unit_ids(gen), [f1.get_instance_id(), f2.get_instance_id()], "in scene order")
	var weight_f1 = gen.get_unit_weights().get(f1.get_instance_id())
	t.check(weight_f1 != null, "F1 has a unit weight map")
	var weight_max := _max_of(weight_f1.data)
	t.check_almost_eq(weight_max, 1.0, "a hard-edged field weighs 1 inside its footprint", 1e-6)
	t.check_eq(weight_f1.rect.size, Vector2i(23, 23), "over its own 20 m footprint at 1 m cells")
	var claim_max := _plane_max(gen, 1)
	t.check_almost_eq(claim_max, 1.0, "and its contribution claims the grass layer at full weight", 1e-2)

	# REMOVE the second field.
	var removed_id := f2.get_instance_id()
	gen.remove_child(f2)
	f2.free()
	t.check(gen.is_rebuilding(), "the removal requested a rebuild")
	gen.rebuild_now()
	t.check_not_eq(_signature(gen), signature, "the plan signature changed")
	t.check_eq(gen.get_plan().unit_count, 1, "one unit left")
	t.check(not gen.get_unit_weights().has(removed_id), "the removed node's weight map is gone")
	t.check_eq(gen.get_unit_weights().keys(), [f1.get_instance_id()], "the survivor keeps its key")
	var weight_f1_after = gen.get_unit_weights().get(f1.get_instance_id())
	t.check_eq(weight_f1_after.rect, weight_f1.rect, "with the same rect")
	t.check_almost_eq(_max_of(weight_f1_after.data), weight_max, "and the same values", 1e-6)
	t.check_almost_eq(_plane_max(gen, 1), claim_max, "the contribution's weight map is unchanged", 1e-2)
	t.check_almost_eq(h_at(gen, 12, 0), 0.0, "and the removed field's height is gone", 1e-3)
	t.check_almost_eq(h_at(gen, -12, 0), 6.0, "while the survivor still stands", 1e-3)

	# RE-PARENT the survivor into a plain container (same world transform).
	var holder := Node3D.new()
	holder.name = "Holder"
	gen.add_child(holder)
	var signature_before := _signature(gen)
	var reused_before := _compose_reused(gen)
	var id_before := _rebuild_id(gen)
	gen.remove_child(f1)
	holder.add_child(f1)
	t.check(gen.is_rebuilding(), "the re-parent requested a rebuild")
	gen.rebuild_now()
	t.check_eq(_signature(gen), signature_before,
		"a re-parent that does not move the node leaves the plan signature alone")
	t.check_eq(_rebuild_id(gen), id_before + 1, "the rebuild id still advances")
	t.check_eq(_compose_reused(gen), reused_before + 1, "and the compose is reused, not re-run")
	t.check_almost_eq(h_at(gen, -12, 0), 6.0, "the surface is unchanged", 1e-3)

	# ADD a duplicate of the survivor.
	var copy: TerrainFieldNode = f1.duplicate()
	copy.name = "Copy"
	gen.add_child(copy)
	t.check(gen.is_rebuilding(), "the addition requested a rebuild")
	gen.rebuild_now()
	t.check_eq(gen.get_plan().unit_count, 2, "the copy is a unit of its own")
	t.check_not_eq(_signature(gen), signature_before, "the signature changed (a new node id)")
	t.check(gen.get_unit_weights().has(copy.get_instance_id()), "the copy has its own weight map")
	t.check_eq(gen.get_unit_weights().keys().size(), 2, "and the survivor keeps his")
	t.check_almost_eq(h_at(gen, -12, 0), 12.0, "two additive 6 m fields on the same spot", 1e-3)

# =================================================================================================
# X10-17 — scene save / load round trip x typed arrays, nulls, custom_material, layer order
# =================================================================================================

## X10-17 - a scene save/load round trip × typed arrays and explicit nulls × `custom_material` × the
## order of `texture_layers`.
##
## Binding: what the inspector writes is what `PackedScene.pack()` has to reproduce - an explicit
## `domain_falloff = null` (the hard-edge domain, kept serialized precisely because the default is a
## non-constant initializer, field_node.gd:145-148), the typed `Array[TerrainySurfaceContribution]`
## and `Array[TerrainMaskResource]`, a resource referenced from *two* places (a contribution's
## `texture_layer`, which has to come back as the same instance as the palette entry), the palette
## order the shader's `layer_texture_index` indexes into, and `custom_material`.
## Broken shape: a null falloff that comes back as the *default curve* (the corridor/region silently
## becomes soft), a typed array that comes back untyped (a `surface_contributions[0]` that is a plain
## Resource), a contribution that ends up pointing at a copy of the layer instead of the palette
## entry (two layers where the author had one), or a palette the load reorders (every
## `layer_texture_index` then samples the wrong slice).
func test_x10_17_scene_save_load_vs_typed_arrays_and_nulls() -> void:
	var gen := _gen(64, 64.0)
	var field := _field(6.0)
	field.name = "Hill"
	field.domain_falloff = null
	var rock := TerrainyTextureLayer.new()
	rock.layer_name = "Rock"
	rock.height_max = 4.0
	var grass := TerrainyTextureLayer.new()
	grass.layer_name = "Grass"
	grass.height_min = 4.0
	gen.texture_layers = [rock, grass]
	var contrib := TerrainySurfaceContribution.new()
	contrib.texture_layer = grass
	contrib.mode =TerrainySurfaceContribution.Mode.REPLACE
	contrib.strength = 0.75
	var typed_contribs: Array[TerrainySurfaceContribution] = [contrib]
	field.surface_contributions = typed_contribs
	gen.add_child(field)
	var slope := TerrainMaskSlope.new()
	var elevation := TerrainMaskElevation.new()
	var typed_masks: Array[TerrainMaskResource] = [slope, elevation]
	var scatter := TerrainScatterNode.new()
	scatter.name = "Scat"
	scatter.masks = typed_masks
	gen.add_child(scatter)
	var paint := _layer(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	paint.texture_layer_index = 1
	paint.mask = elevation
	gen.custom_material = StandardMaterial3D.new()
	spawn(gen)
	gen.rebuild_now()
	var height_before := h_at(gen, 0, 0)
	var path := "user://x10_roundtrip.tscn"
	_rm(path)
	t.check_eq(_save_scene(gen, path), OK, "the scene saved")

	var inst = (load(path) as PackedScene).instantiate()
	spawn(inst)
	t.check(inst.has_terrain() or inst.is_rebuilding(), "the reloaded generator builds")
	inst.rebuild_now()
	var rt_field: TerrainFieldNode = inst.get_node("Hill")
	t.check(rt_field.domain_falloff == null, "an explicit null falloff survives (hard edge, not the curve)")
	var rt_layers: Array = inst.texture_layers
	t.check_eq(rt_layers.size(), 2, "both texture layers are back")
	t.check_eq(rt_layers.map(func(l): return String(l.layer_name)), ["Rock", "Grass"],
		"in the order the inspector showed")
	t.check_almost_eq(rt_layers[0].height_max, 4.0, "with their own parameters", 1e-6)
	t.check_almost_eq(rt_layers[1].height_min, 4.0, "layer 1 is still Grass", 1e-6)
	var rt_contribs: Array = rt_field.surface_contributions
	t.check_eq(rt_contribs.size(), 1, "one contribution is back")
	t.check(rt_contribs.is_typed(), "surface_contributions is still a typed array")
	t.check(rt_contribs[0] is TerrainySurfaceContribution, "…of TerrainySurfaceContribution")
	t.check_almost_eq(rt_contribs[0].strength, 0.75, "with its strength", 1e-6)
	t.check_eq(int(rt_contribs[0].mode), int(TerrainySurfaceContribution.Mode.REPLACE), "and its mode")
	t.check_eq(rt_layers.find(rt_contribs[0].texture_layer), 1,
		"its texture_layer IS the palette entry at index 1 (one resource, not a copy)")
	var rt_scatter = inst.get_node("Scat")
	t.check_eq(rt_scatter.masks.size(), 2, "both masks are back")
	t.check(rt_scatter.masks.is_typed(), "masks is still a typed array")
	t.check_eq(rt_scatter.masks.map(func(m): return m.get_script().resource_path.get_file()),
		["mask_slope.gd", "mask_elevation.gd"], "in order, with their own scripts")
	var rt_paint = inst.get_node("Tex")
	t.check_eq(rt_paint.texture_layer_index, 1, "the paint layer still targets slice 1")
	t.check(rt_paint.mask == rt_scatter.masks[1],
		"and its mask is the same instance the scatter node uses")
	t.check(inst.custom_material is StandardMaterial3D, "custom_material survived with its type")
	t.check_eq(inst.get_weight_planes()["claims"].size(), 2, "two claim planes after the reload")
	t.check_almost_eq(h_at(inst, 0, 0), height_before, "and the same composed height", 1e-3)
	_rm(path)

# =================================================================================================
# X10-18 — an inspector edit of a sub-resource x its changed signal
# =================================================================================================

## X10-18 - an inspector edit of a **sub-resource** (mask, contribution, texture layer) × its
## `changed` signal × a rebuild that actually happens.
##
## Binding: a sub-resource is not a node, so nothing about it reaches the generator through
## `node_added`/`notify_node_changed`. Each of the three is subscribed where it is assigned:
## a mask through `TerrainComposableNode._track_resource()` (`changed` → `_commit`), a contribution
## through the same path from `surface_contributions` (field_node.gd:132-139) but on its own
## `contribution_changed`, and a `TerrainyTextureLayer` through `layer_changed`
## (terrain_generator.gd:403-413). Every edit below is therefore followed by `_request_rebuild()` -
## and the rebuild has to move the terrain, not only the id.
## Broken shape: an edit that changes the inspector but never rebuilds (the terrain keeps the old
## mask/layer until something else invalidates), or one that rebuilds without the new value reaching
## the plan. Also the register IX33 shape: `contribution_changed` emitted beside the built-in
## `changed` while the field listened to `changed` only - two signals for one edit, one of them inert,
## so the next subscriber that trusted the custom one would have been in for a surprise.
func test_x10_18_inspector_edit_of_a_sub_resource_vs_its_changed() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		# The mask is evaluated against the composite as it stands when the unit is applied, so a
		# 5 m datum is what gives the elevation band something to test (a masked field cannot
		# bootstrap its own elevation).
		g.base_height = 5.0)
	var rock := TerrainyTextureLayer.new()
	rock.layer_name = "Rock"
	var grass := TerrainyTextureLayer.new()
	grass.layer_name = "Grass"
	gen.texture_layers = [rock, grass]
	var field := _field(6.0)
	field.name = "Hill"
	var mask := TerrainMaskElevation.new()
	field.mask = mask
	var contrib := TerrainySurfaceContribution.new()
	contrib.texture_layer = grass
	var typed_contribs: Array[TerrainySurfaceContribution] = [contrib]
	field.surface_contributions = typed_contribs
	gen.add_child(field)
	spawn(gen)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 11.0, "5 m datum + 6 m field, inside the default mask band",
		1e-3)

	# 1. the MASK: an elevation band that no longer contains the composite under the field.
	var id_before := _rebuild_id(gen)
	mask.max_height = 3.0
	t.check(rebuild_of(gen).requested, "the mask's `changed` reached the generator")
	t.check(settle(gen), "settles")
	t.check_eq(_rebuild_id(gen), id_before + 1, "and produced exactly one rebuild")
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "the mask now excludes the field (the 5 m datum is above"
		+ " its 3 m ceiling, so only the datum is left)", 1e-3)

	# 2. the CONTRIBUTION: strength scales its claim plane.
	mask.max_height = 50.0
	t.check(settle(gen), "settles")
	t.check_almost_eq(h_at(gen, 0, 0), 11.0, "the field is back", 1e-3)
	var claim_before := _plane_max(gen, 1)
	t.check_almost_eq(claim_before, 1.0, "the contribution claims grass at full weight", 1e-2)
	# Register IX33: exactly one subscription path per edit. The field listens to the contribution's
	# own signal, and to nothing else on it - `changed` is still emitted (generic resource listeners
	# watch that one) but subscribing to both would request this rebuild twice.
	t.check_eq(contrib.contribution_changed.get_connections().size(), 1,
		"the field subscribes to contribution_changed (one listener, not zero)")
	t.check_eq(contrib.changed.get_connections().size(), 0,
		"and not to the built-in `changed` - one subscription path per edit")
	id_before = _rebuild_id(gen)
	contrib.strength = 0.5
	t.check(rebuild_of(gen).requested, "editing the contribution requested a rebuild")
	t.check(settle(gen), "settles")
	t.check_eq(_rebuild_id(gen), id_before + 1, "one rebuild")
	t.check_almost_eq(_plane_max(gen, 1), claim_before * 0.5, "the claim plane halved", 2.0 / 255.0)

	# 3. the TEXTURE LAYER: a parameter the palette capture / shader uniforms read.
	id_before = _rebuild_id(gen)
	var params_before: Variant = gen.current_material().get_shader_parameter("layer_height_slope_params")
	grass.height_min = 12.0
	t.check(rebuild_of(gen).requested, "the texture layer's `layer_changed` requested a rebuild")
	t.check(settle(gen), "settles")
	t.check_eq(_rebuild_id(gen), id_before + 1, "one rebuild")
	var params_after: Variant = gen.current_material().get_shader_parameter("layer_height_slope_params")
	t.check(params_before != params_after, "and the shader's layer parameter array changed")
	if params_before is PackedFloat32Array and params_after is PackedFloat32Array:
		var differing := 0
		for i in (params_before as PackedFloat32Array).size():
			if params_before[i] != params_after[i]:
				differing += 1
		t.check(differing > 0, "(%d of %d floats differ)" % [differing, params_before.size()])
	t.check_eq(float(gen.get_state().palette_capture[1]["height_min"]), 12.0,
		"and the palette capture the material build reads has it too")

# =================================================================================================
# X10-19 — terrain_size change while paint holds data x the resampled result
# =================================================================================================

## X10-19 - a `terrain_size` **shrink** while paint layers hold data × `paint_resample_requested` ×
## the resampled result.
##
## Binding: the resample re-projects every layer from the old `(old_size, old_grid)` pair onto the new
## `(terrain_size, paint_layer_grid)` by world position (paint_controller.gd:118-170), for the height
## kinds (`FORMAT_RF` / `FORMAT_RGF`) and for the weight kinds (`R8`, converted with
## `image.convert()`), and `interpolation` selects bilinear (0) or nearest (1). A shrink loses world
## area, so the stroke has to keep its amplitude *and* stay where it was, and a layer it no longer
## covers has to lose its stroke rather than smear it.
## Broken shape: a resample that copies pixel index for pixel index (the stroke survives at the
## wrong place whenever the grid changes), one that forgets the R8 conversion (a weight layer whose
## `get_data()` format no longer matches `format_for(kind)`, so `_ensure_data()` silently throws the
## data away on the next access), or a nearest resample that drops a thin stroke entirely.
func test_x10_19_terrain_size_change_vs_the_resampled_result() -> void:
	# A palette entry: a TEXTURE stroke has to address one (an index past the palette is refused,
	# IX07), and this case is about the resample, not about the refusal.
	var rock := TerrainyTextureLayer.new()
	rock.layer_name = "Rock"
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		var typed: Array[TerrainyTextureLayer] = [rock]
		g.texture_layers = typed)
	spawn(gen)
	gen.rebuild_now()
	var height_layer := _layer(gen)
	var texture_layer := _layer(gen, TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	gen.paint_stamps(height_layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(0, 0, 0), 6.0, 3.0)])
	var tex := BrushStamp.new(BrushStamp.StrokeOp.TEXTURE, Vector3(0, 0, 0), 6.0, 1.0)
	tex.value = 1.0
	tex.falloff_lut = PackedFloat32Array([1.0, 1.0])
	gen.paint_stamps(texture_layer, [tex])
	gen.rebuild_now()
	t.check_almost_eq(height_layer.sample_world(Vector2(0, 0)), 3.0, "a 3 m height stroke at the origin",
		1e-6)
	t.check_almost_eq(texture_layer.sample_world(Vector2(0, 0)), 1.0, "and a full weight stroke", 1e-6)
	t.check_eq(texture_layer.get_data().get_format(), Image.FORMAT_R8, "the weight layer is R8")

	# Shrink 64 m -> 32 m (the data must keep its world position, the world outside is gone).
	var reqs: Array = []
	gen.paint_resample_requested.connect(func(o: float, n: float, og: int, ng: int) -> void:
		reqs.append([o, n, og, ng]))
	gen.terrain_size = 32.0
	t.check_eq(reqs, [[64.0, 32.0, 64, 64]], "the shrink asks, with both sizes and the grid")
	t.check(paint_of(gen).has_pending(), "and waits")
	gen.resample_pending_paint_layers(0)
	t.check(not paint_of(gen).has_pending(), "bilinear confirmed")
	t.check_eq(height_layer.get_data().get_format(), Image.FORMAT_RF, "the height layer stayed RF")
	t.check_eq(texture_layer.get_data().get_format(), Image.FORMAT_R8, "the weight layer stayed R8")
	gen.rebuild_now()
	t.check_almost_eq(height_layer.sample_world(Vector2(0, 0)), 3.0,
		"the stroke kept its amplitude through the shrink", 1e-3)
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "and the surface is still raised at the origin", 1e-3)
	t.check_almost_eq(texture_layer.sample_world(Vector2(0, 0)), 1.0, "the weight stroke kept its weight",
		1e-2)
	t.check_eq(height_layer.grid_size(), 64, "the paint grid itself did not change")
	t.check_in_range(float(height_layer.content_rect.size.x), 20.0, 28.0,
		"the same 12 m footprint is now %d px at 0.5 m/px (the grid is per terrain, not per metre)"
		% height_layer.content_rect.size.x)

	# A second shrink, answered with nearest instead of bilinear.
	gen.terrain_size = 16.0
	gen.resample_pending_paint_layers(1)
	gen.rebuild_now()
	t.check_almost_eq(height_layer.sample_world(Vector2(0, 0)), 3.0,
		"nearest keeps the stroke's core too", 1e-3)
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "and the surface", 1e-3)
	t.check_eq(height_layer.get_data().get_format(), Image.FORMAT_RF, "still RF")
	t.check_eq(texture_layer.get_data().get_format(), Image.FORMAT_R8, "still R8")

# =================================================================================================
# X10-20 — duplicate / rename a node x node_id stability x cached signatures
# =================================================================================================

## X10-20 - duplicate / rename a node × `node_id` stability × the cached signatures.
##
## Binding: `Unit.node_id` is `node.get_instance_id()` (plan_builder.gd:72), it is part of every unit
## signature and therefore of the compose signature, and `_compose_signature` / `_paint_signature`
## are the cache keys the next rebuild compares against (rebuild_controller.gd:184-189). A rename
## changes no instance id, so it must leave the signature alone (and the compose cache valid); a
## duplicate is a new instance and must invalidate it.
## Broken shape: a node id derived from the node *name* or the scene path - a rename then forces a
## full recompose (and, worse, breaks `unit_weights`, which is keyed by the same id), and a duplicate
## that keeps the id makes the two units indistinguishable in `plan.structure`.
func test_x10_20_duplicate_rename_vs_node_id_stability() -> void:
	var gen := _gen(64, 64.0)
	var field := _field(6.0)
	field.name = "Hill"
	gen.add_child(field)
	spawn(gen)
	gen.rebuild_now()
	var id_before := _rebuild_id(gen)
	var node_id := field.get_instance_id()
	t.check_eq(_unit_ids(gen), [node_id], "the unit id is the node's instance id")
	var signature := _signature(gen)
	t.check_eq(signature.contains(str(node_id)), true, "and appears in the plan signature")

	# RENAME: no rebuild at all, the cached signature stays valid.
	var compose_signature := gen.get_compose_signature()
	field.name = "RenamedHill"
	t.check_eq(_rebuild_id(gen), id_before, "a rename does not even request a rebuild")
	t.check_eq(field.get_instance_id(), node_id, "the node id is unchanged")
	t.check_eq(gen.get_compose_signature(), compose_signature, "and the cached compose signature too")
	# A rebuild that only adds a scatter node (not a plan unit) then proves the cache is still valid:
	# the request runs, the signature does not move and the compose is reused instead of re-run.
	var scatter := TerrainScatterNode.new()
	scatter.name = "Scat"
	scatter.mesh = BoxMesh.new()
	var reused_before := _compose_reused(gen)
	gen.add_child(scatter)
	t.check(gen.is_rebuilding(), "adding the scatter node requested a rebuild")
	gen.rebuild_now()
	t.check_eq(_signature(gen), signature, "which did not change the plan signature")
	t.check_eq(_compose_reused(gen), reused_before + 1, "so the compose was reused")
	t.check_eq(_rebuild_id(gen), id_before + 1, "with one rebuild id")

	# DUPLICATE: a new id, a new signature, a full recompose.
	var copy: TerrainFieldNode = field.duplicate()
	copy.name = "Hill"
	gen.add_child(copy)
	t.check(gen.is_rebuilding(), "the duplicate requests a rebuild")
	gen.rebuild_now()
	t.check_not_eq(copy.get_instance_id(), node_id, "the copy has its own instance id")
	t.check_eq(_unit_ids(gen), [node_id, copy.get_instance_id()], "and its own unit id, in scene order")
	t.check_not_eq(_signature(gen), signature, "the plan signature changed")
	t.check_eq(gen.get_unit_weights().keys().size(), 2, "unit_weights keys both ids")
	t.check_almost_eq(h_at(gen, 0, 0), 12.0, "and both fields compose", 1e-3)

# =================================================================================================
# X10-21 — editor viewport vs game path: what only exists in the editor
# =================================================================================================

## X10-21 - the editor viewport vs the game path: which of these members only exist in an editor
## session. Everything below is measured here; what cannot be measured is listed as UNTESTABLE with
## the manual check that decides it (and repeated as a row in `interactions/editor.md`).
##
## Binding: the addon asks `Engine.is_editor_hint()` in exactly four places (the rebuild debounce,
## the forced warnings, the load-rebuild flag and the LOD move floor) and reaches the editor only
## through `EditorInterface` (the camera, the dock theme, the selection, the resource picker). In a
## game build none of those classes can be instantiated.
## Broken shape: an editor-only object reached unconditionally from a runtime path - a headless or
## exported build that dies on `EditorInterface.get_editor_viewport_3d()` (the "works in the editor,
## black in the build" class of bug).
func test_x10_21_editor_viewport_vs_the_game_path() -> void:
	t.check(not Engine.is_editor_hint(), "this suite runs as a game build")
	for cls in ["EditorPlugin", "EditorNode3DGizmoPlugin", "EditorNode3DGizmo",
			"EditorContextMenuPlugin", "EditorResourcePicker", "EditorUndoRedoManager",
			"EditorInterface"]:
		t.check_eq(ClassDB.can_instantiate(cls), false, "%s is editor-only in this build" % cls)
	var gen := _gen(32, 32.0)
	spawn(gen)
	gen.rebuild_now()
	# The camera lookup has two branches: the 3D viewport in the editor, the game viewport here.
	var cam := Camera3D.new()
	cam.name = "GameCamera"
	spawn(cam)
	cam.current = true
	t.check_eq(gen.find_camera(), cam, "find_camera() returns the game viewport's camera")
	# The paint dock is the one tool surface that cannot be built at all: it reads the editor theme
	# and instantiates EditorResourcePicker (see test_regression_editor_api).
	var dock_src := _source("res://addons/terrainy/editor/panel/paint_dock.gd")
	t.check(dock_src.contains("EditorInterface.get_editor_theme()"),
		"the paint dock reads the editor theme (unavailable here)")
	t.check(dock_src.contains("EditorResourcePicker.new()"), "and instantiates an editor-only control")
	var gen_src := _source("res://addons/terrainy/gen/terrain_generator.gd")
	t.check(gen_src.count("Engine.is_editor_hint()") >= 4,
		"the four editor branches are all behind is_editor_hint()")
	t.skip("UNTESTABLE, the editor-only list (each needs an open editor; the manual check is in"
		+ " interactions/editor.md): (1) the 150 ms debounce as applied (drag a slider -> one rebuild"
		+ " per pause, not per frame); (2) warn_enabled forced on (the warning flood in the Output"
		+ " panel); (3) auto_update=false suppressing the scene-load rebuild (reopen the scene,"
		+ " rebuild id stays 0); (4) the LOD editor move floor (orbit the 3D view, no LOD churn);"
		+ " (5) _handles()/_edit() and the toolbar visibility; (6) a gizmo handle drag; (7) the"
		+ " EditorUndoRedoManager action per stroke; (8) the paint dock buttons;"
		+ " (9) the resample dialog's two buttons and its Cancel rollback; (10) _save_external_data on"
		+ " Ctrl+S; (11) the '_forward_3d_gui_input' brush events and the drawn brush ring")

# =================================================================================================
# X10-22 — the binding caps
# =================================================================================================

## X10-22 - the binding caps of this area: a brush `radius` below one paint pixel and a
## `texture_index` past the palette, on a 64-cell terrain with a 256 px paint grid.
##
## Binding: 64 m over 256 paint pixels is 0.25 m per pixel, so `radius = 0.2` is smaller than one
## pixel and the stamp rect is 3-4 px wide. The falloff used to be evaluated at each pixel's CENTRE
## only, so the whole energy of a sub-pixel brush landed in whichever pixel centre happened to be
## inside the radius: 1 px at full strength when the brush sat on a pixel centre, 3 px at a fraction
## of the strength 0.1 m off it - the smallest brush was a lottery (IX28). The deposit is now the mean
## of the falloff over the pixel footprint, so the energy it lays down does not depend on where the
## brush centre falls inside a pixel. The palette is two layers wide, so `texture_index = 2` is the
## first index that no claim plane exists for (IX07, the other half of this row).
## Broken shape: a sub-pixel brush that paints ONE pixel at full strength (the lottery above), or one
## that paints nothing because the centre distance is compared against the pixel size instead of the
## radius, or a deposit whose total jumps as the brush centre moves inside a pixel.
func test_x10_22_binding_cap_sub_pixel_radius_and_texture_index() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.paint_layer_grid = 256
		var a := TerrainyTextureLayer.new()
		a.layer_name = "A"
		var b := TerrainyTextureLayer.new()
		b.layer_name = "B"
		g.texture_layers = [a, b])
	spawn(gen)
	gen.rebuild_now()
	var layer := _layer(gen)
	t.check_eq(layer.grid_size(), 256, "the paint grid is 256 px")
	t.check_almost_eq(64.0 / 256.0, 0.25, "so one pixel is 0.25 m", 1e-9)

	# A hard 0.2 m disc centred exactly on a pixel centre. Its whole area is 0.1256 m^2, i.e. 2.011
	# paint pixels of 0.0625 m^2 - that is what the deposit has to add up to, wherever the centre sits.
	var expected_energy := PI * 0.2 * 0.2 / (0.25 * 0.25)
	var s := BrushStamp.new(BrushStamp.StrokeOp.RAISE, Vector3(0.125, 0, 0.125), 0.2, 1.0)
	s.falloff_lut = PackedFloat32Array([1.0, 1.0])
	var rect := gen.paint_stamps(layer, [s])
	t.check_eq(rect, Rect2i(127, 127, 4, 4), "the stamp rect claims 4x4 px for a 0.4 m disc")
	t.check(_painted_px(layer) > 1,
		"the disc overlaps %d pixel footprints (was: exactly 1 pixel, at full strength)" % _painted_px(layer))
	t.check_almost_eq(layer.sample_world(Vector2(0.125, 0.125)), 1.0,
		"the pixel the centre sits in is fully covered", 1e-6)
	t.check_almost_eq(_energy(layer), expected_energy,
		"and the deposit is the disc's area in paint pixels (%.3f px)" % expected_energy, 0.12)

	# The same brush 0.1 m off the pixel centre, with the brush's own linear falloff. The energy must
	# not change - only how it is spread over the pixels the disc touches.
	var gen2 := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.paint_layer_grid = 256
		var a := TerrainyTextureLayer.new()
		a.layer_name = "A"
		var b := TerrainyTextureLayer.new()
		b.layer_name = "B"
		g.texture_layers = [a, b])
	spawn(gen2)
	gen2.rebuild_now()
	var layer2 := _layer(gen2)
	var brush := BrushTool.new()
	brush.generator = gen2
	brush.op = BrushStamp.StrokeOp.RAISE
	brush.radius = 0.2
	brush.strength = 1.0
	brush.height_scale = 1.0
	# The sweep: the brush centre walks across one paint pixel in 0.05 m steps.
	var energies: Array = []
	var centres: Array = []
	var counts: Array = []
	for step in 5:
		var run := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
			g.paint_layer_grid = 256
			var a := TerrainyTextureLayer.new()
			a.layer_name = "A"
			var b := TerrainyTextureLayer.new()
			b.layer_name = "B"
			g.texture_layers = [a, b])
		spawn(run)
		run.rebuild_now()
		var rlayer := _layer(run)
		var offset := 0.05 * float(step)
		brush.generator = run
		run.paint_stamps(rlayer, [_brush_stamp(brush, Vector3(0.125 + offset, 0, 0.125 + offset))])
		energies.append(_energy(rlayer))
		centres.append(rlayer.sample_world(Vector2(0.125, 0.125)))
		counts.append(_painted_px(rlayer))
	var spread: float = (energies.max() - energies.min()) / energies.max()
	t.check(spread < 0.05,
		("the deposited energy is continuous in the brush centre (%.3f..%.3f, %.1f %% spread over "
			+ "0.2 m; it lands on %s pixels)") % [
			energies.min(), energies.max(), spread * 100.0, str(counts)])
	for i in energies.size():
		t.check_in_range(energies[i], 0.55, 0.65,
			"step %d: a 0.2 m linear-falloff brush always deposits ~0.60 px" % i)
	# What the brush centre sees still follows the falloff: sliding off the pixel lowers the pixel's
	# share monotonically instead of dropping it to 0.2 of the strength in one jump.
	for i in range(1, centres.size()):
		t.check(centres[i] < centres[i - 1] + 1e-4,
			"step %d: the pixel the brush slides off reads %.3f (was %.3f)" % [
				i, centres[i], centres[i - 1]])

	# One more sweep target for the row's own recorded reading: 0.1 m off the pixel centre.
	var off := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.paint_layer_grid = 256
		var a := TerrainyTextureLayer.new()
		a.layer_name = "A"
		var b := TerrainyTextureLayer.new()
		b.layer_name = "B"
		g.texture_layers = [a, b])
	spawn(off)
	off.rebuild_now()
	var off_layer := _layer(off)
	brush.generator = off
	off.paint_stamps(off_layer, [_brush_stamp(brush, Vector3(0.225, 0, 0.225))])
	t.check(_painted_px(off_layer) >= 3,
		"3+ pixels carry the footprint overlap (%d)" % _painted_px(off_layer))
	t.check_in_range(off_layer.sample_world(Vector2(0.125, 0.125)), 0.2, 0.3,
		("the centre pixel reads %.3f - the mean of the falloff over its footprint, not the LUT at "
			+ "0.141 m from a 0.2 m brush") % off_layer.sample_world(Vector2(0.125, 0.125)))
	t.check(_energy(off_layer) > 0.55, "and the disc still deposits its whole area")

	# texture_index past a two-entry palette: refused, not painted into a slice that doesn't exist.
	var brush2 := BrushTool.new()
	brush2.generator = gen2
	brush2.op = BrushStamp.StrokeOp.TEXTURE
	brush2.texture_index = 2
	brush2.radius = 4.0
	brush2._begin_stroke(Vector3(4.0, gen2.get_height_at(Vector3(4, 0, 4)), 4.0), false)
	brush2._end_stroke()
	t.check_eq(_texture_layers(gen2).size(), 0, "texture_index 2 past a 2-entry palette creates no layer")
	t.check_eq(paint_of(gen2).refused_strokes, 1, "the stroke is refused")
	t.check_eq(paint_of(gen2).refused_targets.size(), 1, "with one reported target")
	gen2.rebuild_now()
	t.check_eq(gen2.get_weight_planes()["claims"].size(), 2,
		"and the plane builder still allocates one claim plane per palette entry (2)")
	t.check(not layer2.has_data(), "the refused TEXTURE stroke left the height layer empty")
	t.check_eq(layer2.revision, 0, "and unrevised - nothing was painted")
	# The valid slot paints and binds: 1.0 in the plane of the palette layer it named.
	brush2.texture_index = 1
	brush2._begin_stroke(Vector3(4.0, gen2.get_height_at(Vector3(4, 0, 4)), 4.0), false)
	brush2._end_stroke()
	var tex_layers: Array = _texture_layers(gen2)
	t.check_eq(tex_layers.size(), 1, "texture_index 1 creates the layer it can address")
	t.check(tex_layers[0].texture_layer == gen2.texture_layers[1], "bound to palette layer B")
	gen2.rebuild_now()
	t.check_eq(gen2.get_weight_planes()["claims"].size(), 2, "still two palette planes")
