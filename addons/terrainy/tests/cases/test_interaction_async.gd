extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X11**: the asynchronous pipeline (compose task, banded passes, the
## frame budget, the chunk/nav worker queues, the chunk scheduler) × the lifecycle (coalescing,
## teardown, abandon, revive, two generators in one scene, the API registry).
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x11.md (rows X11-01..X11-13) plus the eight
## bullets the card body names on top of it (X11-14..X11-19) and the binding-cap row X11-20.
## Verdicts and the measured numbers are in D:/Repos/Terrainy-audit/interactions/async.md.
##
## HOW THE ASYNC MEMBERS ARE DRIVEN - read this before trusting a verdict
##   A case runs *inside one frame* (the runner calls every `test_*` method from
##   `SceneTree._process`), so nothing here ever sleeps waiting for a timer and nothing waits for a
##   task without a deadline. The frame loop is pumped by hand (`_pump_until`, bounded by a wall
##   clock), and every "is it still running" question is answered from a counter or a
##   `WorkerThreadPool` query, never from a delay:
##   - "a compose is in flight" is *constructed*, not raced: `_request_rebuild(true)` queues, one
##     `_process(0.0)` dispatches the task and returns before `poll_task()` can see it, so
##     `_rebuild.task_id >= 0` is true the moment the test gets control back. That is why the
##     coalescing / paint-epoch / teardown rows are deterministic instead of flaky.
##   - "nothing was published" is asserted as object identity of `get_final_map()` /
##     `get_eval_cache()` / a chunk's `mesh_instance.mesh`, which is stronger than an equality of
##     values: a re-published map of the same heights would still be a different object.
##   - exit 139 at the end of a full-suite run is the documented teardown flake; `result:` is the
##     verdict.
##
## The band-parity rows use a grid cell of **0.3 m** (76.8 m / 256 cells) and, as the falsification
## control, the same scene at **1.0 m** - a cell that is not exactly representable is where a band
## that seeds one world coordinate and accumulates `cell` down its rows disagrees with the per-row
## product, and a power-of-two cell is where that bug hides. Fixtures stay at <= 256 cells.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")
const ChunkApplier = preload("res://addons/terrainy/gen/build/chunk_applier.gd")
const Diagnostics = preload("res://addons/terrainy/gen/build/diagnostics.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")

# =================================================================================================
# fixtures and observation
# =================================================================================================

## A mask snapshot stub whose `weights()` returns an **empty** array: the one shape the product
## treats as "this pass did not finish" (`Composer._apply_field` compares the size, and
## `ModifierSnapshot.apply` returns false). Used to fail a banded pass on purpose - the card's
## "simulated by a mask that returns an empty array".
class EmptyMask extends RefCounted:
	func weights(_grid, _rect: Rect2i, _dest, _threads: int = 1) -> PackedFloat32Array:
		return PackedFloat32Array()

## Threaded generator with the async path armed: multithreaded compose *and* chunk jobs, no
## navigation, no LOD, no GPU, one apply window per frame unless a case says otherwise.
func _async(resolution: int = 64, size: float = 64.0, configure: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator) -> void:
		g.use_multithreading = true
		g.use_gpu_paint = false
		g.navigation_enabled = false
		g.enable_lod = false
		g.chunk_apply_budget_ms = 0
		g.paint_layer_grid = 64
		if configure.is_valid():
			configure.call(g))

## A hard-edged additive region field carrying relief noise, so a compose has real work to band.
func _noise_field(height: float, extents: float, pos: Vector3 = Vector3.ZERO,
		weight: float = 4.0, noise_seed: int = 1) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = "Noise%d" % noise_seed
	f.domain_falloff = null
	f.region_size = Vector2(extents, extents)
	f.profile_height = height
	f.position = pos
	var rel := TerrainReliefSource.new()
	rel.weight = weight
	rel.noise_seed = noise_seed
	f.relief_layers = [rel]
	return f

## A flat whole-terrain field: a known constant height everywhere.
func _whole(height: float) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = "Whole"
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	return f

func _layer(gen: TerrainGenerator, kind: int = TerrainPaintLayer.PaintKind.HEIGHT_DELTA,
		layer_name: String = "Sculpt") -> TerrainPaintLayer:
	var l := TerrainPaintLayer.new()
	l.name = layer_name
	l.kind = kind
	gen.add_child(l)
	return l

## Difference of two float buffers, sample by sample: `{count, first, sa, sb}`.
func _diff(a: PackedFloat32Array, b: PackedFloat32Array) -> Dictionary:
	var n: int = mini(a.size(), b.size())
	var count: int = absi(a.size() - b.size())
	var first: int = -1
	for i in n:
		if a[i] != b[i]:
			count += 1
			if first < 0:
				first = i
	return {"count": count, "first": first, "sa": a.size(), "sb": b.size()}

## Pump the generator's own frame step until [param done] holds. Bounded by wall clock; returns
## `{ok, frames, elapsed_ms}` so a case can quote how many frames the work took.
func _pump_until(gen: TerrainGenerator, done: Callable, budget_ms: int = 30000) -> Dictionary:
	var start := Time.get_ticks_msec()
	var deadline := start + budget_ms
	var frames := 0
	while Time.get_ticks_msec() < deadline:
		step(gen)
		frames += 1
		if done.call():
			return {"ok": true, "frames": frames, "elapsed_ms": Time.get_ticks_msec() - start}
		OS.delay_usec(200)
	return {"ok": false, "frames": frames, "elapsed_ms": Time.get_ticks_msec() - start}

func _settle(gen: TerrainGenerator, budget_ms: int = 30000) -> Dictionary:
	return _pump_until(gen, func() -> bool: return not gen.is_rebuilding(), budget_ms)

## Queue a real rebuild and pump **exactly one** frame: the compose task is dispatched and still
## unpolled when this returns, which is the deterministic "in flight" state the async rows need.
## [param mutate] runs first and must change something that shapes the terrain, or `start()` takes
## the `compose_reused` path and no task exists. Returns the epoch the job was built with, or -1.
func _dispatch_one_frame(gen: TerrainGenerator, mutate: Callable = Callable()) -> int:
	if mutate.is_valid():
		mutate.call()
	rebuild_of(gen).request(true)
	step(gen)
	if rebuild_of(gen).job.is_empty():
		return -1
	return int(rebuild_of(gen).job.get("paint_epoch", -1))

## The job dictionary `RebuildController.start()` would build, from the outside: every key
## `run_compose_job` reads, with the plan under the test's control so a case can fail a pass.
func _compose_job(gen: TerrainGenerator, plan, grid, threads: int) -> Dictionary:
	var palette: Array = []
	var owned: Array = []
	var gen_y: float = gen.global_position.y if gen.is_inside_tree() else gen.position.y
	var capture: Array = MaterialBuilder.capture_palette(palette, owned, gen_y)
	return {
		"plan": plan, "grid": grid, "base_height": gen.base_height,
		"min_height": gen.min_height, "max_height": gen.max_height,
		"previous_cache": {}, "reuse_procedural": false, "procedural": null, "unit_weights": {},
		"world": gen.get_terrain_world_rect(), "palette": capture, "paint_grid": gen.paint_layer_grid,
		"texture_array_size": gen.texture_array_size, "generator_y": gen_y,
		"compose_sig": "fixture", "paint_sig": "fixture", "paint_epoch": gen.get_paint_epoch(),
		"rebuild_id": gen.get_rebuild_id(),
		"hash_rects": {}, "worker_threads": threads,
	}

# =================================================================================================
# X11-01 - a detached compose x the test runner's error attribution
# =================================================================================================

## X11-01 - a **detached** compose (`RebuildController.abandon_task()` at teardown) × the runner's
## per-case error attribution.
##
## Binding: `_exit_tree()` calls `_rebuild.abandon_task()`, which sets `task_id = -1` and drops the
## job dictionary (rebuild_controller.gd:118-121) - the pool task cannot be cancelled, so a
## *banded* pass of that compose keeps running with its own data while the main thread moves on.
## The runner collects script errors per case (`_collect_script_errors()` appends under the current
## `_case_name::_test_name`), and a script error raised by that detached band is logged by whichever
## case is current when it lands. That is the suite's one intermittent red
## (`composer.gd:93` "Out of bounds in the band lambda" on
## `test_regression_paint::test_opacity_clamps_and_zero_disables_the_layer`).
## Broken shape: abandon is treated as "stopped" - the test would then also believe nothing is
## running and could publish a half-written map, and the error would have no owner at all.
func test_x11_01_a_detached_compose_vs_the_runner_s_error() -> void:
	var gen := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 4
		g.chunk_size = 64)
	var a := _noise_field(17.0, 40.0, Vector3(-8, 0, 0), 5.0, 3)
	gen.add_child(a)
	gen.add_child(_noise_field(9.0, 30.0, Vector3(10, 0, 6), 2.5, 11))
	spawn(gen)
	gen.rebuild_now()
	var map_before = gen.get_final_map()
	var id_before: int = gen.get_rebuild_id()
	t.check(map_before != null, "the fixture published a first map")

	# Build a job and abandon it in the same frame; the task id is kept here on purpose.
	_dispatch_one_frame(gen, func() -> void:
		a.profile_height = 18.0)
	var my_task: int = rebuild_of(gen).task_id
	t.check(my_task >= 0, "a compose task was dispatched (task id %d)" % my_task)
	var t_abandon := Time.get_ticks_usec()
	rebuild_of(gen).abandon_task()
	var abandon_usec := Time.get_ticks_usec() - t_abandon
	var alive_after: bool = my_task >= 0 and not WorkerThreadPool.is_task_completed(my_task)
	t.check_eq(rebuild_of(gen).task_id, -1, "abandon_task() forgot the task without waiting")
	t.check(rebuild_of(gen).job.is_empty(), "and dropped the job dictionary")
	t.check(abandon_usec < 5000, "abandon returned in %d usec - it never waits for the task" % abandon_usec)
	t.check(alive_after, "the pool task was still running when abandon returned (no cancellation exists)")

	# Let it finish (bounded) and clean up the pool entry the product deliberately leaks.
	var wait_start := Time.get_ticks_msec()
	var deadline := wait_start + 5000
	while my_task >= 0 and not WorkerThreadPool.is_task_completed(my_task) and Time.get_ticks_msec() < deadline:
		OS.delay_usec(200)
	var task_ms := Time.get_ticks_msec() - wait_start
	if my_task >= 0:
		WorkerThreadPool.wait_for_task_completion(my_task)
	t.check(abandon_usec * 20 < maxi(task_ms, 1) * 1000,
		"abandon took %d usec against a %d ms compose - the window is a fraction of the work" % [abandon_usec, task_ms])

	# The detached result is never published: same map object, same rebuild id, and pumping the
	# frame loop does not change that (poll_task() returns early on an empty job).
	t.check(gen.get_final_map() == map_before, "the abandoned compose published nothing")
	t.check_eq(gen.get_rebuild_id(), id_before + 1, "its rebuild id was consumed and never completed")
	var pumped := 0
	for i in 4:
		step(gen)
		pumped += 1
	t.check(gen.get_final_map() == map_before, "four more frames published nothing either (%d pumped)" % pumped)
	t.check(not gen.is_rebuilding(), "and the host considers itself idle")

	# ...which is exactly the hazard: the work keeps going with no owner, and the runner bills a
	# script error it raises to whatever case is current (see async.md for the quoted occurrences).
	print("X11-01 abandon %d usec, detached task %d ms, map untouched over %d frames" % [abandon_usec, task_ms, pumped])
	t.skip((("UNTESTABLE (harness attribution, not a product gap — the band pass it used to expose is"
		+ " fixed in 2ecbc9b, register IX17): `abandon_task()` leaves the compose task running"
		+ " (measured: %d usec to abandon, the task alive %d ms longer) and the runner attributes a script"
		+ " error raised by that detached band to whichever case is current (test_runner.gd:53-59"
		+ " collects under `_case_name::_test_name`). The mechanism is measured here; the attribution"
		+ " itself cannot be observed from inside a case without touching the harness. Manual/next check:"
		+ " record the case label into the error context at dispatch, or make `abandon_task()` the owner"
		+ " of an error sink that swallows its groups' errors, then re-run the full suite")
		% [abandon_usec, task_ms]))

