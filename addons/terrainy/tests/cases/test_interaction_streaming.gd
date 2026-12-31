extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X9**: the streaming ranges (`view_distance`, `collision_range`,
## `navigation_range`) × the data they gate (mesh, collider, navmesh, heightmap) × the LOD policy
## (`enable_lod`, `lod_distances`, `lod_auto`, `lod_levels`, `lod_pixel_error`, `lod_hysteresis`,
## `lod_cooldown_ms`, `chunk_resolution`, `chunk_size`).
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x9.md (rows X9-01..X9-13) plus the six bullets
## the card body names on top of it (X9-14..X9-19) and the binding-cap row X9-20.
##
## Both members are live in one scene in every case. The observable is never "the export holds the
## new number":
##   - `ChunkApplier.mesh_step()` against `LodController.step_for()` and the **vertex count of the
##     mesh that was really built** (the two derivations are duplicated code),
##   - `chunk.lod_level` histograms, `LodController.stats()` (`changes`, `flips`, `suppressed`,
##     `distances`) and the switch distances themselves,
##   - residency: `ChunkManager.resident_chunks()` / `streamed_out_chunks()`, `chunk.streamed_in`,
##     `chunk.build_queued`,
##   - the released state: `collision_shape.shape`, `collision_shape.disabled`, `chunk.heightmap`,
##     `chunk.collider_source_hash` / `nav_source_hash`, `chunk.nav_dirty`, tile `revision`,
##   - the nav products: the live `NavigationRegion3D` per tile, its `NavigationMesh` vertex count,
##     polygon area and an XZ point-in-polygon probe,
##   - the LOD skirt surface (surface 1) and `chunk.skirt_edges`,
##   - the frame accountant (`can_spend_tail`) and the `tail_deferred` / `all_applied` counters.
##
## Navigation bakes are driven with explicit ticks (`bake_navigation(true)` or `_process()` with
## `_collision_ref_frame = -1` so a moved camera is seen), never with a sleep, and the template's
## cell is coarse (`cell_size = 4` over 1 m terrain cells) so a 128 m tile bakes in ~150 ms. Every
## fixture is <= 256 cells.
##
## One defect used to be encoded as `t.skip("KNOWN GAP: ...")` beside the measured value (X9-19: a
## grown `navigation_range` did not arm the bake queue) and X9-10's dead `max_worker_threads`; both are
## fixed (register IX05 / IX32) and now assert the behaviour instead.
## X9-11's prime-cell case is a capability gap with the same shape.
## The editor-only branch of X9-08 (and the rendered-pixel questions elsewhere) are `UNTESTABLE`
## in the report with the windowed/editor command that would decide them, never guessed here.

const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")

var _root_size_before: Vector2i = Vector2i.ZERO
var _cam: Camera3D = null

func after_all() -> void:
	if _root_size_before != Vector2i.ZERO:
		tree.root.size = _root_size_before
		_root_size_before = Vector2i.ZERO
	super.after_all()

# --- fixtures -----------------------------------------------------------------------------------

## A generator that settles deterministically: no worker threads, no nav debounce, LOD off.
func _gen(resolution: int = 128, size: float = 128.0, configure: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false
		g.navigation_debounce_ms = 0
		g.enable_lod = false
		if configure.is_valid():
			configure.call(g)
	)

## The one camera of a case. The viewport is sized explicitly (1280x720) because `lod_auto` derives
## its switch distances from the viewport height.
func _camera(position: Vector3) -> Camera3D:
	if _cam == null or not is_instance_valid(_cam):
		if _root_size_before == Vector2i.ZERO:
			_root_size_before = tree.root.size
		tree.root.size = Vector2i(1280, 720)
		_cam = Camera3D.new()
		_cam.name = "ProbeCamera"
		_cam.fov = 70.0
		spawn(_cam)
		_cam.current = true
	_cam.global_position = position
	return _cam

## A coarse navigation template: 4 m cells over 1 m terrain cells, so one 128 m tile bakes in
## ~150 ms instead of ~1.3 s. `agent_*` are whole voxels of `cell_height` to keep the bake quiet.
func _nav_template() -> NavigationMesh:
	var mesh := NavigationMesh.new()
	mesh.cell_size = 4.0
	mesh.cell_height = 1.0
	mesh.agent_radius = 1.0
	mesh.agent_height = 2.0
	mesh.agent_max_climb = 1.0
	return mesh

## One LOD + residency pass at an explicit clock. The camera is re-armed (`_lod_camera = INF`) so the
## 16 m move floor and the 250 ms refresh interval cannot swallow the call.
func _lod(gen: TerrainGenerator, now_msec: int) -> void:
	applier_of(gen)._lod_camera = Vector3.INF
	applier_of(gen).update_lod(now_msec)

## One generator frame. `_collision_ref_frame = -1` drops the per-frame cache of the physics/nav
## reference point, so a camera that moved inside this frame is seen by the range passes.
func _tick(gen: TerrainGenerator, count: int = 1) -> void:
	for i in count:
		applier_of(gen)._collision_ref_frame = -1
		step(gen)

## Bake every dirty tile synchronously and immediately.
func _bake(gen: TerrainGenerator) -> void:
	applier_of(gen).mark_all_nav_dirty()
	gen.bake_navigation(true)

## Run frames until the bake queue is idle - at least one, at most [param limit]. The floor of one
## frame matters: the range pass only *sees* a new `navigation_range` when a frame runs it, so a pump
## that skips the frame would report the state from before the assignment. The budget is the point:
## the bake is asynchronous, so a wait that is not bounded can hang the whole suite. Returns the
## number of frames it took, which is the number a caller checks against its own expectation.
func _pump_nav(gen: TerrainGenerator, limit: int = 24) -> int:
	var frames := 0
	while frames < limit:
		_tick(gen, 1)
		frames += 1
		if applier_of(gen).nav_due_msec == 0 and applier_of(gen).nav_in_flight == 0 \
				and not applier_of(gen).pipeline.has_nav_work():
			break
	return frames

## The `worker_threads_inert` records of a generator's applier, or an empty dictionary on a build that
## has no such channel. `Object.get()` is used so a missing channel reads as "reports nothing", not as
## a script error that hides which assertion failed.
func _inert_records(gen: TerrainGenerator) -> Dictionary:
	var records = applier_of(gen).get("worker_threads_inert")
	return records.duplicate(true) if records is Dictionary else {}

func _level_histo(gen: TerrainGenerator) -> Dictionary:
	var histo := {}
	for chunk in gen.get_chunk_manager().chunks.values():
		var level: int = chunk.lod_level
		histo[level] = int(histo.get(level, 0)) + 1
	return histo

func _verts(chunk) -> int:
	if chunk == null or chunk.mesh_instance == null or chunk.mesh_instance.mesh == null:
		return 0
	return (chunk.mesh_instance.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()

func _surfaces(chunk) -> int:
	if chunk == null or chunk.mesh_instance == null or chunk.mesh_instance.mesh == null:
		return 0
	return chunk.mesh_instance.mesh.get_surface_count()

func _shapes(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.collision_shape != null and chunk.collision_shape.shape != null:
			n += 1
	return n

## Collision shapes that were switched off rather than dropped.
func _disabled_shapes(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.collision_shape != null and chunk.collision_shape.disabled:
			n += 1
	return n

## Live navigation regions with a mesh, whatever the layout (tile or per chunk).
func _regions(gen: TerrainGenerator) -> Array:
	var out := []
	var chunks = gen.get_chunk_manager()
	for key in chunks.nav_tiles:
		var tile = chunks.nav_tiles[key]
		if tile.region != null and is_instance_valid(tile.region) and tile.region.navigation_mesh != null:
			out.append(tile)
	for chunk in chunks.chunks.values():
		if chunk.nav_region != null and is_instance_valid(chunk.nav_region) \
				and chunk.nav_region.navigation_mesh != null:
			out.append(chunk.nav_region)
	return out

func _dirty_nav(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.nav_dirty:
			n += 1
	return n

func _region_of(node):
	if node == null:
		return null
	return node if node is NavigationRegion3D else node.region

func _region_offset(node) -> Vector2:
	var region_node = _region_of(node)
	return Vector2(region_node.position.x, region_node.position.z) if region_node != null else Vector2.ZERO

## Navigation mesh area over the XZ plane, in square metres. Accepts a NavTile or a region node.
func _nav_area(node) -> float:
	var region_node = _region_of(node)
	if region_node == null or not is_instance_valid(region_node) or region_node.navigation_mesh == null:
		return 0.0
	var mesh: NavigationMesh = region_node.navigation_mesh
	var v: PackedVector3Array = mesh.get_vertices()
	var area := 0.0
	for i in mesh.get_polygon_count():
		var poly: PackedInt32Array = mesh.get_polygon(i)
		for k in range(1, poly.size() - 1):
			var a := Vector2(v[poly[0]].x, v[poly[0]].z)
			var b := Vector2(v[poly[k]].x, v[poly[k]].z)
			var c := Vector2(v[poly[k + 1]].x, v[poly[k + 1]].z)
			area += 0.5 * absf((b - a).cross(c - a))
	return area

## True when a navmesh polygon covers the world XZ point [param point].
func _nav_covers(node, point: Vector2) -> bool:
	var region_node = _region_of(node)
	if region_node == null or not is_instance_valid(region_node) or region_node.navigation_mesh == null:
		return false
	var mesh: NavigationMesh = region_node.navigation_mesh
	var v: PackedVector3Array = mesh.get_vertices()
	var p: Vector2 = point - _region_offset(node)
	for i in mesh.get_polygon_count():
		var poly: PackedInt32Array = mesh.get_polygon(i)
		for k in range(1, poly.size() - 1):
			var a := Vector2(v[poly[0]].x, v[poly[0]].z)
			var b := Vector2(v[poly[k]].x, v[poly[k]].z)
			var c := Vector2(v[poly[k + 1]].x, v[poly[k + 1]].z)
			var s := (b - a).cross(p - a)
			var tt := (c - b).cross(p - b)
			var u := (a - c).cross(p - c)
			if (s >= 0.0 and tt >= 0.0 and u >= 0.0) or (s <= 0.0 and tt <= 0.0 and u <= 0.0):
				return true
	return false

## Number of samples that differ between two composed maps (PackedByteArray.hash() does not exist
## in 4.7.2 mono, so the maps are compared sample for sample).
func _samples_differ(a: PackedFloat32Array, b: PackedFloat32Array) -> int:
	var n: int = mini(a.size(), b.size())
	var differ: int = absi(a.size() - b.size())
	for i in n:
		if a[i] != b[i]:
			differ += 1
	return differ

## Pump the generator's own frame loop until the rebuild it started on entering the tree is done.
## This is the budgeted path (`chunk_apply_budget_ms`), unlike `rebuild_now()`'s synchronous drain.
func _settle_frames(gen: TerrainGenerator, budget_ms: int = 20000) -> int:
	var frames := 0
	var deadline := Time.get_ticks_msec() + budget_ms
	while gen.is_rebuilding() and Time.get_ticks_msec() < deadline:
		step(gen)
		frames += 1
		OS.delay_usec(200)
	return frames

# --- X9-01: chunk_resolution x the chunk's cell count -------------------------------------------

## Binding: `mesh_step`/`step_for` derive `base = cells / chunk_resolution` and then fit the result
## **down** to a divisor of `cells - 1`. A 128-cell chunk with `chunk_resolution = 96` gives
## `base = 1`, i.e. **no decimation at all** - the same mesh as `chunk_resolution = 0` - while 64
## gives `base = 2` and a quarter of the vertices.
## Broken shape: a step that rounds the divisor *up* (96 would decimate by 2, giving 65x65 where the
## no-cap fixture builds 129x129), or `mesh_step` and `LodController.step_for` disagreeing (they are
## two copies of the same derivation; a divergence misaligns both seams and collision).
func test_x9_01_chunk_resolution_vs_the_chunk_s_cell_count() -> void:
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 128))
	var chunks = gen.get_chunk_manager()
	var chunk = chunks.chunks[Vector2i(0, 0)]
	var steps := {}
	var verts := {}
	for cr in [0, 64, 96]:
		gen.chunk_resolution = cr
		var step: int = applier_of(gen).mesh_step(chunk)
		steps[cr] = step
		t.check_eq(applier_of(gen).lod.step_for(chunk), step,
			"chunk_resolution %d: mesh_step and LodController.step_for agree" % cr)
		chunks.mark_dirty(chunk)
		gen.rebuild_now()
		verts[cr] = _verts(chunk)
	print("X9-01 128 cells, chunk_size 128: cr 0 -> step %d / %d verts, cr 64 -> step %d / %d verts, cr 96 -> step %d / %d verts" % [
		steps[0], verts[0], steps[64], verts[64], steps[96], verts[96]])
	t.check_eq(steps[0], 1, "no cap: step 1")
	t.check_eq(steps[64], 2, "chunk_resolution 64 halves the 128-cell chunk")
	t.check_eq(steps[96], 1, "chunk_resolution 96 computes base 1 -> no decimation")
	t.check_eq(verts[64], 65 * 65, "the built mesh really is 65x65 at chunk_resolution 64")
	t.check_eq(verts[96], verts[0], "chunk_resolution 96 builds the same 129x129 mesh as no cap")
	t.check_eq(verts[0], 129 * 129, "and 129x129 is the uncapped mesh")
	t.check(verts[96] > verts[64] * 3, "the 96 cap costs %d verts against the 64 cap's %d" % [verts[96], verts[64]])

# --- X9-02: lod_levels x lod_distances.size() ---------------------------------------------------

## Binding: with `lod_auto = false` the number of levels is the **array length** of `lod_distances`
## and `lod_levels` is never read; with `lod_auto = true` the count is `lod_levels`. A one-entry
## array therefore caps the terrain at level 1 whatever `lod_levels` says.
## Broken shape: a level count that is `min(lod_levels, distances.size())` or that honours
## `lod_levels` with auto off (the two configurations would no longer agree, and the auto count
## would follow the array).
func test_x9_02_lod_levels_vs_lod_distances_size() -> void:
	var gen := _gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([3.0])
		g.lod_levels = 4
		g.lod_cooldown_ms = 0)
	build(gen)
	_camera(Vector3(0.0, 60.0, 300.0))
	_lod(gen, 1000)
	var histo_4 := _level_histo(gen)
	var distances_off: PackedFloat32Array = applier_of(gen).lod.stats()["distances"]
	t.check_eq(distances_off.size(), 1, "auto off: the switch set is the one-entry array")
	t.check_eq(int(histo_4.get(1, 0)), 16, "auto off: every chunk reaches level 1 (one threshold)")
	gen.lod_levels = 1
	_lod(gen, 1500)
	var histo_1 := _level_histo(gen)
	print("X9-02 auto off, distances [3]: lod_levels 4 -> %s, lod_levels 1 -> %s, distances %s" % [
		str(histo_4), str(histo_1), str(distances_off)])
	t.check_eq(histo_1, histo_4, "lod_levels is not read while lod_auto is off")
	gen.lod_auto = true
	gen.lod_levels = 4
	gen.lod_pixel_error = 8.0
	_lod(gen, 2000)
	var histo_auto := _level_histo(gen)
	var distances_on: PackedFloat32Array = applier_of(gen).lod.stats()["distances"]
	var max_auto: int = 0
	for level in histo_auto:
		max_auto = maxi(max_auto, int(level))
	print("X9-02 auto on, lod_levels 4: distances %s, histo %s" % [str(distances_on), str(histo_auto)])
	t.check_eq(distances_on.size(), 4, "auto on: the derived set has lod_levels entries")
	t.check_eq(max_auto, 3, "auto on: chunks reach level 3, i.e. past the one-entry cap")
	t.check(max_auto > 0 and int(histo_4.get(0, 0)) == 0,
		"the same scene is capped at level 1 by the array and reaches level 3 when derived")

# --- X9-03: lod_hysteresis x camera travel (0.5 x distances[0] cap) ----------------------------

## Binding: refining needs `distance < d * (1 - margin) - travel`, where `travel` is the metres the
## camera covered since the last evaluation, capped at `0.5 * distances[0]`. At a 5 % margin and a
## 50 m travel the right-hand side of the first threshold is 45 m, so a chunk 48 m away can never
## refine back to level 0 while the camera keeps moving - and refines immediately once it parks.
## Broken shape: a travel term that is a fixed fraction of the distance (the parked pass would not
## change anything), or a travel term missing altogether (the 48 m chunk refines on the moving pass
## too, and the band the class exists for is gone).
func test_x9_03_lod_hysteresis_vs_camera_travel() -> void:
	var distances := PackedFloat32Array([100.0, 200.0, 300.0])
	t.check_eq(LodController.level_with_hysteresis(48.0, 1, distances, 0.05, 50.0), 1,
		"48 m, 5 % margin, 50 m of travel: no refine")
	t.check_eq(LodController.level_with_hysteresis(48.0, 1, distances, 0.05, 0.0), 0,
		"the same distance with a parked camera refines")
	t.check_eq(LodController.level_with_hysteresis(48.0, 1, distances, 0.05, 40.0), 0,
		"44 m of travel still refines (45 m threshold is not reached)")
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])
		g.lod_hysteresis = 0.05
		g.lod_cooldown_ms = 0))
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	# 168 m away: one threshold passed, the chunk coarsens to level 1.
	_camera(Vector3(-48.0, 40.0, 136.0))
	applier_of(gen).update_lod(1000)
	t.check_eq(chunk.lod_level, 1, "168 m coarsens the chunk to level 1")
	var verts_coarse := _verts(chunk)
	# Teleport to 48 m from the same chunk: the 184 m move is capped at 50 m of travel. The LOD
	# clock is NOT re-armed here (that would zero the travel term this row is about).
	_camera(Vector3(-48.0, 40.0, 16.0))
	applier_of(gen).update_lod(1400)
	var distance: float = LodController.distance_to_bounds(chunk.world_bounds, Vector2(-48.0, 16.0))
	var travel: float = applier_of(gen).lod.travel_metres()
	print("X9-03 teleport to %.1f m: travel %.1f m, level %d (refine threshold %.1f m)" % [
		distance, travel, chunk.lod_level, 100.0 * 0.95 - travel])
	t.check_almost_eq(distance, 48.0, "the chunk really is 48 m away", 0.5)
	t.check_almost_eq(travel, 50.0, "the move is capped at half the first switch distance", 0.5)
	t.check_eq(chunk.lod_level, 1, "a moving camera cannot refine a 48 m chunk at a 5 % margin")
	applier_of(gen).update_lod(1800)
	print("X9-03 parked pass: travel %.1f m, level %d, verts %d -> %d" % [
		applier_of(gen).lod.travel_metres(), chunk.lod_level, verts_coarse, _verts(chunk)])
	t.check_almost_eq(applier_of(gen).lod.travel_metres(), 0.0, "the parked pass has no travel", 0.0001)
	t.check_eq(chunk.lod_level, 0, "the same position refines once the camera is parked")
	t.check(_verts(chunk) > verts_coarse, "the refined mesh has more vertices (%d > %d)" % [
		_verts(chunk), verts_coarse])