# =================================================================================================
# X11-02 - compose_worker_threads 1 / 2 / 8 x a cell that is not exactly representable
# =================================================================================================

## X11-02 - the compose's worker-thread budget × a cell size that is not exactly representable
## (0.3 m = 76.8 / 256).
##
## Binding: a banded pass recomputes each row's world coordinate from the row index
## (`TerrainGrid.world_z`), so the split is a cost decision and never a semantic one. With
## `band_count(rows=257, threads, MIN_ROWS_PER_BAND=8) == threads` the three runs really are split
## 1 / 2 / 8 ways, and every banded pass of the compose (field prefetch, blend, clamp, modifier
## masks) is exercised at 0.3 m - a cell whose `origin + row * cell` product is not reproduced by
## `acc += cell`.
## Broken shape: one bit of difference between the 1-thread and the 8-thread map, i.e. a value that
## depends on where a band started.
func test_x11_02_compose_worker_threads_1_2_8_at_cell_0_3() -> void:
	var gen := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 8
		g.chunk_size = 64)
	gen.add_child(_noise_field(18.0, 40.0, Vector3(-8, 0, 0), 5.0, 3))
	gen.add_child(_noise_field(11.0, 34.0, Vector3(9, 0, 7), 3.0, 11))
	var group := TerrainFieldGroup.new()
	group.add_child(_noise_field(6.0, 18.0, Vector3(-6, 0, 6), 2.0, 23))
	group.add_child(_noise_field(8.0, 18.0, Vector3(4, 0, 6), 1.5, 29))
	var smooth := TerrainSmoothModifier.new()
	smooth.radius = 2.0
	smooth.space = TerrainTypes.Space.GROUP
	group.add_child(smooth)
	gen.add_child(group)
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 14.0
	var mask := TerrainMaskRegion.new()
	mask.size = Vector2(20, 20)
	mask.falloff = null
	clamp_mod.mask = mask
	gen.add_child(clamp_mod)
	spawn(gen)
	gen.rebuild_now()

	var grid = gen.get_grid()
	t.check_almost_eq(grid.cell, 0.3, "cell is 0.3 m", 0.000001)
	t.check_eq(gen.compose_worker_threads(), 8, "the generator composes on 8 bands (16 cores / 2)")
	var plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var maps := {}
	for threads in [1, 2, 8]:
		var bands := BandTask.band_count(grid.samples, threads, BandTask.MIN_ROWS_PER_BAND)
		t.check_eq(bands, threads, "%d threads really split the %d rows into %d bands" % [threads, grid.samples, bands])
		var composer := Composer.new()
		composer.worker_threads = threads
		composer.previous_cache = {}
		var map = composer.compose(plan, grid, gen.base_height, gen.min_height, gen.max_height)
		t.check(not composer.failed, "%d threads: no pass reported a failure" % threads)
		maps[threads] = map.data
	var d12 := _diff(maps[1], maps[2])
	var d18 := _diff(maps[1], maps[8])
	t.check_eq(d12["count"], 0, "1 vs 2 threads bit-identical over %d samples (first diff %d)" % [d12["sa"], d12["first"]])
	t.check_eq(d18["count"], 0, "1 vs 8 threads bit-identical over %d samples (first diff %d)" % [d18["sa"], d18["first"]])
	var shipped = gen.get_final_map()
	var d_ps := _diff(maps[8], shipped.data)
	t.check_eq(d_ps["count"], 0, "the pipeline's own 8-band compose equals the direct one")
	print("X11-02 cell 0.3, 257 rows: bands 1/2/8, diffs 1-vs-2 %d, 1-vs-8 %d of %d" % [
		d12["count"], d18["count"], d18["sa"]])

# =================================================================================================
# X11-03 - max_worker_threads x BandTask.MIN_ROWS_PER_BAND on a 4-row modifier rect
# =================================================================================================

## X11-03 - the thread budget (`max_worker_threads`, hence `compose_worker_threads()`) ×
## `BandTask.MIN_ROWS_PER_BAND`: `band_count(rows, threads, MIN)` divides by the row count first, so
## a 4-row rect on 8 threads runs **one** band and the parallel path is not exercised at all.
##
## Binding: `band_count()` = `clampi(rows / MIN_ROWS_PER_BAND, 1, threads)`; a rect of fewer than
## `MIN_ROWS_PER_BAND` rows can never produce a second band, whatever the thread budget says.
## Broken shape: (a) a band count that follows the thread budget instead of the rows (a 4-row rect
## on 8 threads reported as 8 bands), or (b) a small-rect pass whose result depends on the split -
## the reason the cap exists is that the split must be irrelevant, so both are asserted.
func test_x11_03_thread_budget_vs_min_rows_per_band_on_a_4_row_rect() -> void:
	t.check_eq(BandTask.MIN_ROWS_PER_BAND, 8, "the one definition of the minimum band height")
	var grid := TerrainGrid.new(256, 76.8)
	var rect: Rect2i = grid.rect_for_world(Rect2(-2.0, -0.6, 4.0, 1.2), 1)
	t.check(rect.size.y < BandTask.MIN_ROWS_PER_BAND,
		"the 1.2 m rect is %d rows of 0.3 m, below the %d-row floor" % [rect.size.y, BandTask.MIN_ROWS_PER_BAND])
	t.check_eq(BandTask.band_count(rect.size.y, 8, BandTask.MIN_ROWS_PER_BAND), 1,
		"8 threads still run this rect inline")
	t.check_eq(BandTask.band_count(rect.size.y, 16, BandTask.MIN_ROWS_PER_BAND), 1,
		"16 threads too: the row count caps the split, not the threads")
	t.check(BandTask.band_count(rect.size.y * 3, 8, BandTask.MIN_ROWS_PER_BAND) > 1,
		"three times as many rows would band (%d)" % BandTask.band_count(rect.size.y * 3, 8, BandTask.MIN_ROWS_PER_BAND))

	# The same rect through a real modifier pass: serial and 8-thread runs must agree exactly.
	var snaps: Array = []
	for threads in [1, 8]:
		var snap := ModifierSnapshot.new()
		snap.op = ModifierSnapshot.Op.CLAMP
		snap.use_min = false
		snap.clamp_max = 2.0
		snap.bounds = Rect2(-2.0, -0.6, 4.0, 1.2)
		snaps.append([snap, threads])
	var a := HMap.new(grid.full_rect(), 5.0)
	var b := HMap.new(grid.full_rect(), 5.0)
	t.check(snaps[0][0].apply(a, grid, 0.0, 1.0, int(snaps[0][1])), "serial clamp pass reports success")
	t.check(snaps[1][0].apply(b, grid, 0.0, 1.0, int(snaps[1][1])), "8-thread clamp pass reports success")
	var d := _diff(a.data, b.data)
	t.check_eq(d["count"], 0, "the small-rect modifier is bit-identical over 1 and 8 threads")
	t.check_almost_eq(b.get_at(rect.position.x + 1, rect.position.y + 1), 2.0, "the pass acted inside the rect", 0.0001)

	# And in a real scene: the same clamp as a node, composed on 8 and on 1 band.
	var gen8 := _scene_with_small_clamp(8)
	var gen1 := _scene_with_small_clamp(1)
	t.check_eq(gen8.compose_worker_threads(), 8, "the 8-band scene really composes on 8")
	t.check_eq(gen1.compose_worker_threads(), 1, "the 1-band scene really composes on 1")
	var dg := _diff(gen8.get_final_map().data, gen1.get_final_map().data)
	t.check_eq(dg["count"], 0, "scene parity at a 4-row modifier rect (%d samples)" % dg["sa"])
	var centre: Vector2i = gen8.get_grid().sample_of(Vector2(0, 0))
	t.check_almost_eq(gen8.get_final_map().get_at(centre.x, centre.y), 2.0,
		"the clamped band reached the composed map", 0.0001)
	t.check_almost_eq(gen8.get_final_map().get_at(2, 2), 5.0, "and the untouched corner kept the field height", 0.0001)
	print("X11-03 rect %s = %d rows, bands(8)=%d bands(16)=%d, parity diffs %d" % [str(rect), rect.size.y,
		BandTask.band_count(rect.size.y, 8, BandTask.MIN_ROWS_PER_BAND),
		BandTask.band_count(rect.size.y, 16, BandTask.MIN_ROWS_PER_BAND), dg["count"]])

## A scene whose only modifier is a clamp restricted to a 1.2 m (4-row) band by its mask.
func _scene_with_small_clamp(max_threads: int) -> TerrainGenerator:
	var gen := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = max_threads
		g.chunk_size = 128)
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 2.0
	var mask := TerrainMaskRegion.new()
	mask.size = Vector2(4.0, 1.2)
	mask.falloff = null
	clamp_mod.mask = mask
	gen.add_child(_whole(5.0))
	gen.add_child(clamp_mod)
	spawn(gen)
	gen.rebuild_now()
	return gen

# =================================================================================================
# X11-04 - chunk_apply_budget_ms = 0 x the tail
# =================================================================================================

## X11-04 - a zero chunk apply budget × `tail_budget_ms`.
##
## Binding: `apply_mesh_results()` builds `budgeted_window = budgeted and budget_usec > 0`, so
## `chunk_apply_budget_ms = 0` makes the window unbudgeted (`remaining_ms()` is INF) and
## `can_spend_tail()` returns true unconditionally - the "the tail is a unit of its own" contract
## collapses when the budget is off, and the `all_applied` tail rides in the same frame as the last
## chunk commit.
## Broken shape: a build with budget 0 that *still* defers the tail (a `can_spend_tail()` that
## checks `applied > 0` before the unbudgeted short-circuit), or one that never emits the tail
## because the frame "ran out".
func test_x11_04_zero_apply_budget_vs_the_tail_contract() -> void:
	var zero := _tail_run(0)
	var eight := _tail_run(8)
	t.check(zero["ok"], "budget 0: the rebuild settled (%d frames)" % zero["frames"])
	t.check_eq(zero["tail_deferred"], 0, "budget 0: the tail was never deferred")
	t.check_eq(zero["all_frame"], zero["last_apply_frame"],
		"budget 0: all_applied landed in the same frame as the last commit (frame %d)" % zero["all_frame"])
	t.check(eight["ok"], "budget 8: the rebuild settled (%d frames)" % eight["frames"])
	t.check(eight["tail_deferred"] >= 1, "budget 8: the tail was handed to a later frame (%d deferrals)" % eight["tail_deferred"])
	t.check(eight["all_frame"] > eight["last_apply_frame"],
		"budget 8: all_applied came after the last commit frame (%d > %d)" % [eight["all_frame"], eight["last_apply_frame"]])
	# The gate itself, straight off the applier the two runs left behind.
	var gen := _async(64, 64.0)
	spawn(gen)
	gen.rebuild_now()
	var applier = applier_of(gen)
	gen.chunk_apply_budget_ms = 0
	applier._budget_start_usec = Time.get_ticks_usec()
	applier._budgeted_window = false
	t.check(applier.can_spend_tail(0), "unbudgeted: the tail may ride a frame that committed nothing")
	t.check(applier.can_spend_tail(7), "unbudgeted: and one that committed seven chunks")
	gen.chunk_apply_budget_ms = 8
	applier._budgeted_window = true
	t.check(not applier.can_spend_tail(1), "budgeted: a committing frame hands the tail on")
	print("X11-04 budget 0: %d frames, tail deferred %d, all_applied frame %d / last commit %d; budget 8: %d frames, deferred %d, frames %d / %d" % [
		zero["frames"], zero["tail_deferred"], zero["all_frame"], zero["last_apply_frame"],
		eight["frames"], eight["tail_deferred"], eight["all_frame"], eight["last_apply_frame"]])

## One budgeted rebuild pumped frame by frame, with the frame index of the last chunk commit and of
## the `all_applied` tail reported beside the deferral count.
func _tail_run(budget_ms: int) -> Dictionary:
	var gen := _async(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 16
		g.chunk_apply_budget_ms = budget_ms
		g.tail_budget_ms = 4)
	gen.add_child(_noise_field(6.0, 40.0, Vector3(-10, 0, 0), 3.0, 5))
	spawn(gen)
	gen.rebuild_now()
	gen.add_child(_noise_field(9.0, 36.0, Vector3(8, 0, 6), 4.0, 7))
	var last_apply := -1
	var all_frame := -1
	var deferred := 0
	var frames := 0
	var deadline := Time.get_ticks_msec() + 30000
	while Time.get_ticks_msec() < deadline:
		var before: Dictionary = gen.get_diagnostics()["counters"].duplicate()
		step(gen)
		frames += 1
		var after: Dictionary = gen.get_diagnostics()["counters"]
		if int(after.get("chunks_applied", 0)) > int(before.get("chunks_applied", 0)):
			last_apply = frames
		if int(after.get("all_applied", 0)) > int(before.get("all_applied", 0)):
			all_frame = frames
		deferred = maxi(deferred, int(after.get("tail_deferred", 0)))
		if not gen.is_rebuilding():
			break
		OS.delay_usec(200)
	return {"ok": not gen.is_rebuilding(), "frames": frames, "last_apply_frame": last_apply,
		"all_frame": all_frame, "tail_deferred": deferred}

# =================================================================================================
# X11-05 - paint_epoch x a stroke during an in-flight compose
# =================================================================================================

## X11-05 - `paint_epoch` × a brush stroke landing while a compose is in flight.
##
## Binding: the job carries `paint_epoch` as it was when `start()` built it
## (rebuild_controller.gd:209); `apply_composition()` drops a job whose epoch moved, clears
## `_paint_signature` and re-requests (terrain_generator.gd:982-987), because the stroke already
## repainted its own rect into `_final` (`_repaint_region`) and publishing the pre-stroke composite
## would clobber it.
## Broken shape: the stale compose is published (the stroke reads 0 m again), or the stroke is
## applied twice (the stale map plus the local repaint, then the re-compose adds it a second time:
## +4 m for a 2 m raise), or the planes keep the dropped job's revision.
func test_x11_05_stroke_during_an_in_flight_compose() -> void:
	var gen := _async(64, 64.0)
	var hill := _noise_field(5.0, 24.0, Vector3(-20, 0, -20), 0.0, 3)
	hill.relief_layers = []
	gen.add_child(hill)
	var layer := _layer(gen)
	spawn(gen)
	gen.rebuild_now()
	var id_before: int = gen.get_rebuild_id()
	t.check_almost_eq(h_at(gen, 0, 0), 0.0, "the painted spot starts at 0 m", 0.0001)

	var epoch_at_build: int = _dispatch_one_frame(gen, func() -> void:
		hill.profile_height = 7.0)
	t.check(epoch_at_build >= 0, "a compose was dispatched with epoch %d" % epoch_at_build)
	t.check_eq(rebuild_of(gen).task_id >= 0 or not rebuild_of(gen).job.is_empty(), true, "and it is in flight")

	var rect: Rect2i = gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.RAISE,
		Vector3(0.0, gen.get_height_at(Vector3(0, 0, 0)), 0.0), 6.0, 2.0)])
	t.check(rect.size.x > 0, "the stroke painted a %s px rect" % str(rect.size))
	t.check_eq(gen.get_paint_epoch(), epoch_at_build + 1, "the stroke moved the paint epoch")

	var pump := _settle(gen)
	t.check(pump["ok"], "the generator settled after the drop (%d frames)" % pump["frames"])
	t.check_eq(gen.get_rebuild_id(), id_before + 2,
		"the stale compose was dropped and one re-compose published (id %d -> %d)" % [id_before, gen.get_rebuild_id()])
	t.check_almost_eq(h_at(gen, 0, 0), 2.0, "the stroke survives exactly once (2 m, not 0 and not 4)", 0.0001)
	t.check_almost_eq(h_at(gen, 25, 25), 0.0, "outside the stroke nothing was added", 0.0001)
	var planes: Dictionary = gen.get_weight_planes()
	t.check(planes.has("revision"), "the published planes carry a revision")
	t.check_eq(int(planes.get("revision", -99)), int(gen.get_state().planes_revision),
		"the planes in use are the re-composed ones, not the dropped job's")
	t.check_not_eq(String(gen.get_paint_signature()), "", "the paint signature was rebuilt after the drop")

	# Reference: the same scene (and the same hill edit) with the stroke applied before any compose.
	var twin := _async(64, 64.0)
	var twin_hill := _noise_field(5.0, 24.0, Vector3(-20, 0, -20), 0.0, 3)
	twin_hill.relief_layers = []
	twin.add_child(twin_hill)
	var twin_layer := _layer(twin)
	spawn(twin)
	twin_hill.profile_height = 7.0
	twin.paint_stamps(twin_layer, [stamp(BrushStamp.StrokeOp.RAISE, Vector3(0.0, 0.0, 0.0), 6.0, 2.0)])
	twin.rebuild_now()
	var d := _diff(gen.get_final_map().data, twin.get_final_map().data)
	t.check_eq(d["count"], 0, "the in-flight stroke ends bit-identical to a pre-stroke build (%d diffs)" % d["count"])
	print("X11-05 stroke during compose: epoch %d -> %d, rebuild id %d -> %d, parity diffs %d" % [
		epoch_at_build, gen.get_paint_epoch(), id_before, gen.get_rebuild_id(), d["count"]])

# =================================================================================================
# X11-06 - chunk_size change x layout_dirty
# =================================================================================================