# --- X9-04: lod_auto x lod_distances -----------------------------------------------------------

## Binding: `lod_auto` discards the array entirely - and `_same_distances` compares the *derived*
## values, so editing `lod_distances` while auto is on does not even register as a policy change
## (no rebuild request, no immediate re-evaluation). Turning auto off makes the same array the
## policy at once.
## Broken shape: an auto path that still reads the array (the distances would move with the edit),
## or an array edit that is taken as a policy change while auto is on (levels would jump).
func test_x9_04_lod_auto_vs_lod_distances() -> void:
	var gen := _gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = true
		g.lod_pixel_error = 8.0
		g.lod_levels = 3
		g.lod_cooldown_ms = 0)
	build(gen)
	_camera(Vector3(0.0, 60.0, 300.0))
	_lod(gen, 1000)
	var before: PackedFloat32Array = applier_of(gen).lod.stats()["distances"]
	var histo_before := _level_histo(gen)
	var changes_before: int = int(applier_of(gen).lod.stats()["changes"])
	gen.lod_distances = PackedFloat32Array([1000.0])
	_lod(gen, 2000)
	var after: PackedFloat32Array = applier_of(gen).lod.stats()["distances"]
	print("X9-04 auto on: distances %s -> %s, level changes counted %d -> %d" % [
		str(before), str(after), changes_before, int(applier_of(gen).lod.stats()["changes"])])
	t.check_eq(after.size(), before.size(), "auto on: the array edit does not change the set size")
	var same := true
	for i in before.size():
		same = same and is_equal_approx(before[i], after[i])
	t.check(same, "auto on: the derived distances are untouched by the array edit")
	t.check_eq(_level_histo(gen), histo_before, "auto on: no chunk changes level")
	t.check_eq(int(applier_of(gen).lod.stats()["changes"]), changes_before,
		"auto on: the edit is not a policy change (the change counter does not move)")
	gen.lod_auto = false
	_lod(gen, 3000)
	var off_distances: PackedFloat32Array = applier_of(gen).lod.stats()["distances"]
	print("X9-04 auto off: distances %s, level changes %d, histo %s" % [
		str(off_distances), int(applier_of(gen).lod.stats()["changes"]), str(_level_histo(gen))])
	t.check_eq(off_distances.size(), 1, "auto off: the one-entry array is the policy")
	t.check_almost_eq(off_distances[0], 1000.0, "auto off: the array value is used verbatim", 0.0001)
	t.check(int(applier_of(gen).lod.stats()["changes"]) > changes_before,
		"auto off: the same array edit applies immediately (%d level changes)" % (
			int(applier_of(gen).lod.stats()["changes"]) - changes_before))
	t.check_eq(int(_level_histo(gen).get(0, 0)), 16, "auto off with a 1000 m threshold: every chunk back to level 0")