## X11-06 - a `chunk_size` change × `RebuildController.layout_dirty`.
##
## Binding: the reuse test is `compose_sig == get_compose_signature() and paint_sig == ... and not
## layout_dirty` (rebuild_controller.gd:185); the `chunk_size` setter sets `layout_dirty = true`
## (terrain_generator.gd:125), so a layout change recomposes even when every signature matches -
## the chunk rects moved, and the per-chunk hashes are per rect.
## Broken shape: `chunk_size` changed with unchanged heights taking the `compose_reused` path -
## the chunk graph is then reseeded from hashes taken over rects that no longer exist, and the
## first edit after the resize silently keeps the old chunk boundaries.
func test_x11_06_chunk_size_change_vs_layout_dirty() -> void:
	var gen := _async(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32)
	gen.add_child(_noise_field(12.0, 40.0, Vector3(-8, 0, 0), 4.0, 3))
	spawn(gen)
	gen.rebuild_now()
	var map_before = gen.get_final_map()
	t.check_eq(int(gen.get_diagnostics()["counters"].get("compose_reused", 0)), 0, "the first build composed")
	t.check_eq(gen.get_chunk_manager().chunks.size(), 16, "128 cells / 32 = a 4x4 chunk grid")

	# Control: a rebuild with nothing changed takes the reuse path.
	gen.rebuild_now()
	t.check_eq(int(gen.get_diagnostics()["counters"].get("compose_reused", 0)), 1,
		"an unchanged rebuild reused the composition")

	# A layout change with identical heights must not.
	gen.chunk_size = 16
	t.check(rebuild_of(gen).layout_dirty, "the chunk_size setter marked the layout dirty")
	gen.rebuild_now()
	t.check_eq(int(gen.get_diagnostics()["counters"].get("compose_reused", 0)), 0,
		"a chunk_size change recomposed instead of reusing")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("units", 0)) > 0, true, "and the plan was scanned")
	t.check(not rebuild_of(gen).layout_dirty, "the commit cleared layout_dirty")
	t.check_eq(gen.get_chunk_manager().chunks.size(), 64, "the chunk grid really is 8x8 now")
	var d := _diff(map_before.data, gen.get_final_map().data)
	t.check_eq(d["count"], 0, "the heights are untouched (%d diffs) - only the layout moved" % d["count"])
	var dirty: int = gen.get_diagnostics()["dirty_chunks"]
	t.check_eq(dirty, 0, "every re-cut chunk was built (dirty %d)" % dirty)
	print("X11-06 chunk_size 32 -> 16 with unchanged heights: compose_reused 1 (control) then 0, chunks 16 -> 64")

# =================================================================================================
# X11-07 - a failed banded pass x Composer.failed x fail-closed publication
# =================================================================================================

## X11-07 - a banded pass that fails (a mask whose `weights()` returns an empty array) ×
## `Composer.failed` × the inline retry × nothing published.
##
## Binding: a mask pass that cannot finish makes `_apply_field` set `failed` and skip the field
## (composer.gd:235-243); `run_compose_job()` then retries **once** with `worker_threads = 1`
## (rebuild_controller.gd:286-298) and, if it fails again, sets `job["failed"]` and returns without
## a `result`. `poll_task()` sees no result, pushes an error and emits `build_failed`
## (rebuild_controller.gd:139-143) - the host's `apply_composition()` is never reached, so the old
## map, `_eval_cache`, the planes and every chunk mesh stay exactly as they were.
## Broken shape: a retry that is not reported (`retried_inline`), a half-written map published as
## the terrain, or `build_failed` never emitted (a silent freeze at the last good state).
func test_x11_07_a_failed_banded_pass_vs_fail_closed_publication() -> void:
	var gen := _async(64, 64.0)
	gen.add_child(_noise_field(9.0, 30.0, Vector3(-4, 0, 0), 3.0, 3))
	gen.add_child(_noise_field(6.0, 26.0, Vector3(5, 0, 4), 2.0, 13))
	spawn(gen)
	gen.rebuild_now()
	var grid = gen.get_grid()
	var chunks = gen.get_chunk_manager()
	var chunk_key: Vector2i = chunks.chunks.keys()[0]
	var chunk = chunks.chunks[chunk_key]
	var map_before = gen.get_final_map()
	var cache_before = gen.get_eval_cache()
	var planes_before = gen.get_weight_planes()
	var mesh_before = chunk.mesh_instance.mesh
	t.check(map_before != null and mesh_before != null, "the fixture has a published map and a mesh")

	# (1) The banded pass fails on its mask, twice: once banded, once inline.
	var broken_plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var first_field = null
	for unit in broken_plan.all_units():
		if unit.kind == CompositionPlan.UnitKind.FIELD:
			first_field = unit
			break
	t.check(first_field != null, "the plan has a FIELD unit to break")
	first_field.mask = EmptyMask.new()
	var job := _compose_job(gen, broken_plan, grid, 4)
	RebuildController.run_compose_job(job)
	t.check(bool(job.get("retried_inline", false)), "the failed banded pass was retried inline once")
	t.check(not job.has("result"), "the retry failed too, so the job carries no result")
	t.check(bool(job.get("failed", false)), "and it is marked failed")
	# Control: the same fixture with the real masks publishes.
	var good_plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var good_job := _compose_job(gen, good_plan, grid, 4)
	RebuildController.run_compose_job(good_job)
	t.check(good_job.has("result"), "control: an unbroken plan produced a result")
	var d_control := _diff(good_job["result"]["final"].data, map_before.data)
	t.check_eq(d_control["count"], 0, "control: and it equals the published map")

	# (2) Fail closed: the failed job reaches poll_task() instead of apply_composition().
	var failed_messages: Array = []
	gen.terrain_build_failed.connect(func(message: String) -> void: failed_messages.append(message))
	rebuild_of(gen).job = job
	rebuild_of(gen).task_id = -1
	rebuild_of(gen).poll_task()
	t.check_eq(failed_messages.size(), 1, "terrain_build_failed was emitted exactly once")
	t.check(String(failed_messages[0]).contains("failed"), "and says the composition failed (%s)" % str(failed_messages[0]))
	t.check(rebuild_of(gen).job.is_empty(), "the failed job was consumed, not kept for a retry")
	t.check(gen.get_final_map() == map_before, "the terrain is still the previous map object")
	t.check(gen.get_eval_cache() == cache_before, "the evaluation cache was not replaced")
	t.check(gen.get_weight_planes() == planes_before, "the planes were not replaced")
	t.check(chunk.mesh_instance.mesh == mesh_before, "the chunk mesh was not rebuilt")
	t.check_eq(gen.get_diagnostics()["dirty_chunks"], 0, "and no chunk was marked dirty by the failure")
	print("X11-07 broken mask: retried_inline=%s failed=%s result=%s; control diffs %d; nothing published" % [
		str(job.get("retried_inline", false)), str(job.get("failed", false)), str(job.has("result")), d_control["count"]])

# =================================================================================================
# X11-09 - _diagnostics.record() (a sum) x a per-item duration
# =================================================================================================

## X11-09 - `Diagnostics.record()` (which **adds**) × a per-item duration such as one nav bake.
##
## Binding: `record()` accumulates (`_phases[phase] += elapsed`) because a phase legitimately runs
## once per chunk, while `set_last()` replaces - and the nav bake uses the pair
## (`record("nav_bake_sum")`, `set_last("nav_bake_last")`, chunk_applier.gd:1066-1073). Recording
## both through `record()` made a report print the *sum* of 16 bakes as a single bake (21 059 ms).
## Broken shape: `nav_bake_last` equal to the sum after two bakes, i.e. a per-item number that grows
## with the number of items.
func test_x11_09_diagnostics_record_sum_vs_a_per_item_duration() -> void:
	var diag := Diagnostics.new()
	diag.begin_rebuild(1)
	diag.record("nav_bake_sum", 1300)
	diag.record("nav_bake_sum", 700)
	diag.set_last("nav_bake_last", 1300)
	diag.set_last("nav_bake_last", 700)
	t.check_eq(diag.phase_ms("nav_bake_sum"), 2000, "record() accumulated the two bakes")
	t.check_eq(diag.phase_ms("nav_bake_last"), 700, "set_last() kept only the last one")
	diag.record("nav_bake_last", 50)
	t.check_eq(diag.phase_ms("nav_bake_last"), 750,
		"and record() on the same key would have added it - the shape the fix exists for")
	var report := diag.end_rebuild()
	t.check(report.contains("nav_bake_last 750 ms"), "the report prints the per-item key (%s)" % report)
	t.check(report.contains("nav_bake_sum 2000 ms"), "beside the sum")

	# The real pair, from two synchronous bakes of one tile.
	var gen := make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.use_multithreading = false
		g.navigation_tile_chunks = 4)
	spawn(gen)
	gen.rebuild_now()
	diagnostics_of(gen).begin_rebuild(gen.get_rebuild_id())
	gen.bake_navigation(true)
	gen.bake_navigation(true)
	var counters: Dictionary = gen.get_diagnostics()["counters"]
	var phases: Dictionary = gen.get_diagnostics()["phases"]
	t.check_eq(int(counters.get("nav_bakes", 0)), 2, "two bakes were counted")
	var last: int = int(phases.get("nav_bake_last", 0))
	var sum: int = int(phases.get("nav_bake_sum", 0))
	t.check(sum >= last, "the sum is at least the last item (%d vs %d ms)" % [sum, last])
	print("X11-09 two nav bakes: nav_bakes=%d, nav_bake_last=%d ms, nav_bake_sum=%d ms" % [
		int(counters.get("nav_bakes", 0)), last, sum])

# =================================================================================================
# X11-11 - teardown order x WorkerThreadPool.wait_for_task_completion
# =================================================================================================