# --- X9-05: lod_pixel_error x cell_size x viewport height --------------------------------------

## Binding: `level_zero = cell * H / (2 * tan(fov/2) * pixel_error)`. `H` is the camera viewport's
## visible height; a camera that is not in a viewport (tools, a bake, a detached camera) falls back
## to the project's `display/window/size/viewport_height` - measured 648 here, not the 1080 the code
## comment claims. Doubling the viewport height doubles every switch distance, doubling the cell
## doubles them again.
## Broken shape: a hard-coded 1080 fallback (the detached and the in-tree camera would disagree by
## the same factor at every viewport), or a `level_zero` that ignores the cell size (the 256 m /
## 128-cell fixture would give the same distances as the 128 m / 128-cell one).
func test_x9_05_lod_pixel_error_vs_cell_size_and_viewport() -> void:
	var gen := _gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = true
		g.lod_pixel_error = 1.5
		g.lod_levels = 3)
	build(gen)
	_camera(Vector3(0.0, 60.0, 300.0))
	var cell: float = gen.get_grid().cell
	var pe: float = gen.lod_pixel_error
	var tan_half: float = tan(deg_to_rad(_cam.fov) * 0.5)
	tree.root.size = Vector2i(1280, 720)
	var d720: PackedFloat32Array = applier_of(gen).lod.distances_for(_cam, gen.get_grid())
	tree.root.size = Vector2i(1280, 1440)
	var d1440: PackedFloat32Array = applier_of(gen).lod.distances_for(_cam, gen.get_grid())
	tree.root.size = Vector2i(1280, 720)
	var detached := Camera3D.new()
	detached.fov = 70.0
	var d_fallback: PackedFloat32Array = applier_of(gen).lod.distances_for(detached, gen.get_grid())
	detached.free()
	var project_h: float = float(ProjectSettings.get_setting("display/window/size/viewport_height", 1080))
	var expected_720: float = cell * 720.0 / (2.0 * tan_half * pe)
	var expected_fallback: float = cell * project_h / (2.0 * tan_half * pe)
	print("X9-05 cell %.2f, fov %.0f, pixel_error %.1f: 720p %s, 1440p %s, detached fallback %s (project viewport_height %.0f)" % [
		cell, _cam.fov, pe, str(d720), str(d1440), str(d_fallback), project_h])
	t.check_almost_eq(d720[0], expected_720, "the 720 p viewport gives cell*H/(2*tan*pe)", 0.5)
	t.check_almost_eq(d1440[0] / d720[0], 2.0, "doubling the viewport height doubles the distances", 0.001)
	t.check_almost_eq(d_fallback[0], expected_fallback, "a camera without a viewport falls back to the project height", 0.5)
	t.check_almost_eq(d_fallback[0] / d720[0], project_h / 720.0,
		"the fallback differs from the real viewport by the height ratio", 0.001)
	# The cell member: the same 128 cells over twice the ground.
	var wide := build(_gen(128, 256.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = true
		g.lod_pixel_error = 1.5
		g.lod_levels = 3))
	var d_wide: PackedFloat32Array = applier_of(wide).lod.distances_for(_cam, wide.get_grid())
	print("X9-05 cell %.2f: distances %s (%.2fx the %.2f m cell)" % [
		wide.get_grid().cell, str(d_wide), d_wide[0] / d720[0], cell])
	t.check_almost_eq(d_wide[0] / d720[0], 2.0, "a 2 m cell doubles level_zero", 0.001)

# --- X9-06: view_distance x the last entry of lod_distances ------------------------------------

## Binding: `view_distance` bounds *residency* and the last `lod_distances` entry bounds *quality*;
## the two are independent numbers. A view distance beyond the last switch distance keeps chunks
## resident at the coarsest level - a ring that never refines however much residency it is given -
## while a chunk at 26 m (> the 24 m last distance) is still resident inside a 30 m view distance.
## Broken shape: a residency radius derived from the LOD distances (shrinking the view distance
## would change the levels), or an eviction that also clamps the level (the 26 m chunk would drop to
## the level its distance implies and the histogram would follow the view distance).
func test_x9_06_view_distance_vs_the_last_lod_distance() -> void:
	var gen := _gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([8.0, 16.0, 24.0])
		g.lod_hysteresis = 0.0
		g.lod_cooldown_ms = 0)
	build(gen)
	_camera(Vector3(0.0, 40.0, 26.0))
	var probe_key := Vector2i(4, 3)
	var probe = gen.get_chunk_manager().chunks[probe_key]
	var distance: float = LodController.distance_to_bounds(probe.world_bounds, Vector2(0.0, 26.0))
	var results := {}
	for view in [30.0, 25.0, 96.0]:
		gen.view_distance = view
		_lod(gen, 1000 + int(view))
		var resident := 0
		var coarse_ring := 0
		for chunk in gen.get_chunk_manager().chunks.values():
			if not chunk.streamed_in:
				continue
			resident += 1
			if chunk.lod_level >= 3:
				var d: float = LodController.distance_to_bounds(chunk.world_bounds, Vector2(0.0, 26.0))
				if d > 24.0:
					coarse_ring += 1
		results[view] = {
			"resident": resident,
			"ring": coarse_ring,
			"histo": _level_histo(gen),
			"probe_in": probe.streamed_in,
			"probe_level": probe.lod_level,
		}
	print("X9-06 chunk %s is %.1f m away (last switch distance 24 m): view 30 -> in %s level %d, view 25 -> in %s level %d" % [
		str(probe_key), distance, str(results[30.0]["probe_in"]), int(results[30.0]["probe_level"]),
		str(results[25.0]["probe_in"]), int(results[25.0]["probe_level"])])
	print("X9-06 resident: view 30 -> %d/64 (%d coarse beyond 24 m), view 25 -> %d/64, view 96 -> %d/64 (%d coarse beyond 24 m)" % [
		int(results[30.0]["resident"]), int(results[30.0]["ring"]),
		int(results[25.0]["resident"]), int(results[96.0]["resident"]), int(results[96.0]["ring"])])
	t.check(distance > 25.5 and distance < 26.5, "the probe chunk sits 26 m out (%.1f m)" % distance)
	t.check_eq(probe.lod_level, 3, "and it is at the coarsest level")
	t.check(bool(results[30.0]["probe_in"]), "a 30 m view distance keeps it resident")
	t.check(not bool(results[25.0]["probe_in"]), "a 25 m view distance releases it")
	t.check_eq(results[30.0]["histo"], results[96.0]["histo"], "the levels do not follow the view distance")
	t.check_eq(results[30.0]["histo"], results[25.0]["histo"], "released chunks keep their level too")
	t.check(int(results[96.0]["ring"]) >= 20,
		"a 96 m view distance keeps %d chunks resident at the coarsest level" % int(results[96.0]["ring"]))
	t.check(int(results[96.0]["resident"]) > int(results[30.0]["resident"]),
		"residency grows with the view distance while the levels do not")

# --- X9-07: lod_hysteresis x view_distance (one export, two gates) -----------------------------

## Binding: `evict_beyond(cam, view_distance, host.lod_hysteresis)` reuses the LOD hysteresis as the
## *residency* hysteresis, so at 0 a chunk sitting on the boundary evicts and restores on every
## pass (each restore re-queues a rebuild), while 0.15 keeps it out until it is 15 % inside.
## Broken shape: a residency margin that is fixed (both generators would look the same) or a
## restore that ignores the margin (the 0.15 run would restore as often as the 0 run).
func test_x9_07_lod_hysteresis_vs_view_distance() -> void:
	var results := {}
	for hysteresis in [0.0, 0.15]:
		var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
			g.view_distance = 96.0
			g.lod_hysteresis = hysteresis
			g.enable_lod = false))
		var chunks = gen.get_chunk_manager()
		var evicts := 0
		var restores := 0
		for i in 8:
			_camera(Vector3(0.0, 40.0, 96.2 if i % 2 == 0 else 95.8))
			var before: int = chunks.streamed_out_chunks().size()
			_lod(gen, 1000 + i * 300)
			var after: int = chunks.streamed_out_chunks().size()
			if after > before:
				evicts += 1
			elif after < before:
				restores += 1
		results[hysteresis] = {"evicts": evicts, "restores": restores,
			"out": chunks.streamed_out_chunks().size()}
	print("X9-07 oscillating 0.4 m on the 96 m boundary: hysteresis 0 -> %d evicts / %d restores (%d out), 0.15 -> %d evicts / %d restores (%d out)" % [
		int(results[0.0]["evicts"]), int(results[0.0]["restores"]), int(results[0.0]["out"]),
		int(results[0.15]["evicts"]), int(results[0.15]["restores"]), int(results[0.15]["out"])])
	t.check(int(results[0.0]["evicts"]) >= 3, "hysteresis 0: the boundary flips on the way out")
	t.check(int(results[0.0]["restores"]) >= 3, "hysteresis 0: and straight back in")
	t.check(int(results[0.15]["evicts"]) >= 1, "hysteresis 0.15 still evicts past 96 m")
	t.check_eq(int(results[0.15]["restores"]), 0, "hysteresis 0.15 never restores 0.4 m inside the boundary")
	# The same rule, read off the manager itself: an evicted chunk 90 m out (> re-enter 81.6) stays
	# out, and one 80 m out comes back.
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.view_distance = 96.0
		g.lod_hysteresis = 0.15))
	var chunks = gen.get_chunk_manager()
	var far = chunks.chunks[Vector2i(3, 3)]
	var centre: Vector2 = far.world_bounds.get_center()
	chunks.stream_out(far)
	# The distance is measured to the chunk *bounds*, so +106 m from the centre is 90 m from the
	# nearest edge of a 32 m chunk.
	chunks.evict_beyond(centre + Vector2(0.0, 106.0), 96.0, 0.15)
	t.check_eq(far.streamed_in, false, "90 m out is past the 81.6 m re-entry radius")
	chunks.evict_beyond(centre + Vector2(0.0, 96.0), 96.0, 0.15)
	print("X9-07 direct: 90 m out -> in %s, 80 m out -> in %s" % [str(false), str(far.streamed_in)])
	t.check_eq(far.streamed_in, true, "80 m out is inside it")

# --- X9-08: chunk_size x LodController.move_floor (editor) -------------------------------------

## Binding: the editor move floor is `max(16, 2*cell, 0.5*chunk_metres)`, so at `chunk_size = 256`
## it is 128 m: a 100 m viewport drag never re-evaluates LOD, while the same drag re-evaluates at
## every chunk size in a game (floor 16 m). The floor is derived from the chunk side, which is why
## it has to bind on an explicit small chunk in this suite (256 cells, one 256 m chunk).
## Broken shape: a floor that is the constant 16 m in the editor (a 100 m drag would re-evaluate),
## or a floor that scales with the *cell* only (2 m cells give 4 m, still far below a drag).
## The editor branch reads `Engine.is_editor_hint()`, which cannot be faked headless: the derivation
## is asserted, the scene half is asserted on the game path, and the editor half is reported.
func test_x9_08_chunk_size_vs_the_editor_move_floor() -> void:
	t.check_almost_eq(LodController.move_floor(1.0, 32.0, false), 16.0, "game, 32 m chunk: the 16 m floor", 0.001)
	t.check_almost_eq(LodController.move_floor(1.0, 256.0, false), 16.0, "game, 256 m chunk: still 16 m", 0.001)
	t.check_almost_eq(LodController.move_floor(1.0, 32.0, true), 16.0, "editor, 32 m chunk: half a chunk is 16 m", 0.001)
	t.check_almost_eq(LodController.move_floor(1.0, 128.0, true), 64.0, "editor, 128 m chunk: 64 m", 0.001)
	t.check_almost_eq(LodController.move_floor(1.0, 256.0, true), 128.0, "editor, 256 m chunk: 128 m", 0.001)
	t.check(LodController.move_floor(1.0, 256.0, true) > 100.0, "a 100 m drag is below the 256 m chunk's floor")
	t.check(LodController.move_floor(1.0, 128.0, true) < 100.0, "the same drag clears a 128 m chunk's floor")
	t.check_eq(LodController.move_floor(4.0, 32.0, true), 16.0,
		"a 4 m cell (8 m) is still below the 16 m floor: the chunk term is what makes the editor floor big")
	t.check_almost_eq(LodController.move_floor(2.0, 32.0, true), LodController.move_floor(1.0, 32.0, true),
		"the cell term does not change the editor floor at a 32 m chunk", 0.001)
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 128
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([8.0, 16.0, 24.0])
		g.lod_hysteresis = 0.0
		g.lod_cooldown_ms = 0))
	var corner = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	_camera(Vector3(-80.0, 40.0, -80.0))
	_lod(gen, 1000)
	var changes_before: int = int(applier_of(gen).lod.stats()["changes"])
	var level_before: int = corner.lod_level
	var drag: float = Vector3(-80.0, 40.0, -80.0).distance_to(Vector3(-14.0, 40.0, -14.0))
	_camera(Vector3(-14.0, 40.0, -14.0))
	_lod(gen, 2000)
	var drag_changes: int = int(applier_of(gen).lod.stats()["changes"]) - changes_before
	print("X9-08 128 m chunks, %.0f m drag in game mode: level %d -> %d, %d level changes (editor floor would be %.0f m, game floor %.0f m)" % [
		drag, level_before, corner.lod_level, drag_changes, LodController.move_floor(1.0, 128.0, true),
		LodController.move_floor(1.0, 128.0, false)])
	t.check(drag > 64.0 and drag < LodController.move_floor(1.0, 128.0, true) * 1.5,
		"the drag is %.0f m: far above the 16 m game floor, below an editor floor of 128 m" % drag)
	t.check_eq(level_before, 3, "the chunk starts at the coarsest level")
	t.check(corner.lod_level < level_before, "the drag refines it (%d -> %d)" % [level_before, corner.lod_level])
	t.check(drag_changes > 0, "in a game the drag re-evaluates LOD (%d changes)" % drag_changes)
	t.skip("UNTESTABLE headless (editor branch): move_floor(..., editor = true) is only reached through Engine.is_editor_hint(), which a headless run cannot set. Deciding run, in the editor at 256 cells / chunk_size 256: drag the viewport camera 100 m in one step and read gen.get_diagnostics()[\"lod\"][\"changes\"] - it must stay 0 (floor 128 m), while the same drag at chunk_size 128 (floor 64 m) must change levels.")

# --- X9-09: chunk_apply_budget_ms x tail_budget_ms ---------------------------------------------

## Binding: `can_spend_tail` refuses the `all_applied` tail whenever the frame committed anything,
## and otherwise needs `max(tail_budget_ms, _tail_estimate_ms)` of the apply window left. A budget
## of 0 makes the window unbudgeted, so the tail is unconditional. A `tail_budget_ms` above the
## apply budget can therefore never let the tail through on a fresh frame.
## Broken shape: a tail that rides on a frame that committed (the 8 ms budget would never report a
## deferral), or a `tail_budget_ms` that is ignored (the 50 ms case would look like the 0 ms one).
func test_x9_09_chunk_apply_budget_ms_vs_tail_budget_ms() -> void:
	var gen := build(_gen(64, 64.0))
	var applier = applier_of(gen)
	applier._budgeted_window = true
	applier._budget_start_usec = Time.get_ticks_usec()
	applier._tail_estimate_ms = 2.0
	gen.tail_budget_ms = 0
	var tail0_fresh: bool = applier.can_spend_tail(0)
	var tail0_committed: bool = applier.can_spend_tail(1)
	gen.tail_budget_ms = 50
	var tail50_fresh: bool = applier.can_spend_tail(0)
	var tail50_committed: bool = applier.can_spend_tail(1)
	gen.chunk_apply_budget_ms = 0
	applier._budgeted_window = false
	var unbudgeted: bool = applier.can_spend_tail(1)
	print("X9-09 8 ms window: tail 0 -> fresh %s / committed %s, tail 50 -> fresh %s / committed %s; unbudgeted window -> %s" % [
		str(tail0_fresh), str(tail0_committed), str(tail50_fresh), str(tail50_committed), str(unbudgeted)])
	t.check_eq(tail0_fresh, true, "tail_budget 0: a fresh frame has room")
	t.check_eq(tail0_committed, false, "tail_budget 0: a frame that committed never hands the tail to itself")
	t.check_eq(tail50_fresh, false, "tail_budget 50 > budget 8: even a fresh frame cannot fit the tail")
	t.check_eq(tail50_committed, false, "tail_budget 50: a committing frame refuses it too")
	t.check_eq(unbudgeted, true, "budget 0: the window is unbudgeted and the tail is unconditional")
	# The same pair in a real rebuild: an 8 ms budget defers the tail, a 0 budget never does. The
	# budgeted apply path only exists with threading on (`_drain_queue` applies inline otherwise).
	var budgeted := _gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = true
		g.chunk_apply_budget_ms = 8)
	spawn(budgeted)
	var frames_budgeted: int = _settle_frames(budgeted)
	var counters_budgeted: Dictionary = budgeted.get_diagnostics()["counters"]
	var unbudgeted_gen := _gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = true
		g.chunk_apply_budget_ms = 0)
	spawn(unbudgeted_gen)
	var frames_unbudgeted: int = _settle_frames(unbudgeted_gen)
	var counters_unbudgeted: Dictionary = unbudgeted_gen.get_diagnostics()["counters"]
	print("X9-09 rebuild at 256 cells: budget 8 -> %d frames, %d chunks applied, %d tail deferrals, %d tails; budget 0 -> %d frames, %d chunks, %d deferrals, %d tails" % [
		frames_budgeted, int(counters_budgeted.get("chunks_applied", 0)),
		int(counters_budgeted.get("tail_deferred", 0)), int(counters_budgeted.get("all_applied", 0)),
		frames_unbudgeted, int(counters_unbudgeted.get("chunks_applied", 0)),
		int(counters_unbudgeted.get("tail_deferred", 0)), int(counters_unbudgeted.get("all_applied", 0))])
	t.check(int(counters_budgeted.get("chunks_applied", 0)) > 0, "the budgeted rebuild applied chunks")
	t.check(int(counters_budgeted.get("tail_deferred", 0)) >= 1, "an 8 ms budget defers the tail at least once")
	t.check_eq(int(counters_unbudgeted.get("tail_deferred", 0)), 0, "a 0 budget never defers it")
	t.check(int(counters_unbudgeted.get("all_applied", 0)) >= 1, "and still emits it (%d times)" % int(counters_unbudgeted.get("all_applied", 0)))

# --- X9-10: max_worker_threads x use_multithreading = false ------------------------------------