## X11-11 - teardown order × `WorkerThreadPool.wait_for_task_completion()` (no timeout).
##
## Binding: `_exit_tree()` abandons the compose **before** it cancels and waits
## (terrain_generator.gd:585-602): `abandon_task()` only forgets the task id, then
## `cancel_all_work()` detaches every group and `pipeline.wait_for_pending(TEARDOWN_WAIT_MS)` is the
## only blocking call, bounded at 1.5 s. Waiting for the *compose task* first would block the main
## thread for the rest of an 11-12 s compose (the "reload and the editor freezes" report).
## Broken shape: `_exit_tree` blocking for the compose's full duration, or a map published while the
## node is leaving (a half-published terrain), or a live worker group left behind.
func test_x11_11_teardown_order_vs_the_untimed_wait() -> void:
	var gen := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 4
		g.chunk_size = 64)
	var hill := _noise_field(17.0, 40.0, Vector3(-8, 0, 0), 5.0, 3)
	gen.add_child(hill)
	gen.add_child(_noise_field(9.0, 30.0, Vector3(10, 0, 6), 2.5, 11))
	spawn(gen)
	gen.rebuild_now()
	var published = gen.get_final_map()
	var published_hash: int = hash(published.data)
	# Second compose, dispatched and left unpolled: this is the state a scene reload finds.
	var epoch := _dispatch_one_frame(gen, func() -> void:
		hill.profile_height = 18.0)
	t.check(epoch >= 0, "a compose is in flight when the node leaves the tree")
	t.check(rebuild_of(gen).task_id >= 0, "the compose task is alive (id %d)" % rebuild_of(gen).task_id)
	var t0 := Time.get_ticks_msec()
	tree.root.remove_child(gen)
	var elapsed := Time.get_ticks_msec() - t0
	t.check(elapsed < TerrainGenerator.TEARDOWN_WAIT_MS + 500,
		"teardown took %d ms against a %d ms budget" % [elapsed, TerrainGenerator.TEARDOWN_WAIT_MS])
	t.check(elapsed < 1000, "and it did not wait for the compose itself (%d ms)" % elapsed)
	t.check_eq(rebuild_of(gen).task_id, -1, "the compose was abandoned, not awaited")
	t.check(rebuild_of(gen).job.is_empty(), "its job dictionary is gone")
	t.check(applier_of(gen).is_detached(), "the applier is inert")
	t.check(not applier_of(gen).has_worker_work(), "no worker group is alive after the wait")
	t.check_eq(hash(gen.get_final_map().data), published_hash, "the published map is the one from before")
	t.check(not gen.is_rebuilding(), "and the host reports nothing pending")
	gen.queue_free()
	print("X11-11 teardown with a compose in flight: %d ms, no live groups, map unchanged" % elapsed)

# =================================================================================================
# X11-12 - ChunkScheduler.Priority x an edit during LOD churn
# =================================================================================================

## X11-12 - `ChunkScheduler.Priority` × an edit landing during LOD churn.
##
## Binding: `enqueue()` keeps **one** entry per chunk (`_entries[key]`). When the class *changes* it
## replaces `priority`, `frame` **and** `seq` and appends the entry to the new class queue
## (chunk_scheduler.gd:109-136): a chunk queued to coarsen that is then edited loses its queue
## position and the frame it had been waiting since, and its starvation rank
## (`priority * boost_after_frames - waited`) restarts at zero - that is the price of becoming more
## important. A re-enqueue in the **same** class must not restart that clock, or the guard can never
## promote anything: a NAV chunk re-queued every frame accrued `waited == 0` forever while a fresh
## EDIT unit (rank 0) always beat it (register IX19).
## Broken shape: two entries for one chunk (the chunk is built twice, once per class), a same-class
## re-enqueue that resets `frame`, or a class change that keeps the old `seq` so the EDIT stream
## inherits LOD's back-of-queue place.
func test_x11_12_chunk_scheduler_priority_vs_edit_during_lod() -> void:
	var gen := _async(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 16
		g.enable_lod = true)
	gen.add_child(_noise_field(10.0, 50.0, Vector3.ZERO, 3.0, 3))
	spawn(gen)
	gen.rebuild_now()
	var chunks = gen.get_chunk_manager()
	var scheduler = applier_of(gen).scheduler
	var keys: Array = chunks.chunks.keys()
	t.check(keys.size() >= 3, "the fixture has %d chunks" % keys.size())
	var a = chunks.chunks[keys[0]]
	var b = chunks.chunks[keys[1]]
	var c = chunks.chunks[keys[2]]

	# The LOD path queues (that is what the controller does when the camera moves).
	scheduler.begin_frame(Time.get_ticks_msec())
	scheduler.enqueue(a, ChunkScheduler.Priority.LOD_COARSEN)
	scheduler.enqueue(b, ChunkScheduler.Priority.LOD_REFINE)
	scheduler.begin_frame(Time.get_ticks_msec() + 16)
	scheduler.begin_frame(Time.get_ticks_msec() + 32)
	var entry = scheduler._entries[a.key]
	var seq_before: int = int(entry["seq"])
	var frame_before: int = int(entry["frame"])
	t.check_eq(scheduler.queued(), 2, "two chunks are queued")
	t.check_eq(int(scheduler.stats()["classes"]["lod_coarsen"]), 1, "one of them to coarsen")

	# The edit arrives while the chunk waits in the LOD class.
	scheduler.enqueue(a, ChunkScheduler.Priority.EDIT)
	var after = scheduler._entries[a.key]
	t.check_eq(scheduler.queued(), 2, "the edit re-used the entry instead of stacking a second one")
	t.check_eq(int(after["priority"]), ChunkScheduler.Priority.EDIT, "the chunk moved to the edit class")
	t.check(int(after["seq"]) > seq_before, "its queue position was reset (%d -> %d)" % [seq_before, int(after["seq"])])
	t.check(int(after["frame"]) > frame_before, "and the starvation clock restarted (%d -> %d)" % [frame_before, int(after["frame"])])
	t.check_eq(int(scheduler.stats()["classes"]["lod_coarsen"]), 0, "the coarsen queue no longer holds it")
	t.check_eq(int(scheduler.stats()["classes"]["edit"]), 1, "the edit queue does")
	t.check(scheduler.take_next() == a, "the highest class is served first")
	t.check_eq(scheduler.queued(), 1, "and only the untouched LOD entry is left")

	# Same class, refreshed: the FIFO position is kept and so is the wait it had - refreshing the wait
	# is what made the starvation guard unmeasurable (register IX19).
	scheduler.enqueue(c, ChunkScheduler.Priority.NEAR)
	var c_entry = scheduler._entries[c.key]
	var c_seq: int = int(c_entry["seq"])
	var c_frame: int = int(c_entry["frame"])
	scheduler.begin_frame(Time.get_ticks_msec() + 64)
	scheduler.enqueue(c, ChunkScheduler.Priority.NEAR)
	var c_after = scheduler._entries[c.key]
	t.check_eq(int(c_after["seq"]), c_seq, "a same-class refresh keeps its sequence number")
	t.check_eq(int(c_after["frame"]), c_frame,
		"and the frame it has been waiting since (%d -> %d)" % [c_frame, int(c_after["frame"])])
	t.check_eq(scheduler.stats()["queued"], 2, "one entry per chunk, still")
	scheduler.clear()
	t.check_eq(scheduler.queued(), 0, "clear() empties the queue")

	# What that costs: a low-class entry that is re-queued every frame has to accrue the same wait as
	# one that is left alone, or the starvation guard can never promote it (register IX19).
	var starved = chunks.chunks[keys[0]]
	var left_alone = chunks.chunks[keys[1]]
	var edit_chunk = chunks.chunks[keys[2]]
	var s2 = applier_of(gen).scheduler
	s2.clear()
	s2.boost_after_frames = 60
	s2.begin_frame(0)
	s2.enqueue(starved, ChunkScheduler.Priority.NAV)
	for f in 400:
		s2.begin_frame(f * 16)
		s2.enqueue(starved, ChunkScheduler.Priority.NAV)  # the refresh loop
	var starved_waited: int = int(s2._frame) - int(s2._entries[starved.key]["frame"])
	s2.enqueue(edit_chunk, ChunkScheduler.Priority.EDIT)
	var first_served = s2.take_next()
	var starved_won: bool = first_served == starved
	t.check_eq(starved_waited, 400, "401 frames of re-queuing still accrue 400 frames of wait (waited %d)" % starved_waited)
	t.check(starved_won,
		"so the 400-frame-old NAV chunk is promoted over a freshly queued EDIT unit (rank %d vs %d)" % [
			ChunkScheduler.Priority.NAV * 60 - starved_waited, 0])
	# A NAV entry that is *not* refreshed does accrue, and then beats the EDIT stream.
	var s3 = applier_of(gen).scheduler
	s3.clear()
	s3.begin_frame(0)
	s3.enqueue(left_alone, ChunkScheduler.Priority.NAV)
	for f in 400:
		s3.begin_frame(f * 16)
	s3.enqueue(edit_chunk, ChunkScheduler.Priority.EDIT)
	t.check_eq(s3.take_next(), left_alone, "left alone for 400 frames it outranks a fresh EDIT unit")
	print("X11-12 re-enqueue: seq kept %d, frame %d -> %d; 400 re-queued frames accrue waited=%d and the oldest NAV unit wins=%s" % [
		c_seq, c_frame, int(c_after["frame"]), starved_waited, str(starved_won)])

# =================================================================================================
# X11-13 - chunk_apply_budget_ms (8 ms) x one mesh commit
# =================================================================================================

## X11-13 - the 8 ms apply budget × one mesh commit.
##
## Binding: `apply_mesh_results()` checks the deadline **between** units, never inside one
## (chunk_applier.gd:467-475), so the documented contract is "worst frame <= budget + one unit"; the
## unit is one chunk's mesh commit, which the budget cannot split. On this small fixture a commit is
## well under 8 ms, so the same rebuild is run twice - once with a 1 ms budget (where the cap binds
## and every frame commits a single chunk) and once with 8 ms - and the unit cost measured in the
## first run is what bounds the worst frame of the second.
## Broken shape: a frame that commits a whole *burst* (the 208 ms @512 cells regression), i.e. a
## worst frame far above `budget + one commit`, or a rebuild that never slices at all.
func test_x11_13_apply_budget_vs_one_mesh_commit() -> void:
	var unit_ms: int = _single_commit_ms()
	t.check(unit_ms > 0, "one chunk's mesh commit measured at %d ms" % unit_ms)
	var tight := _budgeted_rebuild(1)
	t.check(tight["ok"], "budget 1 ms: settled in %d frames" % tight["frames"])
	t.check(tight["frames"] >= 4, "budget 1 ms: the rebuild was sliced over %d frames" % tight["frames"])
	var loose := _budgeted_rebuild(8)
	t.check(loose["ok"], "budget 8 ms: settled in %d frames" % loose["frames"])
	t.check(loose["frames"] >= 1, "budget 8 ms: %d frames" % loose["frames"])
	t.check(loose["chunks"] == 64 and loose["dirty"] == 0,
		"every one of the %d chunks was applied (dirty %d)" % [loose["chunks"], loose["dirty"]])
	var budget: float = 8.0
	t.check(float(loose["worst_ms"]) <= budget + float(unit_ms) + 8.0,
		"worst frame %d ms within budget %.0f + one commit (%d ms) + 8 ms slack" % [loose["worst_ms"], budget, unit_ms])
	print("X11-13 64 chunks, one commit <= %d ms: budget 1 ms -> %d frames; budget 8 ms -> %d frames, worst %d ms committing %d" % [
		unit_ms, tight["frames"], loose["frames"], loose["worst_ms"], loose["worst_applied"]])

## Cost of one chunk's mesh commit, measured on a fixture with exactly one chunk: the frame in
## which the single chunk is applied does nothing else, so its wall time is the unit the budget
## cannot split.
func _single_commit_ms() -> int:
	var gen := _async(64, 64.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 64)
	var hill := _noise_field(9.0, 40.0, Vector3.ZERO, 3.0, 3)
	gen.add_child(hill)
	spawn(gen)
	gen.rebuild_now()
	t.check_eq(gen.get_chunk_manager().chunks.size(), 1, "the unit fixture has one chunk")
	hill.profile_height = 12.0
	var unit := 0
	var deadline := Time.get_ticks_msec() + 30000
	while Time.get_ticks_msec() < deadline:
		var before: int = int(gen.get_diagnostics()["counters"].get("chunks_applied", 0))
		var t0 := Time.get_ticks_usec()
		step(gen)
		var dt := int(ceil(float(Time.get_ticks_usec() - t0) / 1000.0))
		var after: int = int(gen.get_diagnostics()["counters"].get("chunks_applied", 0))
		if after > before:
			unit = maxi(unit, maxi(dt, 1))
		if not gen.is_rebuilding():
			break
		OS.delay_usec(200)
	return unit

## One budgeted rebuild of the same fixture, with the per-frame commit counts measured.
func _budgeted_rebuild(budget_ms: int) -> Dictionary:
	var gen := _async(256, 400.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32
		g.chunk_apply_budget_ms = budget_ms)
	gen.add_child(_noise_field(15.0, 120.0, Vector3(-30, 0, 0), 4.0, 3))
	gen.add_child(_noise_field(7.0, 100.0, Vector3(40, 0, 20), 2.0, 17))
	spawn(gen)
	gen.rebuild_now()
	gen.add_child(_noise_field(11.0, 110.0, Vector3(10, 0, -30), 3.0, 29))
	var frames := 0
	var worst_ms := 0
	var worst_applied := 0
	var single_frames := 0
	var single_max_ms := 0
	var deadline := Time.get_ticks_msec() + 30000
	while Time.get_ticks_msec() < deadline:
		var before: int = int(gen.get_diagnostics()["counters"].get("chunks_applied", 0))
		var t0 := Time.get_ticks_usec()
		step(gen)
		var dt := int(ceil(float(Time.get_ticks_usec() - t0) / 1000.0))
		frames += 1
		var after: int = int(gen.get_diagnostics()["counters"].get("chunks_applied", 0))
		var delta: int = after - before
		if delta > 0:
			if dt > worst_ms:
				worst_ms = dt
				worst_applied = delta
			if delta == 1:
				single_frames += 1
				single_max_ms = maxi(single_max_ms, dt)
		if not gen.is_rebuilding():
			break
		OS.delay_usec(200)
	return {"ok": not gen.is_rebuilding(), "frames": frames, "worst_ms": worst_ms,
		"worst_applied": worst_applied, "single_frames": single_frames, "single_max_ms": single_max_ms,
		"chunks": gen.get_chunk_manager().chunks.size(), "dirty": int(gen.get_diagnostics()["dirty_chunks"])}

# =================================================================================================
# X11-14 - a rebuild requested while a rebuild is running (coalescing) x rebuild_id x the map
# =================================================================================================

## X11-14 - three edits while a rebuild is running: coalescing × `rebuild_id` × the final map.
##
## Binding: `request()` only sets `requested = true` (and a due time), and `process()` starts a
## rebuild only when `requested and task_id < 0 and job.is_empty()` - so every edit that lands while
## a compose is in flight collapses into **one** follow-up rebuild, whose `rebuild_id` is
## `start()`'s single increment and whose plan sees the last edit.
## Broken shape: one rebuild (and one id) per request - three edits cost four composes - or a
## coalesced rebuild that composes a stale plan (the middle edit wins, or the first one).
func test_x11_14_rebuild_requested_while_a_rebuild_is_running() -> void:
	var gen := _async(128, 128.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32)
	var f := _noise_field(6.0, 40.0, Vector3.ZERO, 0.0, 3)
	f.relief_layers = []
	f.domain_falloff = null
	gen.add_child(f)
	spawn(gen)
	gen.rebuild_now()
	var id_after_first: int = gen.get_rebuild_id()
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "the fixture starts at 6 m", 0.0001)

	# First edit: starts a compose, which is left unpolled.
	f.profile_height = 8.0
	step(gen)
	t.check(rebuild_of(gen).task_id >= 0 or not rebuild_of(gen).job.is_empty(), "the first edit dispatched a compose")
	t.check_eq(gen.get_rebuild_id(), id_after_first + 1, "one rebuild id for the first edit")
	# Three more edits while it runs: all of them coalesce.
	f.profile_height = 10.0
	f.profile_height = 11.0
	f.profile_height = 12.0
	t.check(rebuild_of(gen).requested, "the edits queued exactly one pending rebuild")
	t.check_eq(gen.get_rebuild_id(), id_after_first + 1, "and did not open a rebuild while one was running")

	var pump := _settle(gen)
	t.check(pump["ok"], "the generator settled (%d frames, %d ms)" % [pump["frames"], pump["elapsed_ms"]])
	t.check_eq(gen.get_rebuild_id(), id_after_first + 2,
		"four edits cost two rebuilds: the in-flight one and one coalesced (%d -> %d)" % [id_after_first, gen.get_rebuild_id()])
	t.check_almost_eq(h_at(gen, 0, 0), 12.0, "the coalesced rebuild composed the last edit", 0.0001)
	t.check_eq(int(gen.get_diagnostics()["counters"].get("compose_reused", 0)), 0, "and it really composed")
	var dirty: int = gen.get_diagnostics()["dirty_chunks"]
	t.check_eq(dirty, 0, "every chunk caught up (dirty %d)" % dirty)
	print("X11-14 4 edits, 1 in-flight compose: rebuild id %d -> %d, final height %.1f m" % [
		id_after_first, gen.get_rebuild_id(), h_at(gen, 0, 0)])

# =================================================================================================
# X11-15 - force_rebuild x teardown mid-compose
# =================================================================================================

## X11-15 - `force_rebuild()` × teardown in the middle of a compose.
##
## Binding: `force_rebuild()` **replaces** `_eval_cache` instead of clearing it, because an
## in-flight worker may still be reading the old dictionary as its `previous_cache`, and bumps
## `_paint_epoch` so that job's result is dropped rather than published (terrain_generator.gd:875-887).
## Teardown between the force and the recompose then has to leave no hang and no half-published map:
## the dropped job's result is unreachable and the second task is abandoned by `_exit_tree()`.
## Broken shape: `_eval_cache.clear()` (the worker's dictionary empties under it), the stale job
## published after the epoch bump, or `_exit_tree` blocking for the whole recompose.
func test_x11_15_force_rebuild_vs_teardown_mid_compose() -> void:
	var gen := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 4
		g.chunk_size = 64)
	var hill := _noise_field(17.0, 40.0, Vector3(-8, 0, 0), 5.0, 3)
	gen.add_child(hill)
	gen.add_child(_noise_field(9.0, 30.0, Vector3(10, 0, 6), 2.5, 11))
	spawn(gen)
	gen.rebuild_now()
	var published = gen.get_final_map()
	var published_hash: int = hash(published.data)
	var old_cache: Dictionary = gen.get_eval_cache()
	var cache_entries: int = old_cache.size()
	t.check(cache_entries > 0, "the first compose cached %d field map(s)" % cache_entries)

	var epoch_at_build := _dispatch_one_frame(gen, func() -> void:
		hill.profile_height = 19.0)
	t.check(epoch_at_build >= 0, "a compose is in flight")
	gen.force_rebuild()
	t.check_eq(old_cache.size(), cache_entries,
		"force_rebuild() did not clear the dictionary the in-flight job is reading")
	t.check(gen.get_eval_cache() != old_cache, "it replaced it with a fresh one")
	t.check_eq(gen.get_eval_cache().size(), 0, "which is empty")
	t.check_eq(gen.get_paint_epoch(), epoch_at_build + 1, "and it moved the paint epoch, so the stale job drops")
	t.check(rebuild_of(gen).layout_dirty, "the layout is dirty for the recompose")

	# Pump once: the stale job is polled and dropped, a new compose is dispatched.
	step(gen)
	t.check(gen.get_final_map() == published, "the stale compose published nothing")
	t.check(rebuild_of(gen).task_id >= 0 or not rebuild_of(gen).job.is_empty(), "the forced recompose is in flight")

	# Teardown right there.
	var t0 := Time.get_ticks_msec()
	tree.root.remove_child(gen)
	var elapsed := Time.get_ticks_msec() - t0
	t.check(elapsed < TerrainGenerator.TEARDOWN_WAIT_MS + 500, "teardown returned in %d ms (no hang)" % elapsed)
	t.check_eq(hash(gen.get_final_map().data), published_hash, "no half-published map reached the terrain")
	t.check_eq(rebuild_of(gen).task_id, -1, "the forced compose was abandoned")
	t.check(not applier_of(gen).has_worker_work(), "and no worker task is alive")
	gen.queue_free()
	print("X11-15 force_rebuild + teardown mid-compose: %d ms, cached %d maps replaced (not cleared), map intact" % [
		elapsed, cache_entries])

# =================================================================================================
# X11-16 - a generator removed and re-added x revive x scheduler / LOD x the API registry
# =================================================================================================