## Binding: with `use_multithreading = false` the worker count is assigned into
## `ChunkPipeline.worker_threads` but only consumed when `use_threads` is true, so the export would be
## shown in the inspector, read by `effective_worker_threads()`, and have no effect at all on the
## product. (`WorkerThreadPool` is never entered, which is why every `dispatch_*` path runs inline.)
## Register IX32 asks for the knob to *say* so rather than be silently inert: an explicit count above
## 1 meeting a single-threaded pipeline is recorded (`worker_threads_inert`, one entry per requested
## count) and warned about once, and "auto" (0) is not reported because nobody asked for those threads.
## Broken shape: a height or mesh that follows the thread count (the two generators would differ by
## a sample or a vertex), a `use_threads` that is true despite the export, or an inert count that is
## reported even when it *is* used.
func test_x9_10_max_worker_threads_vs_use_multithreading_off() -> void:
	var maps := {}
	var verts := {}
	var reported := {}
	for threads in [1, 8]:
		var field := make_field(6.0, Vector2(64, 64))
		var relief := TerrainReliefSource.new()
		relief.weight = 5.0
		relief.noise.frequency = 0.09
		relief.noise_seed = 3
		field.relief_layers = [relief] as Array[TerrainReliefSource]
		var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
			g.use_multithreading = false
			g.max_worker_threads = threads), [field])
		maps[threads] = gen.get_final_map().data.duplicate()
		var total := 0
		for chunk in gen.get_chunk_manager().chunks.values():
			total += _verts(chunk)
		verts[threads] = total
		reported[threads] = {
			"effective": gen.effective_worker_threads(),
			"use_threads": applier_of(gen).pipeline.use_threads,
			"worker_threads": applier_of(gen).pipeline.worker_threads,
			"inert": _inert_records(gen),
			"counter": int(gen.get_diagnostics()["counters"].get("worker_threads_inert", 0)),
		}
	var differ := _samples_differ(maps[1], maps[8])
	var lo := INF
	var hi := -INF
	for value in maps[1]:
		lo = minf(lo, value)
		hi = maxf(hi, value)
	print("X9-10 threading off: effective %d vs %d, pipeline use_threads %s/%s, worker_threads %d vs %d, %d samples differ, %d vs %d verts, height span %.3f m, inert records %d/%d, counter %d/%d" % [
		int(reported[1]["effective"]), int(reported[8]["effective"]),
		str(reported[1]["use_threads"]), str(reported[8]["use_threads"]),
		int(reported[1]["worker_threads"]), int(reported[8]["worker_threads"]),
		differ, int(verts[1]), int(verts[8]), hi - lo,
		int(reported[1]["inert"].size()), int(reported[8]["inert"].size()),
		int(reported[1]["counter"]), int(reported[8]["counter"])])
	t.check(hi - lo > 0.1, "the fixture is not flat: %.3f m of relief" % (hi - lo))
	t.check_eq(differ, 0, "the composed heights are identical for 1 and 8 worker threads")
	t.check_eq(int(verts[1]), int(verts[8]), "and so are the chunk meshes")
	t.check_eq(reported[1]["use_threads"], false, "threading off keeps use_threads false")
	t.check_eq(reported[1]["effective"], 1, "the export reaches effective_worker_threads (1)")
	t.check_eq(reported[8]["effective"], 8, "and reports 8 when asked for 8")
	t.check_eq(int(reported[8]["worker_threads"]), 8, "the pipeline field even receives the number")
	# The knob is inert on this path - so it has to say so, once, and only for an explicit count.
	t.check_eq(int(reported[1]["inert"].size()), 0,
		"one thread is not an inert request, so nothing is recorded (%s)" % str(reported[1]["inert"]))
	t.check_eq(int(reported[1]["counter"]), 0, "and the diagnostics counter stays at 0")
	var inert: Dictionary = reported[8]["inert"]
	t.check_eq(inert.size(), 1, "the explicit 8 while threading is off is recorded once (%d records)" % inert.size())
	t.check(inert.has("8"), "keyed by the requested count (%s)" % str(inert))
	if inert.has("8"):
		var record: Dictionary = inert["8"]
		t.check_eq(int(record.get("requested", 0)), 8, "the record names the count that could not be used")
		var message := String(record.get("message", ""))
		t.check(message.contains("use_multithreading"),
			"and its message says what the knob is waiting for: %s" % message)
		t.check(message.contains("8"), "while naming the count: %s" % message)
	t.check_eq(int(reported[8]["counter"]), 1, "the diagnostics counter reports it once, not per dispatch")

	# Control: the same count with threading ON is used, so it must not be reported as inert.
	var threaded := build(_gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = true
		g.max_worker_threads = 8))
	var threaded_inert: int = _inert_records(threaded).size()
	var threaded_counter: int = int(threaded.get_diagnostics()["counters"].get("worker_threads_inert", 0))
	print("X9-10 threading on (control): pipeline use_threads %s, worker_threads %d, inert records %d, counter %d" % [
		str(applier_of(threaded).pipeline.use_threads), int(applier_of(threaded).pipeline.worker_threads),
		threaded_inert, threaded_counter])
	t.check_eq(applier_of(threaded).pipeline.use_threads, true, "threading on really enables the pool")
	t.check_eq(int(applier_of(threaded).pipeline.worker_threads), 8, "and the count reaches the pipeline")
	t.check_eq(threaded_inert, 0, "a count that is used is not reported as inert")
	t.check_eq(threaded_counter, 0, "and the counter stays silent")

# --- X9-11: chunk_resolution x lod_levels ------------------------------------------------------

## Binding: `step = base << level`, then fitted down until it divides `cells - 1`. A chunk whose
## `cells - 1` is prime (chunk_size 127 -> 127 cells) fits **every** level down to 1, so LOD stops
## changing geometry at all; the 128-cell chunk next to it gives 1/2/4/8.
## Broken shape: a step that is used undivided (the prime chunk would build 64x64 at level 1 and
## drift off the fine grid), or a fit that jumps to the nearest divisor instead of down (127 would
## fit 127 -> step 127, i.e. a 2x2 mesh). The divisor requirement stays - a non-dividing step would
## misalign the seam - but the stuck LOD must be *visible*: one warning naming the chunk size and the
## closest achievable step, plus a diagnostic counter (register IX20).
func test_x9_11_chunk_resolution_vs_lod_levels() -> void:
	var prime_gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 127
		g.chunk_resolution = 0
		g.enable_lod = false))
	var prime = prime_gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var remainder = prime_gen.get_chunk_manager().chunks[Vector2i(1, 0)]
	var prime_cells: int = prime.sample_rect.size.x - 1
	var prime_steps := []
	for level in 4:
		prime_steps.append(applier_of(prime_gen).mesh_step(prime, level))
	var even_gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 128
		g.chunk_resolution = 0))
	var even = even_gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var even_steps := []
	for level in 4:
		even_steps.append(applier_of(even_gen).mesh_step(even, level))
	print("X9-11 chunk_size 127: chunk %s cells %d (prime: %s) -> steps %s; remainder chunk cells %d -> step %d; 128-cell chunk -> steps %s" % [
		str(prime.key), prime_cells, str(_is_prime(prime_cells)), str(prime_steps),
		remainder.sample_rect.size.x - 1, applier_of(prime_gen).mesh_step(remainder, 3), str(even_steps)])
	t.check_eq(prime_cells, 127, "the 127-cell chunk really has a prime cell count")
	t.check_eq(prime_steps, [1, 1, 1, 1], "every level fits a 127-cell chunk down to step 1")
	t.check_eq(even_steps, [1, 2, 4, 8], "the 128-cell chunk halves per level")
	t.check_eq(applier_of(prime_gen).lod.step_for(prime), 1, "LodController agrees at level 0")
	prime.lod_level = 3
	print("X9-11 prime chunk at level 3: step %d, mesh %s" % [
		applier_of(prime_gen).lod.step_for(prime), str(applier_of(prime_gen).mesh_dims(
			prime, applier_of(prime_gen).mesh_step(prime, 3)))])
	t.check_eq(applier_of(prime_gen).lod.step_for(prime), 1, "and at level 3")
	t.check_eq(applier_of(prime_gen).mesh_dims(prime, 1), Vector2i(128, 128),
		"level 3 builds the same 128x128 vertex grid as level 0")
	t.check_eq(applier_of(prime_gen).mesh_dims(even, 8), Vector2i(17, 17),
		"the 128-cell chunk at level 3 builds a 17x17 grid")
	# The stuck level is no longer silent: mesh_step records what it could not express.
	var clamps: Dictionary = applier_of(prime_gen).lod_step_clamps
	print("X9-11 recorded step clamps: %s; counters %s" % [str(clamps),
		str(prime_gen.get_diagnostics()["counters"])])
	t.check(clamps.has("127x127:8"), "the level-3 request on a 127-cell chunk is recorded (%s)" % str(clamps.keys()))
	var entry: Dictionary = clamps.get("127x127:8", {})
	t.check_eq(int(entry.get("cells_x", -1)), 127, "the record names the chunk size (x)")
	t.check_eq(int(entry.get("cells_z", -1)), 127, "the record names the chunk size (z)")
	t.check_eq(int(entry.get("requested", -1)), 8, "the step that was asked for (base << level = 8)")
	t.check_eq(int(entry.get("closest", -1)), 1, "and the closest achievable step (the largest divisor)")
	var message := String(entry.get("message", ""))
	t.check(message.contains("127") and message.contains("step 8") and message.contains("step 1"),
		"the warning names the chunk size and both steps: %s" % message)
	var counters: Dictionary = prime_gen.get_diagnostics()["counters"]
	t.check(int(counters.get("lod_step_clamped", 0)) >= 3,
		"the stuck LOD is a diagnostic counter, not a silent full-resolution build (%d levels clamped)" % int(counters.get("lod_step_clamped", 0)))
	# One record per (size, requested step) - a per-dispatch warning would be a cost of its own.
	var before: int = int(counters.get("lod_step_clamped", 0))
	applier_of(prime_gen).mesh_step(prime, 3)
	applier_of(prime_gen).mesh_step(prime, 3)
	t.check_eq(int(prime_gen.get_diagnostics()["counters"].get("lod_step_clamped", 0)), before,
		"repeated requests for the same unachievable step record no new clamp")
	t.check(applier_of(even_gen).lod_step_clamps.is_empty(),
		"the 128-cell chunk expresses every level and records nothing (%s)" % str(applier_of(even_gen).lod_step_clamps))

func _is_prime(n: int) -> bool:
	if n < 2:
		return false
	var d := 2
	while d * d <= n:
		if n % d == 0:
			return false
		d += 1
	return true

# --- X9-12: streaming out -> in x chunk.heightmap / image_hash ---------------------------------

## Binding: `stream_out` drops `heightmap` and keeps `image_hash`; `stream_in` marks the chunk dirty.
## A chunk whose heights did not change must still be rebuilt, because the heightmap it would build
## from is gone - the hash alone cannot tell "unchanged" apart from "data released".
## Broken shape: a restore that trusts `image_hash` and leaves the mesh null (the chunk comes back
## invisible), or a `stream_out` that keeps the heightmap (the rebuild would be free but the RAM
## the streaming exists to free is still held).
func test_x9_12_streaming_out_and_in_vs_the_heightmap() -> void:
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.view_distance = 20.0
		g.enable_lod = false))
	var chunk = gen.get_chunk_manager().chunks[Vector2i(3, 3)]
	_camera(Vector3(-60.0, 40.0, -60.0))
	var hash_before: int = chunk.image_hash
	var verts_before := _verts(chunk)
	_lod(gen, 1000)
	print("X9-12 evicted: in %s, mesh %s, heightmap %s, hash kept %s (%d -> %d), dirty %s" % [
		str(chunk.streamed_in), str(chunk.mesh_instance.mesh != null), str(chunk.heightmap != null),
		str(chunk.image_hash == hash_before), hash_before, chunk.image_hash, str(chunk.is_dirty)])
	t.check_eq(chunk.streamed_in, false, "the far chunk is streamed out")
	t.check_eq(chunk.mesh_instance.mesh, null, "its mesh is released")
	t.check_eq(chunk.heightmap, null, "its heightmap is released")
	t.check_eq(chunk.collision_shape.shape, null, "its collider is released")
	t.check_eq(chunk.image_hash, hash_before, "the height hash is kept")
	t.check_eq(chunk.is_dirty, false, "an evicted chunk is not left dirty")
	_camera(Vector3(48.0, 40.0, 48.0))
	_lod(gen, 1600)
	print("X9-12 restored: in %s, mesh %s, verts %d (was %d), heightmap %s, collider %s, hash same %s" % [
		str(chunk.streamed_in), str(chunk.mesh_instance.mesh != null), _verts(chunk), verts_before,
		str(chunk.heightmap != null), str(chunk.collision_shape.shape != null),
		str(chunk.image_hash == hash_before)])
	t.check_eq(chunk.streamed_in, true, "the chunk is resident again")
	t.check(chunk.mesh_instance.mesh != null, "the mesh was rebuilt although the heights never changed")
	t.check_eq(_verts(chunk), verts_before, "and it is the same geometry (%d verts)" % verts_before)
	t.check(chunk.heightmap != null, "the heightmap came back with it")
	t.check(chunk.collision_shape.shape != null, "so did the collider")
	t.check_eq(chunk.image_hash, hash_before, "the hash still names the same heights")

# --- X9-13: seam_skirts x view_distance (a neighbour streams out) -------------------------------

## Binding: `edges_for()` treats a missing **or streamed-out** neighbour as "no skirt needed", so a
## neighbour that leaves the view distance changes this chunk's skirt mask - a re-mesh, not a
## visibility change. The fine chunk drops its EAST skirt wall while the coarse neighbour is out and
## gets it back (with a second rebuild) when the neighbour returns.
## Broken shape: a mask that keeps the edge while the neighbour is out (a wall against nothing), or
## a mask change that never reaches the mesh (the surface count would stay at 2 while
## `chunk.skirt_edges` already reads 0).
func test_x9_13_seam_skirts_vs_a_neighbour_streaming_out() -> void:
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([8.0, 16.0, 24.0])
		g.lod_hysteresis = 0.1
		g.lod_cooldown_ms = 0
		g.view_distance = 40.0))
	var chunks = gen.get_chunk_manager()
	var fine = chunks.chunks[Vector2i(0, 0)]
	var coarse = chunks.chunks[Vector2i(1, 0)]
	_camera(Vector3(-60.0, 40.0, -60.0))
	_lod(gen, 1000)
	_lod(gen, 1300)
	print("X9-13 both resident: fine level %d skirt %d surfaces %d | coarse level %d step %d in %s" % [
		fine.lod_level, fine.skirt_edges, _surfaces(fine), coarse.lod_level,
		applier_of(gen).lod.step_for(coarse), str(coarse.streamed_in)])
	t.check_eq(coarse.streamed_in, true, "the coarse neighbour starts resident")
	t.check_eq(fine.skirt_edges & LodController.Edge.EAST, LodController.Edge.EAST,
		"the fine chunk carries an EAST skirt")
	t.check_eq(_surfaces(fine), 2, "and its mesh has the skirt surface")
	var revision_before: int = fine.edit_revision
	gen.view_distance = 25.0
	_lod(gen, 1600)
	_lod(gen, 1900)
	print("X9-13 neighbour evicted: coarse in %s | fine skirt %d surfaces %d, revisions +%d" % [
		str(coarse.streamed_in), fine.skirt_edges, _surfaces(fine), fine.edit_revision - revision_before])
	t.check_eq(coarse.streamed_in, false, "a 25 m view distance evicts the 28 m neighbour")
	t.check_eq(fine.streamed_in, true, "the fine chunk stays resident")
	t.check_eq(fine.skirt_edges, 0, "its skirt mask drops every edge")
	t.check_eq(_surfaces(fine), 1, "the mesh was rebuilt without the skirt (a rebuild, not a hide)")
	t.check(fine.edit_revision > revision_before, "the mask change bumped the chunk revision")
	gen.view_distance = 40.0
	_lod(gen, 2200)
	_lod(gen, 2500)
	print("X9-13 neighbour back: coarse in %s level %d | fine skirt %d surfaces %d" % [
		str(coarse.streamed_in), coarse.lod_level, fine.skirt_edges, _surfaces(fine)])
	t.check_eq(coarse.streamed_in, true, "the neighbour is resident again")
	t.check_eq(fine.skirt_edges & LodController.Edge.EAST, LodController.Edge.EAST,
		"the skirt mask returns with it")
	t.check_eq(_surfaces(fine), 2, "and the mesh is re-seamed")

# --- X9-14 (card bullet 1): ranges 0 / > 0 / shrunk x stream in-out ----------------------------

## Binding: `collision_range` and `navigation_range` gate their products with two different
## release paths - `apply_collision` drops the shape when the chunk is out of range, and
## `release_out_of_range_navigation` frees the whole tile once **no** member chunk is in range.
## Eager (0/0) keeps 64 shapes and 4 tiles; shrinking to 8 m while the data exists releases 63
## shapes (disabled, shape null) and 3 tiles; and a chunk streamed out and back inside the shrunken
## range gets its mesh and heightmap back but **not** its collider - the range is a release, not a
## gate that reopens.
## Broken shape: a range that only gates new builds (the 63 shapes would survive the shrink), or a
## restore that resurrects a collider the range had released.
func test_x9_14_ranges_eager_then_shrunk_vs_stream_in_out() -> void:
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.collision_range = 0.0
		g.navigation_range = 0.0
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()))
	_camera(Vector3(-120.0, 40.0, -120.0))
	_bake(gen)
	print("X9-14 eager (collision 0 / navigation 0): shapes %d/%d, tile regions %d, dirty nav %d" % [
		_shapes(gen), gen.get_chunk_manager().chunks.size(), _regions(gen).size(), _dirty_nav(gen)])
	t.check_eq(_shapes(gen), 64, "collision 0 keeps a shape on every chunk")
	t.check_eq(_regions(gen).size(), 4, "navigation 0 bakes all four tiles")
	t.check_eq(_dirty_nav(gen), 0, "and leaves nothing dirty")
	gen.collision_range = 8.0
	gen.navigation_range = 8.0
	_tick(gen, 2)
	print("X9-14 shrunk to 8 m: shapes %d, disabled %d, tile regions %d, dirty nav %d" % [
		_shapes(gen), _disabled_shapes(gen), _regions(gen).size(), _dirty_nav(gen)])
	t.check_eq(_shapes(gen), 1, "the shrink releases every shape but the one under the camera")
	t.check_eq(_disabled_shapes(gen), 63, "the released ones are disabled, not merely hidden")
	t.check_eq(_regions(gen).size(), 1, "and three of the four tiles are freed")
	t.check_eq(_dirty_nav(gen) >= 48, true, "every member chunk of a released tile is re-marked dirty (%d)" % _dirty_nav(gen))
	var far = gen.get_chunk_manager().chunks[Vector2i(7, 7)]
	gen.view_distance = 40.0
	_lod(gen, 1000)
	_tick(gen, 1)
	print("X9-14 streamed out inside the shrunken range: far(7,7) in %s mesh %s heightmap %s shape %s" % [
		str(far.streamed_in), str(far.mesh_instance.mesh != null), str(far.heightmap != null),
		str(far.collision_shape.shape != null)])
	t.check_eq(far.streamed_in, false, "the far chunk is streamed out")
	gen.view_distance = 600.0
	_lod(gen, 1400)
	_tick(gen, 3)
	print("X9-14 streamed back in: far in %s mesh %s heightmap %s shape %s, shapes %d, regions %d" % [
		str(far.streamed_in), str(far.mesh_instance.mesh != null), str(far.heightmap != null),
		str(far.collision_shape.shape != null), _shapes(gen), _regions(gen).size()])
	t.check_eq(far.streamed_in, true, "the chunk is resident again")
	t.check(far.mesh_instance.mesh != null, "its mesh was rebuilt")
	t.check(far.heightmap != null, "its heightmap came back")
	t.check_eq(far.collision_shape.shape, null, "but the 8 m range does not resurrect its collider")
	t.check_eq(_shapes(gen), 1, "the shrink still holds (%d shape)" % _shapes(gen))
	t.check_eq(_regions(gen).size(), 1, "and the released tiles stay released")

# --- X9-15 (card bullet 2): nav tiles x a range covering part of a tile x the tile coming back --