## X11-16 - a generator removed from the tree and re-added × `revive()` × the chunk scheduler / LOD
## controller × API registry membership.
##
## Binding: leaving the tree runs `_exit_tree()`, which detaches the applier (`shutdown()` nulls the
## scheduler and the LOD controller) and unregisters from `TerrainyAPI`; `_ready()` never runs a
## second time, so re-entry is handled by `NOTIFICATION_ENTER_TREE`, which calls
## `_applier.revive()` and `TerrainyAPI.register(self)` (terrain_generator.gd:609-621). Without the
## revive, the next dispatch enqueues into a `null` scheduler and the terrain freezes for the rest
## of the session; without the register, the API cannot see a terrain that is on screen.
## Broken shape: a re-added generator that composes but never builds a mesh (dead scheduler), or one
## that is missing from `TerrainyAPI.get_terrains()`.
func test_x11_16_remove_and_re_add_vs_revive_and_registry() -> void:
	var gen := _async(64, 64.0)
	var f := _whole(4.0)
	gen.add_child(f)
	spawn(gen)
	gen.rebuild_now()
	t.check(TerrainyAPI.get_terrains().has(gen), "the generator registered itself on _ready")
	var mesh_before = gen.get_chunk_manager().chunks.values()[0].mesh_instance.mesh
	t.check(mesh_before != null, "and built a mesh")

	tree.root.remove_child(gen)
	t.check(not TerrainyAPI.get_terrains().has(gen), "leaving the tree unregistered it")
	t.check(applier_of(gen).is_detached(), "and detached the applier")
	t.check(applier_of(gen).scheduler == null, "the scheduler is gone")
	t.check(applier_of(gen).lod == null, "the LOD controller is gone")

	tree.root.add_child(gen)
	t.check(applier_of(gen).is_detached() == false, "re-entry revived the applier")
	t.check(applier_of(gen).scheduler != null, "a scheduler exists again")
	t.check(applier_of(gen).lod != null, "and an LOD controller")
	t.check(TerrainyAPI.get_terrains().has(gen), "the API registry has it back")

	f.profile_height = 9.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 9.0, "the revived generator rebuilds (4 m -> 9 m)", 0.0001)
	var rebuilt := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.mesh != null:
			rebuilt += 1
	t.check_eq(rebuilt, gen.get_chunk_manager().chunks.size(), "every chunk has a mesh after the revive")
	t.check_eq(gen.get_diagnostics()["dirty_chunks"], 0, "nothing was left queued")
	print("X11-16 remove/re-add: detached=%s -> %s, registry back=%s, revived height %.1f m" % [
		"true", str(applier_of(gen).is_detached()), str(TerrainyAPI.get_terrains().has(gen)), h_at(gen, 0, 0)])

# =================================================================================================
# X11-17 - the same parity at cell 1.0, where the band bug hides
# =================================================================================================

## X11-17 - the falsification control for X11-02: the same scene at a cell of 1.0 m.
##
## Binding: a band that seeds `origin + row0 * cell` once and then accumulates `cell` per row is
## *equal* to the per-row product `origin + row * cell` whenever the cell is a power of two and the
## origin is an integer (1.0 m over 128 m: every value is exactly representable), and differs on
## most rows at 0.3 m. So parity at 1.0 m can never expose the bug - only 0.3 m can.
## Broken shape: a test (or a fix) that only checks 1.0 m and concludes "bands are safe".
func test_x11_17_cell_1_0_hides_the_band_accumulation() -> void:
	var exact := TerrainGrid.new(128, 128.0)
	var inexact := TerrainGrid.new(256, 76.8)
	t.check_almost_eq(exact.cell, 1.0, "cell is exactly 1.0 m", 0.0000001)
	var exact_mismatch := _accumulation_mismatch(exact)
	var inexact_mismatch := _accumulation_mismatch(inexact)
	t.check_eq(int(exact_mismatch["rows"]), 0,
		"at 1.0 m the accumulator equals the product on every row (0 of %d)" % exact_mismatch["count"])
	t.check(int(inexact_mismatch["rows"]) > int(inexact_mismatch["count"]) / 2,
		"at 0.3 m it differs on %d of %d rows" % [int(inexact_mismatch["rows"]), int(inexact_mismatch["count"])])

	# And the compose itself: identical at 1.0 m for 1 / 8 bands (as it must be), which is exactly
	# why the 0.3 m row is the one with teeth.
	var maps := {}
	for threads in [1, 8]:
		var gen := _async(128, 128.0, func(g: TerrainGenerator) -> void:
			g.max_worker_threads = threads
			g.chunk_size = 32)
		gen.add_child(_noise_field(16.0, 40.0, Vector3(-8, 0, 0), 5.0, 3))
		gen.add_child(_noise_field(8.0, 30.0, Vector3(9, 0, 6), 2.5, 11))
		spawn(gen)
		gen.rebuild_now()
		maps[threads] = gen.get_final_map().data
	var d := _diff(maps[1], maps[8])
	t.check_eq(d["count"], 0, "cell 1.0: 1 vs 8 bands bit-identical (%d samples)" % d["sa"])
	t.check_eq(int(exact_mismatch["rows"]) == 0 and d["count"] == 0, true,
		"a 1.0 m parity row passes for a broken and a correct implementation alike - it proves nothing")
	print("X11-17 accumulation mismatch: cell 1.0 -> %d rows, cell 0.3 -> %d of %d rows; parity diffs %d" % [
		int(exact_mismatch["rows"]), int(inexact_mismatch["rows"]), int(inexact_mismatch["count"]), d["count"]])

## Rows where "seed at row 0, add `cell` per row" differs from `grid.world_z(row)`, plus the row count.
func _accumulation_mismatch(grid) -> Dictionary:
	var rows: int = grid.samples
	var seed: float = grid.world_z(0)
	var differing := 0
	for y in rows:
		var accumulated := seed
		for _k in y:
			accumulated += grid.cell
		if accumulated != grid.world_z(y):
			differing += 1
	return {"rows": differing, "count": rows}

# =================================================================================================
# X11-18 - MAX_NAV_IN_FLIGHT x has_nav_work x cancel_navigation_work
# =================================================================================================

## X11-18 - `MAX_NAV_IN_FLIGHT` × `has_nav_work()` × `cancel_navigation_work()`.
##
## Binding: `bake_navigation_step()` claims a tile before it queues it and stops once
## `MAX_NAV_IN_FLIGHT` bakes are in flight (chunk_applier.gd:1019-1042), re-arming itself when it
## truncated. `cancel_navigation_work()` cannot stop the pool group, so it does the bookkeeping
## instead: it zeroes `nav_in_flight` and re-marks every chunk it claimed as `nav_dirty`
## (chunk_applier.gd:1185-1210) - otherwise those chunks stay `nav_baking` forever, `has_nav_work()`
## never returns false and the cap never frees a slot again.
## Broken shape: a cap that is never reached (16 dirty tiles / 16 threads all dispatched at once), a
## cap that admits only half of what it names (every job counted twice: `nav_in_flight` is
## incremented per claim *and* `jobs.size()` is the same work), or a cancel that leaves chunks
## claimed (`has_nav_work()` still true, and the next step cannot claim anything because the count
## never drops).
func test_x11_18_max_nav_in_flight_vs_cancel_navigation_work() -> void:
	var gen := _async(64, 64.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 16
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1)
	gen.add_child(_noise_field(5.0, 40.0, Vector3.ZERO, 2.0, 3))
	spawn(gen)
	gen.rebuild_now()
	var chunks = gen.get_chunk_manager()
	t.check_eq(chunks.chunks.size(), 16, "64 cells / 16 = a 4x4 chunk grid")
	var applier = applier_of(gen)
	t.check_eq(int(ChunkApplier.MAX_NAV_IN_FLIGHT), 6, "the documented cap is six bakes")
	applier.mark_all_nav_dirty()
	var dirty_before := 0
	for chunk in chunks.chunks.values():
		if chunk.nav_dirty:
			dirty_before += 1
	t.check_eq(dirty_before, 16, "all sixteen 1-chunk tiles are dirty")
	applier.bake_navigation_step(false)
	var claimed: int = applier.nav_in_flight
	t.check(claimed >= 1 and claimed < dirty_before,
		"the cap bound: %d of %d tiles were claimed" % [claimed, dirty_before])
	t.check_eq(claimed, int(ChunkApplier.MAX_NAV_IN_FLIGHT),
		"and it bound at the documented cap of %d, not at half of it" % int(ChunkApplier.MAX_NAV_IN_FLIGHT))
	t.check(applier.has_nav_work(), "has_nav_work() reports the batch")
	t.check(applier.pipeline.has_nav_work(), "and the pipeline owns a geometry group")
	var baking := 0
	for chunk in chunks.chunks.values():
		if chunk.nav_baking:
			baking += 1
	t.check_eq(baking, claimed, "exactly the claimed tiles are marked baking (%d)" % baking)
	t.check(applier.nav_due_msec > 0, "the truncated remainder re-armed the queue")
	var dirty_after_claim := 0
	for chunk in chunks.chunks.values():
		if chunk.nav_dirty:
			dirty_after_claim += 1
	t.check_eq(dirty_after_claim, dirty_before - claimed,
		"the %d chunks the cap left out are still dirty (%d)" % [dirty_before - claimed, dirty_after_claim])

	# Cancelling releases the claim, or the rest and the claimed tiles both stay blocked.
	applier.cancel_navigation_work()
	t.check_eq(applier.nav_in_flight, 0, "cancel zeroed the in-flight count")
	t.check(not applier.pipeline.has_nav_work(), "and dropped the group")
	t.check(not applier.has_nav_work(), "has_nav_work() is false again")
	var still_baking := 0
	var redirtied := 0
	for chunk in chunks.chunks.values():
		if chunk.nav_baking:
			still_baking += 1
		if chunk.nav_dirty:
			redirtied += 1
	t.check_eq(still_baking, 0, "no chunk is left marked baking")
	t.check_eq(redirtied, dirty_before, "every chunk is dirty again, including the %d the batch had claimed" % claimed)
	# And the slot is usable: the next step claims a fresh batch.
	applier.bake_navigation_step(false)
	t.check_eq(applier.nav_in_flight, claimed, "the released slots can be claimed again (cap not latched)")
	applier.cancel_navigation_work()
	t.check_eq(applier.nav_in_flight, 0, "and cancelled cleanly a second time")
	# The cap still caps: a full batch is not stacked with another one just because it fits the
	# counter once - the step waits for a slot instead (the re-arm is its queue).
	applier.mark_all_nav_dirty()
	applier.bake_navigation_step(false)
	var full_batch: int = applier.nav_in_flight
	applier.bake_navigation_step(false)
	var stacked: int = applier.nav_in_flight
	t.check_eq(full_batch, int(ChunkApplier.MAX_NAV_IN_FLIGHT), "a full batch fills the cap exactly")
	t.check_eq(stacked, full_batch, "and a second step does not stack another batch on top of it")
	t.check(applier.nav_due_msec > 0, "it re-arms instead (%d)" % applier.nav_due_msec)
	applier.cancel_navigation_work()
	print("X11-18 cap %d of %d tiles: claimed %d, left dirty %d; after cancel baking %d, dirty %d, re-claim %d, stacked %d" % [
		ChunkApplier.MAX_NAV_IN_FLIGHT, dirty_before, claimed, dirty_after_claim, still_baking, redirtied,
		claimed, stacked])

# =================================================================================================
# X11-19 - two generators in one scene x registry x find_camera x diagnostics isolation
# =================================================================================================

## X11-19 - two generators in one scene × the API registry × `find_camera()` × diagnostics
## isolation.
##
## Binding: `TerrainyAPI` is a static registry keyed by the generator instance (`register()` on
## `_ready`, `unregister()` on `_exit_tree`) and every query takes the terrain explicitly, so two
## terrains coexist; `find_camera()` resolves the *viewport's* camera, i.e. the same object for both;
## and each generator owns its `Diagnostics`, so one rebuild must not touch the other's counters.
## Broken shape: a registry that keeps only the last generator (or one entry per scene), a
## `find_camera()` bound to a generator-owned camera, or diagnostics shared through a singleton
## (B's report showing A's phases and rebuild id).
func test_x11_19_two_generators_registry_camera_and_diagnostics() -> void:
	var gen_a := _async(64, 64.0)
	gen_a.position = Vector3(5000, 0, 0)
	var field_a := _whole(4.0)
	gen_a.add_child(field_a)
	var gen_b := _async(64, 64.0)
	gen_b.position = Vector3(6000, 0, 0)
	gen_b.add_child(_whole(7.0))
	spawn(gen_a)
	spawn(gen_b)
	gen_a.rebuild_now()
	gen_b.rebuild_now()
	var camera := Camera3D.new()
	camera.name = "ProbeCamera"
	camera.position = Vector3(0, 50, 0)
	tree.root.add_child(camera)
	camera.current = true

	# The registry is a global static and, inside this suite, every earlier case file's generator is
	# still alive until the frame that runs the whole suite ends (999 entries at this point in a full
	# run). Scope it to these two for the query assertions, then put it back.
	var saved_registry: Array = TerrainyAPI._terrains.duplicate()
	TerrainyAPI._terrains = []
	TerrainyAPI.register(gen_a)
	TerrainyAPI.register(gen_b)
	var terrains: Array = TerrainyAPI.get_terrains()
	t.check_eq(terrains.size(), 2, "exactly one registry entry per generator, not one per scene")
	t.check(terrains.has(gen_a), "the registry holds the first generator")
	t.check(terrains.has(gen_b), "and the second one")
	t.check(TerrainyAPI.find_terrain_at(Vector3(5000, 0, 0)) == gen_a, "find_terrain_at resolves terrain A at its own centre")
	t.check(TerrainyAPI.find_terrain_at(Vector3(6000, 0, 0)) == gen_b, "and terrain B a kilometre away")
	t.check(TerrainyAPI.find_terrain_at(Vector3(9000, 0, 0)) == null, "and nothing beyond both")
	t.check(TerrainyAPI.find_terrain_at(Vector3(4990, 0, 0)) == gen_a, "a point inside A that B does not cover")
	t.check_almost_eq(TerrainyAPI.get_height_at(gen_a, Vector3(5000, 0, 0)), 4.0, "A queries A's heights", 0.0001)
	t.check_almost_eq(TerrainyAPI.get_height_at(gen_b, Vector3(6000, 0, 0)), 7.0, "B queries B's", 0.0001)
	TerrainyAPI._terrains = saved_registry
	t.check_eq(TerrainyAPI.get_terrains().size(), saved_registry.size(), "the registry was restored")

	t.check(gen_a.find_camera() == camera, "find_camera() resolves the viewport camera")
	t.check(gen_b.find_camera() == camera, "for both generators - it is the viewport's, not the node's")

	# Diagnostics isolation: A rebuilds, B's report must not move.
	var b_before: Dictionary = TerrainyAPI.get_diagnostics(gen_b)
	var b_counters: Dictionary = b_before["counters"].duplicate()
	var b_counters_copy := b_counters.duplicate()
	var b_id: int = int(b_before["rebuild_id"])
	var a_id_before: int = gen_a.get_rebuild_id()
	field_a.profile_height = 11.0
	gen_a.rebuild_now()
	t.check_eq(gen_a.get_rebuild_id(), a_id_before + 1, "A rebuilt once")
	t.check_eq(gen_a.get_rebuild_id() != gen_b.get_rebuild_id(), true,
		"A's id (%d) and B's (%d) are separate" % [gen_a.get_rebuild_id(), gen_b.get_rebuild_id()])
	var b_after: Dictionary = TerrainyAPI.get_diagnostics(gen_b)
	t.check_eq(int(b_after["rebuild_id"]), b_id, "B's rebuild id did not move")
	t.check_eq(b_after["counters"], b_counters_copy, "B's counters did not move either")
	t.check_almost_eq(TerrainyAPI.get_height_at(gen_a, Vector3(5000, 0, 0)), 11.0, "A publishes its edit", 0.0001)
	t.check_almost_eq(TerrainyAPI.get_height_at(gen_b, Vector3(6000, 0, 0)), 7.0, "B keeps its own", 0.0001)
	var a_diag: Dictionary = TerrainyAPI.get_diagnostics(gen_a)
	t.check_eq(int(a_diag["rebuild_id"]), gen_a.get_rebuild_id(), "the facade answers with A's own report")
	t.check_eq(int(a_diag["counters"].get("units", 0)) > 0, true, "and A's own unit count")
	t.check_eq(int(b_after["counters"].get("compose_reused", 0)), 0, "B never composed twice")
	print("X11-19 two generators: registry scoped to %d entries, A id %d / B id %d, counters isolated" % [
		terrains.size(), gen_a.get_rebuild_id(), gen_b.get_rebuild_id()])

# =================================================================================================
# X11-20 - the binding cap: 1 vs 8 compose threads and MAX_NAV_IN_FLIGHT, one session
# =================================================================================================

## X11-20 - binding-cap row: the thread budget **and** the nav queue cap both bind, measured on a
## small terrain (<= 256 cells), in one session.
##
## Binding: `compose_worker_threads()` is `clampi(cores / 2, 1, effective_worker_threads())`, so
## `max_worker_threads = 1` forces one band and 8 forces eight; `MAX_NAV_IN_FLIGHT` cuts a 16-tile
## batch to six. Both numbers are read from the objects that decide them, and the composed maps
## must be identical either way - a cost knob may never change a height.
## Broken shape: a band count that does not follow the budget (the cap is then not binding and the
## row proves nothing), a map that differs between 1 and 8 bands, or a nav batch that dispatches
## past its cap.
func test_x11_20_binding_cap_threads_and_nav_in_flight() -> void:
	var one := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 1
		g.chunk_size = 64)
	one.add_child(_noise_field(18.0, 40.0, Vector3(-8, 0, 0), 5.0, 3))
	spawn(one)
	one.rebuild_now()
	var eight := _async(256, 76.8, func(g: TerrainGenerator) -> void:
		g.max_worker_threads = 8
		g.chunk_size = 64
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.navigation_tile_chunks = 1)
	eight.add_child(_noise_field(18.0, 40.0, Vector3(-8, 0, 0), 5.0, 3))
	spawn(eight)
	eight.rebuild_now()

	t.check_eq(one.compose_worker_threads(), 1, "max_worker_threads 1 -> one band")
	t.check_eq(eight.compose_worker_threads(), 8, "max_worker_threads 8 -> eight bands")
	var rows: int = one.get_grid().samples
	var bands_one := BandTask.band_count(rows, one.compose_worker_threads(), BandTask.MIN_ROWS_PER_BAND)
	var bands_eight := BandTask.band_count(rows, eight.compose_worker_threads(), BandTask.MIN_ROWS_PER_BAND)
	t.check_eq(bands_one, 1, "%d rows on one thread = one band" % rows)
	t.check_eq(bands_eight, 8, "%d rows on eight threads = eight bands" % rows)
	t.check(bands_eight > bands_one + 1, "the thread cap binds (%d vs %d bands)" % [bands_one, bands_eight])
	var d := _diff(one.get_final_map().data, eight.get_final_map().data)
	t.check_eq(d["count"], 0, "the two caps composed bit-identical maps (%d samples)" % d["sa"])

	# The second cap, on the same 256-cell session: 16 tiles -> the batch stops at the constant
	# itself (register IX18 fixed the double count), which is what proves the cap binds.
	var chunks = eight.get_chunk_manager()
	for chunk in chunks.chunks.values():
		chunk.nav_dirty = true
		chunks.nav_tile_for(chunk, eight.get_grid())
	var tiles: int = chunks.nav_tiles.size()
	t.check_eq(tiles, 16, "sixteen 1-chunk tiles are dirty")
	applier_of(eight).bake_navigation_step(false)
	var claimed: int = applier_of(eight).nav_in_flight
	t.check(claimed >= 1 and claimed < tiles,
		"MAX_NAV_IN_FLIGHT binds: %d of %d tiles claimed" % [claimed, tiles])
	t.check_eq(claimed, int(ChunkApplier.MAX_NAV_IN_FLIGHT),
		"at exactly the documented %d bakes (register IX18)" % int(ChunkApplier.MAX_NAV_IN_FLIGHT))
	applier_of(eight).cancel_navigation_work()
	t.check_eq(applier_of(eight).nav_in_flight, 0, "released again")
	print("X11-20 caps bind: bands %d vs %d on %d rows, map diffs %d; nav %d of %d tiles claimed (cap %d)" % [
		bands_one, bands_eight, rows, d["count"], claimed, tiles, ChunkApplier.MAX_NAV_IN_FLIGHT])