## Binding: a 4x4 tile is one region over 128 m, and it bakes whole as soon as **one** member chunk
## is in range. A 20 m range at the corner therefore bakes a region that covers the whole 128 m
## tile. Once the range shrinks so that no member is in range the tile is freed, and when it comes
## back it is **re-baked** from the current composition - not re-attached: a hole punched while it
## was released shows in the new mesh (no coverage over the hole centre, smaller area) while the
## tile that was never released keeps its untouched area.
## Broken shape: a tile that is re-attached from a cached mesh (the hole would be covered and the
## area would stay at 15376 m2), or a release that happens per chunk (the 20 m range would leave a
## 32 m region, not a 124x124 one).
func test_x9_15_a_nav_tile_covered_only_in_part_and_coming_back() -> void:
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()))
	_camera(Vector3(-120.0, 40.0, -120.0))
	gen.navigation_range = 400.0
	_bake(gen)
	var tiles = gen.get_chunk_manager().nav_tiles
	var corner_tile = tiles[Vector2i(0, 0)]
	var far_tile = tiles[Vector2i(1, 1)]
	var area_before := _nav_area(corner_tile)
	var far_area_before := _nav_area(far_tile)
	var revision_before: int = far_tile.revision
	print("X9-15 baked at 400 m: tiles %d, regions %d, corner tile %s area %.0f, far tile area %.0f covers (96,96) %s" % [
		tiles.size(), _regions(gen).size(), str(corner_tile.world_bounds), area_before, far_area_before,
		str(_nav_covers(far_tile, Vector2(96.0, 96.0)))])
	t.check_eq(_regions(gen).size(), 4, "a 400 m range bakes all four tiles")
	t.check_eq(far_area_before, area_before, "both 128 m tiles carry the same area")
	t.check(_nav_covers(far_tile, Vector2(96.0, 96.0)), "the far tile covers its own corner")
	# A 20 m range at the opposite corner: only the corner tile has a member in range.
	gen.navigation_range = 20.0
	_camera(Vector3(-120.0, 40.0, -120.0))
	_tick(gen, 2)
	print("X9-15 range 20 m at the corner: regions %d, far tile region %s revision %d, dirty %d" % [
		_regions(gen).size(), str(far_tile.region != null), far_tile.revision, _dirty_nav(gen)])
	t.check_eq(_regions(gen).size(), 1, "only the tile with a member in range survives")
	t.check_eq(far_tile.region, null, "the far tile's region is freed")
	t.check(far_tile.revision > revision_before, "the release bumped the tile revision")
	# The content of the released tile changes while it is out: a 24 m hole is punched into it.
	var hole := TerrainHoleNode.new()
	hole.name = "Hole"
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	hole.size = Vector3(24, 100, 24)
	hole.punches_navigation = true
	hole.position = Vector3(96, 0, 96)
	gen.add_child(hole)
	gen.rebuild_now()
	var nav_hole_samples := 0
	for value in gen.get_navigation_hole_map().data:
		if value >= 0.5:
			nav_hole_samples += 1
	print("X9-15 hole punched while the tile is out: %d nav-hole samples" % nav_hole_samples)
	t.check(nav_hole_samples > 100, "the nav hole mask is populated (%d samples)" % nav_hole_samples)
	gen.navigation_range = 400.0
	_bake(gen)
	var far_area_after := _nav_area(far_tile)
	print("X9-15 re-baked: regions %d, far tile revision %d area %.0f covers (96,96) %s, corner tile area %.0f" % [
		_regions(gen).size(), far_tile.revision, far_area_after,
		str(_nav_covers(far_tile, Vector2(96.0, 96.0))), _nav_area(corner_tile)])
	t.check_eq(_regions(gen).size(), 4, "all four tiles are back")
	t.check_almost_eq(_nav_area(corner_tile), area_before, "the untouched tile keeps its area", 0.5)
	t.check(far_area_after < far_area_before - 100.0,
		"the returned tile is re-baked, not re-attached (%.0f < %.0f m2)" % [far_area_after, far_area_before])
	t.check(not _nav_covers(far_tile, Vector2(96.0, 96.0)),
		"and the hole punched while it was out is in the new mesh")

# --- X9-16 (card bullet 3): LOD level change x collision/nav untouched x a release forces both --

## Binding: collision and navigation are built from the full-resolution composed map and keyed on
## `chunk.image_hash` / `holes_hash` (`collider_source_hash`, `nav_source_hash`), so a LOD switch -
## which only re-meshes the render geometry - must not touch them. A streamed-out chunk has no
## shape and no heightmap left, so the same restore *does* rebuild both.
## Broken shape: a LOD switch that re-uploads the collider or re-bakes the tile (counters and
## revisions would move with the level), or a restore that keys on the unchanged image hash and
## leaves the chunk without a collider.
func test_x9_16_lod_change_vs_collision_and_navigation() -> void:
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_mesh_template = _nav_template()
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([8.0, 16.0, 24.0])
		g.lod_hysteresis = 0.1
		g.lod_cooldown_ms = 0))
	_bake(gen)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var tile = gen.get_chunk_manager().nav_tile_for(chunk, gen.get_grid())
	var bakes_at_start: int = int(gen.get_diagnostics()["counters"].get("nav_bakes", 0))
	_camera(Vector3(-60.0, 40.0, -60.0))
	_lod(gen, 1000)
	var near_verts := _verts(chunk)
	var near_bakes: int = int(gen.get_diagnostics()["counters"].get("nav_bakes", 0))
	var collider_hash: int = chunk.collider_source_hash
	print("X9-16 near (level %d): %d verts, collider revision %d, nav bakes %d, tile revision %d" % [
		chunk.lod_level, near_verts, chunk.collision_revision, near_bakes, tile.revision])
	t.check_eq(chunk.lod_level, 0, "the chunk under the camera is at level 0")
	t.check(chunk.collision_shape.shape != null, "it has a collider")
	t.check_eq(chunk.collider_source_hash, chunk.image_hash, "keyed on the full-resolution height hash")
	_camera(Vector3(-60.0, 40.0, 200.0))
	_lod(gen, 1400)
	print("X9-16 far (level %d): %d verts, collider revision %d, nav bakes %d, tile revision %d, shape %s" % [
		chunk.lod_level, _verts(chunk), chunk.collision_revision,
		int(gen.get_diagnostics()["counters"].get("nav_bakes", 0)), tile.revision,
		str(chunk.collision_shape.shape != null)])
	t.check(chunk.lod_level >= 2, "the same chunk coarsens with the camera far away (level %d)" % chunk.lod_level)
	t.check(_verts(chunk) < near_verts, "the render mesh really got coarser (%d < %d verts)" % [_verts(chunk), near_verts])
	t.check_eq(chunk.collision_revision, 1, "the LOD change did not re-upload the collider")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("nav_bakes", 0)), near_bakes,
		"and did not re-bake the navigation")
	t.check_eq(chunk.collider_source_hash, collider_hash, "the collider source hash is untouched")
	# Now force the release: the chunk leaves the view distance.
	gen.view_distance = 10.0
	_camera(Vector3(-60.0, 40.0, 200.0))
	_lod(gen, 1800)
	print("X9-16 streamed out: in %s, shape %s, heightmap %s, nav_dirty %s, regions %d" % [
		str(chunk.streamed_in), str(chunk.collision_shape.shape != null), str(chunk.heightmap != null),
		str(chunk.nav_dirty), _regions(gen).size()])
	t.check_eq(chunk.streamed_in, false, "the chunk is released")
	t.check_eq(chunk.collision_shape.shape, null, "its collider went with it")
	t.check_eq(chunk.heightmap, null, "and its heightmap")
	t.check(chunk.nav_dirty, "the restore owes a navigation rebuild")
	gen.view_distance = 600.0
	_camera(Vector3(-60.0, 40.0, -60.0))
	_lod(gen, 2200)
	_tick(gen, 2)
	print("X9-16 restored: in %s level %d, collider revision %d, shape %s, nav bakes %d, nav_dirty %s" % [
		str(chunk.streamed_in), chunk.lod_level, chunk.collision_revision,
		str(chunk.collision_shape.shape != null),
		int(gen.get_diagnostics()["counters"].get("nav_bakes", 0)), str(chunk.nav_dirty)])
	t.check_eq(chunk.streamed_in, true, "the chunk is back")
	t.check_eq(chunk.collision_revision, 2, "the release forced exactly one collider rebuild")
	t.check(chunk.collision_shape.shape != null, "the collider is back")
	t.check(int(gen.get_diagnostics()["counters"].get("nav_bakes", 0)) > near_bakes,
		"and the navigation was baked again (%d > %d bakes)" % [
			int(gen.get_diagnostics()["counters"].get("nav_bakes", 0)), near_bakes])
	t.check(bakes_at_start > 0, "the fixture baked navigation before the LOD pass (%d bakes)" % bakes_at_start)

# --- X9-17 (card bullet 4): camera teleport x range keys x the resident set --------------------

## Binding: the collision and navigation ranges are measured from the LOD camera and the bake queue
## is re-armed only when the reference crosses a **chunk-sized** cell (`_nav_range_key`). A teleport
## across the terrain therefore swaps the whole resident set in one pass: the chunk under the old
## corner is released, the one under the new corner is built, and the shape count stays at the
## range-determined number while the resident count does not.
## Broken shape: a range reference that follows the generator instead of the camera (both corners
## would keep the same four shapes), or a resident set that grows instead of swapping (nothing is
## released on the way out).
func test_x9_17_camera_teleport_vs_range_keys_and_residency() -> void:
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.view_distance = 96.0
		g.collision_range = 48.0
		g.navigation_range = 48.0
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()))
	var old_corner = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var new_corner = gen.get_chunk_manager().chunks[Vector2i(7, 7)]
	_camera(Vector3(-120.0, 40.0, -120.0))
	_bake(gen)
	_tick(gen, 2)
	var before := {
		"resident": gen.get_chunk_manager().resident_chunks().size(),
		"shapes": _shapes(gen),
		"regions": _regions(gen).size(),
		"key": applier_of(gen)._nav_range_key,
		"old_in": old_corner.streamed_in,
		"new_in": new_corner.streamed_in,
	}
	_camera(Vector3(120.0, 40.0, 120.0))
	_tick(gen, 3)
	var after := {
		"resident": gen.get_chunk_manager().resident_chunks().size(),
		"shapes": _shapes(gen),
		"regions": _regions(gen).size(),
		"key": applier_of(gen)._nav_range_key,
		"old_in": old_corner.streamed_in,
		"new_in": new_corner.streamed_in,
	}
	print("X9-17 teleport (-120,-120) -> (120,120): resident %d -> %d, shapes %d -> %d, tile regions %d -> %d, nav key %s -> %s, corner (0,0) in %s -> %s, corner (7,7) in %s -> %s" % [
		int(before["resident"]), int(after["resident"]), int(before["shapes"]), int(after["shapes"]),
		int(before["regions"]), int(after["regions"]), str(before["key"]), str(after["key"]),
		str(before["old_in"]), str(after["old_in"]), str(before["new_in"]), str(after["new_in"])])
	t.check(bool(before["old_in"]), "the old corner chunk starts resident")
	t.check(not bool(before["new_in"]), "the new corner chunk starts released")
	t.check(not bool(after["old_in"]), "the teleport releases the old corner chunk")
	t.check(bool(after["new_in"]), "and builds the new one")
	t.check(int(after["resident"]) < 64, "the resident set is still bounded by the view distance (%d)" % int(after["resident"]))
	t.check(int(after["resident"]) < int(before["resident"]) + 8,
		"the teleport swaps the set instead of growing it (%d -> %d)" % [int(before["resident"]), int(after["resident"])])
	t.check_eq(int(after["shapes"]), 4, "the 48 m collision range keeps four shapes at the new corner")
	t.check_eq(int(before["shapes"]), 4, "and four at the old one")
	t.check_eq(int(after["regions"]), 1, "one tile is in navigation range at the new corner")
	t.check(before["key"] != after["key"], "the navigation range key followed the camera (%s -> %s)" % [
		str(before["key"]), str(after["key"])])

# --- X9-18 (card bullet 5): two ranges that disagree -------------------------------------------

## Binding: `collision_range` and `navigation_range` are separate numbers measured from the same
## reference, so a scene can keep a collider on every chunk (collision 0) while only one 128 m tile
## is baked (navigation 100). The far chunk then has a full-resolution collider and heightmap and
## no navigation at all, and it is marked `nav_dirty` waiting for the range to reach it.
## Broken shape: one range standing in for the other (collision 0 would either bake everything or
## drop every shape), or a far chunk whose nav data was never released/marked (nav_dirty false).
func test_x9_18_collision_zero_vs_navigation_hundred() -> void:
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.collision_range = 0.0
		g.navigation_range = 100.0
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()))
	_camera(Vector3(-120.0, 40.0, -120.0))
	_bake(gen)
	var far = gen.get_chunk_manager().chunks[Vector2i(7, 7)]
	var tiles = gen.get_chunk_manager().nav_tiles
	print("X9-18 collision 0 / navigation 100: shapes %d/%d, tile regions %d/%d, far(7,7) shape %s heightmap %s nav_dirty %s" % [
		_shapes(gen), gen.get_chunk_manager().chunks.size(), _regions(gen).size(), tiles.size(),
		str(far.collision_shape.shape != null), str(far.heightmap != null), str(far.nav_dirty)])
	t.check_eq(_shapes(gen), 64, "collision 0 keeps every chunk collidable")
	t.check_eq(_regions(gen).size(), 1, "navigation 100 bakes one of the four tiles")
	t.check(far.collision_shape.shape != null, "the far chunk has a collider")
	t.check(far.heightmap != null, "and the heightmap behind it")
	t.check_eq(far.nav_dirty, true, "but it waits for navigation")
	t.check_eq(tiles[Vector2i(1, 1)].region, null, "its tile has no region")
	t.check_eq(tiles[Vector2i(0, 0)].region != null, true, "the tile under the camera does")

# --- X9-19 (card bullet 6): range < a tile / range > the terrain / a single grow assignment ------

## Binding: `navigation_range` **grows** while the camera stays inside the same chunk-sized cell —
## an ordinary radius increase in the inspector or from a tool. `update_navigation_range()` released
## out-of-range tiles unconditionally but armed the bake only when the reference crossed a chunk cell,
## so a grow was a no-op: the tiles the old radius had freed stayed freed and the terrain kept a
## navigation hole exactly where the old radius ended (register IX05).
## Broken shape: a grow that arms nothing (`nav_due_msec` stays 0, the freed tiles never come back),
## a grow that needs the reference to move, or a grow that arms by re-marking only the chunks it
## happens to see instead of letting the queue pick up what the release freed.
## This is a state machine, never a sleep: one assignment, a *bounded* frame pump, then the deadline
## (`nav_due_msec`), the live regions and the dirty count are read.
func test_x9_19_a_range_smaller_than_a_tile_and_a_range_over_the_terrain() -> void:
	var gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()))
	_camera(Vector3(-120.0, 40.0, -120.0))
	# Probe C's starting state: fully baked, nothing dirty.
	gen.navigation_range = 0.0
	_bake(gen)
	t.check_eq(_regions(gen).size(), 4, "the fixture starts fully baked (4/4 tiles)")
	t.check_eq(_dirty_nav(gen), 0, "and with nothing left to bake")

	# 1) A range far below one tile: the tile under the camera bakes, the other three are released.
	gen.navigation_range = 8.0
	_tick(gen, 1)
	print("X9-19 range 8 m (a tile is 128 m): tile regions %d/%d, dirty nav %d" % [
		_regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen)])
	t.check_eq(_regions(gen).size(), 1, "a range far below one tile bakes only the tile under the camera")
	t.check_eq(_dirty_nav(gen), 48, "and releases the other three tiles' 48 chunks")

	# 2) A range over the terrain: every tile comes back on the very next frame - no explicit bake.
	gen.navigation_range = 4000.0
	var frames := _pump_nav(gen, 24)
	print("X9-19 range 4000 m (over the 256 m terrain): tile regions %d/%d, dirty nav %d, %d frames" % [
		_regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen), frames])
	t.check_eq(_regions(gen).size(), 4, "a range larger than the terrain bakes every tile")
	t.check_eq(_dirty_nav(gen), 0, "and clears the queue")
	t.check(frames <= 2, "the grow is baked on the next frame, not by waiting (%d frames)" % frames)

	# 3) Probe C in test form: shrink, drain the queue to idle, then ONE assignment grows it back.
	gen.navigation_range = 8.0
	_tick(gen, 1)
	print("X9-19 shrunk back to 8 m: tile regions %d/%d, dirty nav %d, nav_due %d, in flight %d" % [
		_regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen),
		applier_of(gen).nav_due_msec, applier_of(gen).nav_in_flight])
	t.check_eq(_regions(gen).size(), 1, "the shrink released three tiles")
	t.check_eq(_dirty_nav(gen), 48, "and re-marked their 48 member chunks")
	_pump_nav(gen, 8)
	t.check_eq(applier_of(gen).nav_due_msec, 0, "the queue is idle before the grow")
	t.check_eq(applier_of(gen).nav_in_flight, 0, "with nothing in flight")
	# The single assignment, then the range pass the next frame runs. `nav_due_msec` is the observable
	# and it is read *before* a frame can consume it.
	gen.navigation_range = 4000.0
	applier_of(gen)._collision_ref_frame = -1
	applier_of(gen).update_navigation_range()
	var due: int = applier_of(gen).nav_due_msec
	print("X9-19 after ONE grow assignment: nav_due %d, regions %d/%d, dirty %d, in flight %d" % [
		due, _regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen),
		applier_of(gen).nav_in_flight])
	t.check(due > 0, "the grow armed the bake queue (nav_due_msec %d)" % due)
	var after := _pump_nav(gen, 24)
	print("X9-19 after %d pumped frames: tile regions %d/%d, dirty nav %d, in flight %d" % [
		after, _regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen),
		applier_of(gen).nav_in_flight])
	t.check_eq(_regions(gen).size(), 4, "every tile inside the new radius is baked")
	t.check_eq(_dirty_nav(gen), 0, "and the queue is empty")
	t.check_eq(applier_of(gen).nav_in_flight, 0, "with nothing left in flight")
	t.check(after <= 2, "one bounded pump of %d frame(s) settles it" % after)

	# 4) The same rule for "no limit": `navigation_range = 0` is not a radius that shrinks to nothing,
	#    it is a grow to infinity, so the tiles a limited radius had freed have to come back for it too.
	gen.navigation_range = 8.0
	_tick(gen, 1)
	t.check_eq(_regions(gen).size(), 1, "8 m again: one tile is left")
	t.check_eq(_dirty_nav(gen), 48, "and 48 chunks wait behind it")
	gen.navigation_range = 0.0
	var unlimited := _pump_nav(gen, 24)
	print("X9-19 back to 'no limit' (0 m): tile regions %d/%d, dirty nav %d, %d frames" % [
		_regions(gen).size(), gen.get_chunk_manager().nav_tiles.size(), _dirty_nav(gen), unlimited])
	t.check_eq(_regions(gen).size(), 4, "0 m means 'no limit': every tile is baked again")
	t.check_eq(_dirty_nav(gen), 0, "and the queue is empty")
	t.check(unlimited <= 3, "the pass runs at 0 as well, so the grow is armed (%d frames)" % unlimited)

# --- X9-20: binding cap - a range smaller than one tile, the tile partly in range --------------

## Binding: at the corner of a 256-cell terrain a 8 m range reaches exactly **one** of the 64
## chunks, yet the 128 m tile it belongs to bakes whole: 124x124 m of navmesh (15376 m2) against the
## 1024 m2 the range asked for, because a tile is released (and baked) only when *no* member is in
## range. The per-chunk layout under the same range bakes one 32 m chunk, i.e. 1/16 of the area.
## Broken shape: a range test applied per member chunk before the bake (the tile would be clipped
## to the corner), or a tile rect derived from the chunks that are in range (128 -> 32 m).
func test_x9_20_a_range_smaller_than_a_tile_bakes_the_whole_tile() -> void:
	var tile_gen := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 4
		g.navigation_mesh_template = _nav_template()
		g.collision_range = 8.0
		g.navigation_range = 8.0))
	_camera(Vector3(-120.0, 40.0, -120.0))
	_tick(tile_gen, 1)
	_bake(tile_gen)
	var in_nav := 0
	var in_coll := 0
	for chunk in tile_gen.get_chunk_manager().chunks.values():
		if applier_of(tile_gen).navigation_in_range(chunk):
			in_nav += 1
		if applier_of(tile_gen).collision_in_range(chunk):
			in_coll += 1
	var tile = tile_gen.get_chunk_manager().nav_tiles[Vector2i(0, 0)]
	var tile_area := _nav_area(tile)
	var per_chunk := build(_gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_mesh_template = _nav_template()
		g.navigation_range = 8.0))
	_tick(per_chunk, 1)
	_bake(per_chunk)
	var chunk_area := 0.0
	for region in _regions(per_chunk):
		chunk_area += _nav_area(region)
	print("X9-20 range 8 m: %d of 64 chunks in nav range, %d in collision range, %d shapes; tile layout %d region of %.0f m2, per-chunk layout %d regions of %.0f m2" % [
		in_nav, in_coll, _shapes(tile_gen), _regions(tile_gen).size(), tile_area,
		_regions(per_chunk).size(), chunk_area])
	t.check_eq(in_nav, 1, "the 8 m range reaches exactly one chunk")
	t.check_eq(in_coll, 1, "and one collider")
	t.check_eq(_shapes(tile_gen), 1, "which is the only shape kept")
	t.check_almost_eq(tile.world_bounds.size.x, 128.0, "the tile spans 128 m", 0.001)
	t.check(tile_area > 15000.0, "the tile bakes whole (%.0f m2 for a 128 m tile)" % tile_area)
	t.check(tile_area > chunk_area * 10.0,
		"a tile range binds at the tile, not at the range (%.0f m2 vs %.0f m2)" % [tile_area, chunk_area])
	t.check_eq(_regions(per_chunk).size(), 1, "the per-chunk layout bakes one 32 m region under the same range")
