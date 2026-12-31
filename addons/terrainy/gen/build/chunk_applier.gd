extends RefCounted

## Stage 7 application: turns a finished composition into chunk meshes, collision, navigation
## regions, scatter placement and LOD, spread across frames by `chunk_apply_budget_ms`.
##
## Extracted from TerrainGenerator. It owns the worker pipeline and the per-chunk work state;
## the host owns the composition (maps, holes), the material and the scene nodes. Every apply
## step checks the frame budget between results, never inside one, which is what makes the
## "generation never blocks the frame" contract hold.
##
## The host is duck-typed (a TerrainGenerator) and must provide:
##
##   properties: chunk_resolution, chunk_apply_budget_ms, use_multithreading, max_worker_threads,
##               collision_quality, collision_triangle_budget, collision_layer, collision_mask,
##               collision_range, navigation_enabled, navigation_mesh_template,
##               navigation_triangle_budget, navigation_debounce_ms, cast_shadows, enable_lod,
##               lod_distances, lod_auto, lod_pixel_error, lod_levels
##   methods:    get_grid(), get_final_map(), get_final_image(), get_hole_map(),
##               get_navigation_hole_map(), get_chunk_manager(),
##               current_material(), find_camera(), on_chunks_applied(),
##               effective_worker_threads()
##
## It emits:
##
##   region_updated(aabb)            the host re-emits its terrain_region_updated and the API
##   navigation_baked(mesh, key)     the host re-emits navigation_mesh_baked
##   all_applied                     no mesh work is pending; the host refreshes the material

const ChunkPipeline = preload("res://addons/terrainy/gen/build/chunk_pipeline.gd")
const ChunkJobs = preload("res://addons/terrainy/gen/build/chunk_jobs.gd")
const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")
const MeshGen = preload("res://addons/terrainy/gen/build/mesh_generator.gd")
const NavigationBuilder = preload("res://addons/terrainy/gen/build/navigation_builder.gd")
const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")
const SeamBuilder = preload("res://addons/terrainy/gen/build/seam_builder.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")
const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")

signal region_updated(aabb: AABB)
signal navigation_baked(mesh: NavigationMesh, key: Vector2i)
signal all_applied

var host = null
var pipeline = null
## Frame-budget accountant and the chunk work queue (design §10.3).
var scheduler = null
## Distance LOD, hysteresis and the skirt edge mask (design §10.4).
var lod = null
var diagnostics = null
var collision_refresh_pending: bool = false
## Chunk keys still waiting for a collision rebuild after [method refresh_all_collision] queued
## them; [method step_collision_refresh] drains a budgeted slice per frame (DESIGN.md §6.3).
var _collision_refresh_queue: Array = []
## Holed chunks whose triangle collider waits for edits to settle: key -> true. Each keeps its
## previous collider until [member _deferred_collision_due_msec], which every new deferral moves
## out (see [method hole_collision_settle_ms]).
var _deferred_collision: Dictionary = {}
var _deferred_collision_due_msec: int = 0
var scatter_dirty_all: bool = false
var nav_due_msec: int = 0
var nav_in_flight: int = 0
## Dispatch timestamp per chunk key, so a bake can be timed from dispatch to callback.
var _nav_bake_start: Dictionary = {}
var scatter_queue: Array = []
## Rebuild id the queued mesh jobs belong to, set by [method dispatch].
var _rebuild_id: int = -1

## Last camera position the LOD pass ran at. Exposed because tools and tests force a re-evaluation
## by setting it to [constant Vector3.INF]. Setting it re-arms the whole LOD clock (camera, level
## cooldown, cached chunk size), not only the position.
var _lod_camera: Vector3:
	get:
		return lod._camera_pos if lod != null else Vector3.INF
	set(value):
		if lod != null:
			lod.invalidate()
			lod._camera_pos = value

## Start of the current budgeted apply window (monotonic usec) and whether it was budgeted at all.
## [method can_spend_tail] is answered against these, which is what lets the host push the
## `all_applied` tail (material refresh + rebuild report) to the next frame when this one is spent
## (DESIGN.md §7.4).
var _budget_start_usec: int = 0
var _budgeted_window: bool = false
## Set by [method shutdown]: the host is being torn down, so nothing may touch it any more.
var _detached: bool = false
## Set when the `all_applied` tail could not fit in the applying frame; the host drains it on the
## next frame (DESIGN.md §7.4).
var _tail_deferred: bool = false
## Rolling estimate of what one `all_applied` tail costs in milliseconds (material refresh +
## rebuild report), used by [method can_spend_tail].
var _tail_estimate_ms: float = 2.0

func _init(p_host) -> void:
	host = p_host
	pipeline = ChunkPipeline.new()
	scheduler = ChunkScheduler.new()
	lod = LodController.new(host)

# --- Frame step -----------------------------------------------------------------------------

## One main-thread step. The budget (`chunk_apply_budget_ms`) is a *deadline* for every stage in
## it, not a per-stage allowance (design D7.1): each stage charges [member scheduler] before it
## starts another unit, so a stage that ran long leaves the next one no time instead of starting
## with a fresh allowance and blowing the frame.
func process(now_msec: int) -> void:
	if scheduler == null or host == null:
		return
	var start_us := Time.get_ticks_usec()
	scheduler.budget_ms = float(host.chunk_apply_budget_ms)
	scheduler.begin_frame(now_msec)
	# Work another stage of this frame already did (the compose commit) is spent before the first
	# unit here, so the apply window is what is *left* of the frame rather than a fresh budget.
	if _frame_charge_ms > 0.0:
		scheduler.spend(_frame_charge_ms)
		_frame_charge_ms = 0.0
	pipeline.poll()
	var t := Time.get_ticks_usec()
	if pipeline.has_mesh_results():
		apply_mesh_results(true)
	if pipeline.has_collision_results():
		apply_collision_results(true)
	_release_deferred_collision(now_msec)
	if collision_refresh_pending and not has_mesh_work():
		step_collision_refresh(true)
	if host.collision_range > 0.0:
		update_collision_range()
	# Also at `navigation_range == 0`: the pass has to *see* a radius arrive, and going from a limited
	# range to 0 ("no limit") is a grow the bake queue has to be armed for (register IX05). At 0 it
	# returns after one float compare, and `release_out_of_range_navigation()` has nothing to do.
	if host.navigation_enabled:
		update_navigation_range()
	if not scatter_queue.is_empty() or scatter_dirty_all:
		process_scatter_queue()
	# LOD, residency and the queue drain run last, on whatever budget the apply stages left.
	if host.get_final_map() != null and (host.enable_lod or host.view_distance > 0.0):
		lod_step(now_msec)
	# The LOD pass is an O(chunks x neighbours) GDScript evaluation - 10.9 ms mean and 35.0 ms at worst
	# at 2048 cells (RESULTS.md §6) - and it runs before the queue drain. It charged nothing, so a
	# frame could spend it *plus* a fresh 8 ms apply window. Charging it is the same rule every other
	# stage follows (design D7.1 rule 2): what a stage used is gone for the next one.
	scheduler.spend(float(Time.get_ticks_usec() - t) / 1000.0)
	# The queue must drain even when there is no camera (headless tools, bakes, the first frames of
	# a scene before a viewport camera exists): a queued chunk that nobody dispatches keeps the
	# terrain "rebuilding" forever.
	_drain_queue(true)
	if host.navigation_enabled and nav_due_msec > 0 and now_msec >= nav_due_msec and not host.is_rebuilding_meshes():
		bake_navigation_step()
	if host.navigation_enabled:
		apply_navigation_results(true)
	if scheduler.budget_ms > 0.0 and scheduler.spent_ms() > scheduler.budget_ms:
		scheduler.note_overrun(true)
	host.note_frame_work_us(Time.get_ticks_usec() - start_us)

## Work another stage of this same frame already did (the compose commit, for example), in ms.
## Charged inside [method process] right after the frame's accountant is opened, so the job assembly
## that follows cannot spend a budget the earlier stage already used.
var _frame_charge_ms: float = 0.0

## Report work done by another stage of the current frame; consumed by the next [method process].
func charge_frame(ms: float) -> void:
	_frame_charge_ms += maxf(ms, 0.0)

## True while the terrain has work queued or in flight.
func is_busy() -> bool:
	return has_mesh_work() or collision_refresh_pending or not scatter_queue.is_empty() \
		or scatter_dirty_all or (scheduler != null and scheduler.has_work()) \
		or not _deferred_collision.is_empty()

# --- Settling hole collision ----------------------------------------------------------------------

## How long a holed chunk's triangle collider waits after the last edit that touched it.
##
## Rebuilding that collider is the one expensive collision product: a 128-cell chunk at Exact is a
## ~32k-triangle soup (~48 ms on a worker) plus `ConcavePolygonShape3D.set_faces()` (~33 ms on the
## main thread). Dragging a hole or a field across holed chunks paid both for every step of the
## drag. With a delay, the chunk keeps its previous collider while the edit goes on and gets one
## rebuild once it settles. The host's `collision_settle_ms` < 0 means 300 ms in the editor and 0
## (always immediate) in a running game, where gameplay may rely on exact collision right away.
func hole_collision_settle_ms() -> int:
	var value: int = -1
	if host != null and "collision_settle_ms" in host:
		value = int(host.collision_settle_ms)
	if value < 0:
		return 300 if Engine.is_editor_hint() else 0
	return value

## True when a holed result for [param chunk] may skip its triangle soup: the delay is on and the
## chunk already has a collider to keep meanwhile (a first build or a chunk entering the physics
## range always gets its collider right away).
func _may_defer_hole_collision(chunk) -> bool:
	return hole_collision_settle_ms() > 0 and chunk.collision_shape != null \
		and chunk.collision_shape.shape != null and not chunk.collision_shape.disabled

func _defer_hole_collision(chunk, now_msec: int) -> void:
	# The cached soup describes the old surface: drop it so nothing re-applies it, but keep the
	# shape the physics server has until the rebuild lands.
	chunk.collision_faces = PackedVector3Array()
	_deferred_collision[chunk.key] = true
	_deferred_collision_due_msec = now_msec + hole_collision_settle_ms()
	if diagnostics:
		diagnostics.count("hole_collision_deferred")

## Number of holed chunks still waiting for their collider.
func deferred_hole_collision_count() -> int:
	return _deferred_collision.size()

## Hand the settled chunks to the budgeted collision refresh (worker-built soups, revision-checked).
func _release_deferred_collision(now_msec: int) -> void:
	if _deferred_collision.is_empty() or now_msec < _deferred_collision_due_msec or has_mesh_work():
		return
	for key in _deferred_collision:
		if not _collision_refresh_queue.has(key):
			_collision_refresh_queue.append(key)
	_deferred_collision.clear()
	collision_refresh_pending = true

## Build every waiting collider now, on this thread ([method drain]: `rebuild_now()` is synchronous).
func _flush_deferred_collision() -> void:
	var chunks = host.get_chunk_manager() if host != null else null
	if chunks != null:
		for key in _deferred_collision:
			var chunk = chunks.chunks.get(key)
			if chunk != null and chunk.heightmap != null and chunk.streamed_in:
				chunk.collision_revision += 1
				apply_collision(chunk, PackedVector3Array())
	_deferred_collision.clear()

func has_mesh_work() -> bool:
	return pipeline != null and pipeline.has_pending_work()

## True while navigation regions are waiting for (or running) a bake.
func is_baking_navigation() -> bool:
	return nav_in_flight > 0 or nav_due_msec > 0

## True while navigation geometry is being built on the workers or waiting to be committed.
func has_nav_work() -> bool:
	return nav_in_flight > 0 or pipeline.has_nav_work()

## True while **any** worker task the applier started is alive - mesh, collision or navigation
## geometry, including groups abandoned by a superseding dispatch. This is the teardown-honest
## question (DESIGN.md §14); [method has_mesh_work] is only the "is the terrain visually complete"
## one, which is why a caller that reports "settled" must ask this instead.
func has_worker_work() -> bool:
	return pipeline != null and pipeline.has_worker_work()

## Block until every queued chunk mesh / collision result is built and applied, and until the
## scheduler queue is empty. This is the synchronous path (bakes, tests, `rebuild_now()`), so it
## ignores the frame budget by design (design D7.1 rule 6).
func drain() -> void:
	_drain_chunks()
	_flush_deferred_collision()

func _drain_chunks() -> void:
	var guard := 0
	while true:
		guard += 1
		if guard > 200000:
			push_warning("[Terrainy] chunk drain did not settle, giving up after %d iterations" % guard)
			return
		if not has_mesh_work() and not scheduler.has_work():
			return
		pipeline.poll()
		if pipeline.has_mesh_results():
			apply_mesh_results(false)
		if pipeline.has_collision_results():
			apply_collision_results(false)
		if not has_mesh_work() and scheduler.has_work():
			_drain_queue(false)
		if pipeline.has_pending_work():
			OS.delay_usec(200)

## Teardown: make the applier inert and block until the worker groups are done with their data.
##
## `remove_child()` + `free()` right after `is_rebuilding()` goes false used to segfault at 512
## cells (exit 139, no GDScript error): a group task could still be writing into its holder, and an
## async navigation bake could call back into the freed host. Cancelling first and waiting here is
## the ordering the generator's `_exit_tree()` relies on (DESIGN.md §14).
func shutdown(timeout_ms: int = 2000) -> void:
	_detached = true
	_tail_deferred = false
	scatter_queue.clear()
	scatter_dirty_all = false
	if pipeline == null:
		return
	cancel_all_work()
	pipeline.wait_for_pending(timeout_ms)
	nav_in_flight = 0
	nav_due_msec = 0
	_detach_refs()

## Re-attach a detached applier, so a generator that leaves and re-enters the tree (re-parenting is
## normal scene organisation) can build again. [method shutdown] nulls the scheduler and the LOD
## controller, and `_ready()` does not run a second time - without this the next rebuild dispatched
## into `Nil` and the terrain froze for the rest of the session.
func revive() -> void:
	if not _detached:
		return
	_detached = false
	_tail_deferred = false
	if scheduler == null:
		scheduler = ChunkScheduler.new()
	if lod == null:
		lod = LodController.new(host)
	scatter_queue.clear()
	scatter_dirty_all = false

## Cancel every worker group this applier owns, before anything waits.
##
## Abandoning cannot stop a `WorkerThreadPool` group, but it does detach its results, and it is the
## only thing that makes the subsequent wait short: the old order (wait, then cancel) spent the whole
## timeout and still reported live groups.
func cancel_all_work() -> void:
	if pipeline == null:
		return
	pipeline.cancel_mesh_jobs()
	pipeline.cancel_collision_jobs()
	cancel_navigation_work()
	collision_refresh_pending = false
	_deferred_collision.clear()

## Drop the applier's references into the scheduler and the LOD controller. [ChunkScheduler] and
## [LodController] hold the host node and are held by it, so the cycle has to be broken explicitly
## or every generator leaks at exit.
func _detach_refs() -> void:
	if scheduler != null:
		scheduler.clear()
		scheduler.chunk_lookup = Callable()
		scheduler = null
	if lod != null:
		lod.host = null
		lod = null

## True after [method shutdown]: the host is going away, so no callback may touch it.
func is_detached() -> bool:
	return _detached

# --- Chunks ---------------------------------------------------------------------------------

## Queue mesh jobs for [param dirty]. Empty dirty still closes the stage so the host can finish.
##
## This only *queues*: dispatch itself is the scheduler's job (design D7.3), so a rebuild of 256
## chunks spreads over as many frames as the budget needs instead of stalling one.
##
## **Order: near-to-far from the view.** [param dirty] arrives in `chunk_manager.update_grid()` order,
## which creates the chunk grid row-major from the -X/-Z corner. Queued FIFO, that built the corner
## chunks ~1.4 km away first and the chunk under the camera somewhere in the middle of the batch, so
## the one place the player is looking at was the last to exist (register C1). The chunks are
## therefore sorted by their distance to the view (the camera, or the generator's own position when
## there is no camera) and queued with that distance:
##
##   - the near ring - `DISPATCH_NEAR_SPANS` chunk spans around the view - takes the top class,
##     [constant ChunkScheduler.Priority.EDIT];
##   - everything else takes [constant ChunkScheduler.Priority.NEAR], which drains after EDIT.
##
## The split is what keeps a real edit ahead of a rebuild: a stroke queues at EDIT in the ring, so it
## never waits behind a thousand far ones. It is also *not* the class assignment the register
## suggested (near -> NEAR, far -> EDIT) - that would drain far first, because EDIT is the highest
## class of [ChunkScheduler]. Inside a class the queue itself is distance-ordered (see
## [method ChunkScheduler.enqueue]), so the effective drain order is monotone in distance even when a
## nearer chunk is queued while the far tail is still waiting.
##
## The jobs only carry references to the composed images plus the chunk's sample rect: the pixel
## copies, the mask scan, the LOD downsampling and the normal border slice all happen on the
## worker (see [method ChunkPipeline.run_mesh_job]). Preparing one copy per dirty chunk on the
## main thread was a single-frame burst that grew with the terrain.
func dispatch(dirty: Array, rebuild_id: int) -> void:
	if dirty.is_empty():
		all_applied.emit()
		return
	if rebuild_id >= 0:
		_rebuild_id = rebuild_id
	var chunks = host.get_chunk_manager()
	var order := _order_by_distance(dirty, view_xz())
	var near_sq := _near_radius_sq(chunks, dirty)
	var near_count := 0
	var far_count := 0
	for item in order:
		var chunk = dirty[int(item.y)]
		var dist_sq := float(item.x)
		if not chunk.streamed_in:
			# Outside the view distance: building it would be exactly the work streaming exists to
			# avoid. It keeps its dirty flag and is built when it streams back in (design D8.1).
			chunk.build_queued = true
			continue
		chunks.mark_dirty(chunk)
		if dist_sq <= near_sq:
			near_count += 1
			scheduler.enqueue(chunk, ChunkScheduler.Priority.EDIT, dist_sq)
		else:
			far_count += 1
			scheduler.enqueue(chunk, ChunkScheduler.Priority.NEAR, dist_sq)
	if diagnostics:
		# Diagnostic counters for the ordering: a probe reads `dispatch_near` / `dispatch_far` from
		# the rebuild report to see which half of the batch took which class (register C1).
		diagnostics.count("dispatch_near", near_count)
		diagnostics.count("dispatch_far", far_count)
	# No drain here: this runs inside the compose commit, which is itself a budgeted stage of the
	# frame. [method process] opens the accountant, charges the commit's cost and then assembles
	# jobs with whatever is left - draining here would hand the commit frame a fresh 8 ms window.

## How many chunk spans around the view count as "near" for [method dispatch]: 2 spans is a 5x5
## block of chunks, the ones that fill the screen at any sane field of view.
const DISPATCH_NEAR_SPANS := 2.0

## World XZ the dispatch order is measured from: the camera the user is looking through, or the
## generator's own position when there is no camera (headless bakes, and the first frames of a scene
## before the viewport has one). One lookup per dispatch, never per chunk.
func view_xz() -> Vector2:
	var camera: Camera3D = host.find_camera() if host.has_method("find_camera") else null
	if camera != null and is_instance_valid(camera):
		return Vector2(camera.global_position.x, camera.global_position.z)
	if host is Node3D:
		return Vector2(host.global_position.x, host.global_position.z)
	return Vector2.ZERO

## Dirty chunks as `Vector2(distance_sq, index into dirty)`, sorted nearest-first.
##
## `Array.sort()` compares Variants in C++, while `sort_custom()` calls back into GDScript for every
## comparison: 1032 dictionaries through `sort_custom` measured **10.1 ms** (probe_sort_cost.gd) in a
## commit phase that costs ~65 ms, and the pair sort measures a few tenths of a millisecond. The
## index is the tie-break, so the order is total and independent of how the sort treats equal keys.
##
## The centre and the squared distance are computed inline rather than through `Rect2.get_center()`
## and `Vector2.distance_squared_to()`: 1024 chunks x 2 GDScript method calls was measurable
## (probe_dispatch_order.gd), and this loop runs in the commit of every rebuild.
func _order_by_distance(dirty: Array, view: Vector2) -> Array:
	var keys: Array = []
	keys.resize(dirty.size())
	for i in dirty.size():
		var bounds: Rect2 = dirty[i].world_bounds
		var dx: float = view.x - (bounds.position.x + bounds.size.x * 0.5)
		var dy: float = view.y - (bounds.position.y + bounds.size.y * 0.5)
		keys[i] = Vector2(dx * dx + dy * dy, float(i))
	keys.sort()
	return keys

## Squared radius of the near ring, from the chunk span of the current grid (two chunk spans).
## Falls back to the first dirty chunk's world bounds when the grid is not readable, and to `0.0`
## (everything in the distance-ordered lower class) when neither is.
func _near_radius_sq(chunks, dirty: Array) -> float:
	var span := 0.0
	var grid = host.get_grid() if host.has_method("get_grid") else null
	if grid != null and chunks != null:
		span = float(chunks.chunk_cells) * float(grid.cell)
	if span <= 0.0 and not dirty.is_empty():
		span = dirty[0].world_bounds.size.x
	if span <= 0.0:
		return 0.0
	var ring := span * DISPATCH_NEAR_SPANS
	return ring * ring

## Keys of the jobs handed to the pool by the last [method _drain_queue], in the order the pool
## received them. Diagnostic only - a probe or a test reads it to see *which* chunk is built first,
## which is what the near-to-far dispatch order (see [method dispatch]) is about.
var last_batch_keys: Array[Vector2i] = []

## Build queued chunk jobs, best class first, until the frame budget is spent, then hand them to the
## worker pool as one batch (the workers need several jobs at once to actually run in parallel).
## [param budgeted] false is the synchronous drain path and ignores the budget.
func _drain_queue(budgeted: bool) -> void:
	if has_mesh_work():
		# A batch in flight was sliced from the heightmap it describes; dispatching over it would
		# cancel it. Let it finish, then continue the queue on the next frame.
		return
	var jobs: Array = []
	var snapshot: Dictionary = {}
	var grid = host.get_grid()
	var job_rebuild_id: int = _rebuild_id if _rebuild_id >= 0 else host.get_rebuild_id()
	var start := Time.get_ticks_usec()
	last_batch_keys.clear()
	while scheduler.has_work():
		if budgeted and not scheduler.can_spend():
			break
		var chunk = scheduler.take_next()
		if chunk == null:
			break
		if not chunk.streamed_in:
			# Streamed out between queueing and dispatch. Dropping it loses nothing: the chunk is
			# rebuilt from the current composition when it comes back.
			continue
		last_batch_keys.append(chunk.key)
		if snapshot.is_empty():
			# One snapshot per batch, shared by every job in it (DESIGN.md §4.4). The images it
			# holds stay read-only until the group task is collected (§4.6); workers only slice them.
			snapshot = ChunkJobs.make_snapshot(host.get_final_image(), host.get_hole_map(),
				grid.full_rect() if grid != null else Rect2i(), job_rebuild_id, collision_budget())
		var unit_start := Time.get_ticks_usec()
		jobs.append(ChunkJobs.build(snapshot, chunk, mesh_step(chunk), {},
			collision_in_range(chunk), budgeted and _may_defer_hole_collision(chunk)))
		# The unit is the main-thread job assembly (snapshot slice + downsampling), which is the
		# expensive part the budget exists to bound (hazard H3); the worker side is not main-thread
		# time.
		scheduler.spend(float(Time.get_ticks_usec() - unit_start) / 1000.0)
	if jobs.is_empty():
		return
	_apply_worker_threads()
	if diagnostics:
		diagnostics.record("chunk_jobs", (Time.get_ticks_usec() - start) / 1000)
	var dispatch_start := Time.get_ticks_usec()
	pipeline.dispatch_mesh_jobs(jobs, job_rebuild_id, budgeted)
	# Handing a batch to the pool is main-thread work too (one group task per job), so it is charged
	# like every other unit: a single 256-job batch used to be the biggest frame of the whole build.
	var dispatch_ms := float(Time.get_ticks_usec() - dispatch_start) / 1000.0
	scheduler.spend(dispatch_ms)
	if not pipeline.use_threads or (jobs.size() <= 1 and not budgeted):
		# Inline build: the results are already here, so applying them cannot be deferred.
		apply_mesh_results(false)

## Re-evaluate LOD targets and residency and queue what changed. The queue is drained at the end of
## the step with whatever budget is left, so a camera moving across ten chunks spreads its LOD churn
## over ten frames instead of one (design D5.5).
func lod_step(now_msec: int = -1) -> void:
	var chunks = host.get_chunk_manager()
	var camera: Camera3D = host.find_camera()
	if chunks == null or camera == null:
		return
	var changed: Array = lod.update(camera, chunks.chunks, scheduler, now_msec)
	for chunk in changed:
		# A revision bump makes an in-flight build for the old level stale: it is dropped at commit
		# instead of fighting the newer one (design D5.5).
		chunk.edit_revision += 1
		chunks.mark_dirty(chunk)
	var cam_xz := Vector2(camera.global_position.x, camera.global_position.z)
	var restored: Array = chunks.evict_beyond(cam_xz, host.view_distance, host.lod_hysteresis)
	for chunk in restored:
		chunk.edit_revision += 1
		scheduler.enqueue(chunk, ChunkScheduler.Priority.NEAR)

## Worker thread count: the host's resolved setting when it exposes one (it derives "auto" from
## the processor count), else the generator's raw export.
func _worker_threads() -> int:
	if host.has_method("effective_worker_threads"):
		return host.effective_worker_threads()
	return int(host.max_worker_threads)

## Hand the resolved worker count to the pipeline - and say so once when it cannot be used.
##
## [ChunkPipeline] reads [member ChunkPipeline.worker_threads] only when `use_threads` is true, so with
## `use_multithreading = false` the number is stored and never read: `max_worker_threads` is then a
## spin box that does nothing. The count is still assigned (tools and tests read it back), but the
## first time an explicit count above 1 meets a single-threaded pipeline the applier records it and
## warns once, instead of leaving the setting silently inert (register IX32). "Auto" (0) is not
## reported: nobody asked for those threads.
func _apply_worker_threads() -> void:
	pipeline.use_threads = host.use_multithreading
	pipeline.worker_threads = _worker_threads()
	if pipeline.use_threads or int(host.max_worker_threads) <= 1:
		return
	_note_worker_threads_inert(int(host.max_worker_threads))

## Worker counts that could not be used because multithreading is off, keyed by the requested count.
## Introspection for tests and probes - the aggregate is the `worker_threads_inert` entry in
## `TerrainGenerator.get_diagnostics()["counters"]`.
var worker_threads_inert: Dictionary = {}

## Record a requested worker count that the single-threaded pipeline cannot use, and warn once.
## One record and one warning per requested count, never per dispatch (`push_warning` captures a
## script backtrace, ~90 ms, and this would otherwise fire on every mesh and navigation batch).
func _note_worker_threads_inert(requested: int) -> void:
	var key := str(requested)
	if worker_threads_inert.has(key):
		return
	var message := ("Terrainy: max_worker_threads = %d has no effect while use_multithreading is off -"
		% requested) + " the chunk pipeline then builds on the main thread; set use_multithreading = true to use those threads."
	worker_threads_inert[key] = {"requested": requested, "message": message}
	if diagnostics:
		diagnostics.count("worker_threads_inert", 1)
	push_warning(message)

## Kept for callers that build a single job by hand; [method dispatch] shares one snapshot across
## every job of a rebuild instead.
func chunk_job(chunk) -> Dictionary:
	var grid = host.get_grid()
	var snapshot := ChunkJobs.make_snapshot(host.get_final_image(), host.get_hole_map(),
		grid.full_rect() if grid != null else chunk.sample_rect,
		pipeline.mesh_rebuild_id(), collision_budget())
	return ChunkJobs.build(snapshot, chunk, mesh_step(chunk))

## Mesh step a chunk at [param lod_level] builds with: `base << level`, fitted **down** to the largest
## divisor of the chunk grid that does not exceed it.
##
## The divisor requirement is deliberate (design D5.1): a step that does not divide `cells - 1` drifts
## off the fine grid and misaligns both seams and collision. The cost of it is that a chunk whose cell
## count is prime can never halve at all - 127 cells give steps [1,1,1,1], so level 3 builds exactly the
## vertex grid of level 0 while the LOD histogram still calls it level 3. That used to be silent;
## [method _note_step_clamp] now records it (register IX20).
func mesh_step(chunk, lod_level: int = -1) -> int:
	var cells: int = chunk.sample_rect.size.x - 1
	var base := 1
	if host.chunk_resolution > 0 and host.chunk_resolution < cells:
		base = maxi(cells / host.chunk_resolution, 1)
	var level: int = chunk.lod_level if lod_level < 0 else lod_level
	var step: int = base << level
	var w: int = chunk.sample_rect.size.x
	var h: int = chunk.sample_rect.size.y
	var fitted := mini(step, mini(w - 1, h - 1))
	while fitted > 1 and ((w - 1) % fitted != 0 or (h - 1) % fitted != 0):
		fitted -= 1
	fitted = maxi(fitted, 1)
	if fitted < step:
		_note_step_clamp(w - 1, h - 1, step, fitted)
	return fitted

## Steps a chunk grid could not express, keyed `"<cells_x>x<cells_z>:<requested>"`.
## One entry per (size, requested step), filled by [method _note_step_clamp]; the counter
## `lod_step_clamped` in `get_diagnostics()["counters"]` is the aggregate. Introspection for tests and
## probes - a stuck LOD is otherwise indistinguishable from a working one.
var lod_step_clamps: Dictionary = {}

## Record a requested mesh step that had to be fitted down, and warn once about it.
##
## One record and one warning per (chunk size, requested step), never per dispatch: `push_warning`
## captures a script backtrace (~90 ms), and the same clamp would otherwise fire for every chunk of
## that size on every level change. A prime cell count is the extreme case - there the fit lands on 1
## and the chunk pays full resolution at every distance, which is what the warning has to say.
func _note_step_clamp(cells_x: int, cells_z: int, requested: int, closest: int) -> void:
	var key := "%dx%d:%d" % [cells_x, cells_z, requested]
	if lod_step_clamps.has(key):
		return
	var message := "Terrainy: a %d x %d cell chunk cannot build mesh step %d (the step must divide %d / %d to keep the seams on the fine grid) - using step %d instead, so this chunk builds %d x %d vertices at that LOD level." % [
		cells_x, cells_z, requested, cells_x, cells_z, closest,
		cells_x / closest + 1, cells_z / closest + 1]
	lod_step_clamps[key] = {"cells_x": cells_x, "cells_z": cells_z, "requested": requested,
		"closest": closest, "message": message}
	if diagnostics:
		diagnostics.count("lod_step_clamped", 1)
	push_warning(message)

func collision_budget() -> int:
	if host.collision_triangle_budget > 0:
		return host.collision_triangle_budget
	return CollisionBuilder.budget_for_quality(host.collision_quality)

## Chunks whose collision budget could not bind, keyed by "<budget>:<cells>x<cells>".
##
## Introspection for tests and probes - the aggregate is the `collision_budget_inert` entry in
## `TerrainGenerator.get_diagnostics()["counters"]`. A budget above a chunk's exact triangle count
## decimates nothing: `stride_for_budget()` returns step 1, so EXACT and FAST build the identical
## geometry and the preset is a control that does nothing. At 1 m cells that is the *default* case
## (1724 exact triangles against FAST's 8192 budget), which is why it is recorded instead of
## silently accepted (register IX31).
var collision_budget_inert: Dictionary = {}

## Record (once per budget and chunk size) that the collision budget cannot bind here, and warn once.
##
## One record and one warning per key, never per chunk or per refresh: a 1024-chunk terrain would
## otherwise pay 1024 `push_warning` backtrace captures (~90 ms each) for one fact.
func _note_collision_budget_inert(chunk) -> void:
	var budget := collision_budget()
	if budget <= 0 or chunk == null or chunk.heightmap == null:
		return
	var width: int = chunk.heightmap.get_width()
	var height: int = chunk.heightmap.get_height()
	# Does the budget survive at this resolution? `stride_for()` already answers exactly this (it
	# scales for the LOD level and fits the stride to the sample grid); step 1 means "no decimation".
	if CollisionBuilder.stride_for(chunk.heightmap, budget, 0) > 1:
		return
	var grid_triangles := 2 * maxi(width - 1, 1) * maxi(height - 1, 1)
	# This branch only runs when the stride is 1, so the faces the chunk now carries are the
	# *undecimated* soup: the honest number to quote, and the one the author compares presets by.
	# The grid estimate is what `stride_for_budget()` decides against, and the hole cut is why the
	# two differ (2048 grid triangles, 1724 faces once the marching squares open the hole).
	var triangles := grid_triangles
	var built: int = chunk.collision_faces.size() / 3
	if built > 0 and built <= grid_triangles:
		triangles = built
	var cell: float = chunk.world_bounds.size.x / float(maxi(width - 1, 1))
	var preset := "collision_triangle_budget"
	if host.collision_triangle_budget <= 0:
		preset = "collision_quality = %s" % CollisionBuilder.Quality.keys()[host.collision_quality]
	var key := "%d:%dx%d" % [budget, width - 1, height - 1]
	if collision_budget_inert.has(key):
		return
	var message := ("Terrainy: %s asks for at most %d collision triangles per chunk, but this chunk"
		+ " builds only %d at %.2f m cells - the budget cannot bind, so EXACT and the cheaper presets"
		+ " produce the identical collision geometry here (lower chunk_resolution or raise the"
		+ " resolution to make the preset bite).") % [preset, budget, triangles, cell]
	collision_budget_inert[key] = {"budget": budget, "cells": width - 1,
		"triangles": triangles, "grid_triangles": grid_triangles,
		"cell_size": cell, "message": message}
	if diagnostics:
		diagnostics.count("collision_budget_inert", 1)
	push_warning(message)

func apply_mesh_results(budgeted: bool) -> void:
	var start := Time.get_ticks_usec()
	var applied := 0
	var budget_usec: int = int(host.chunk_apply_budget_ms) * 1000
	var deadline_usec: int = start + budget_usec if (budgeted and budget_usec > 0) else 0
	_budget_start_usec = start
	_budgeted_window = budgeted and budget_usec > 0
	while pipeline.has_mesh_results():
		# The check sits *before* each commit, not once per batch (DESIGN.md §7.4). N chunks that
		# finished while the main thread was busy must not commit back to back: at 512 cells that
		# produced a 208 ms frame (H14). The unit rule still applies - one commit may overrun, since
		# the cost of a commit is only known after it ran - but never a whole burst.
		if deadline_usec > 0 and Time.get_ticks_usec() >= deadline_usec:
			if diagnostics:
				diagnostics.count("apply_frames")
			break
		var t0 := Time.get_ticks_usec()
		apply_chunk_result(pipeline.pop_mesh_result())
		applied += 1
		# The commit unit is charged like every other unit in the frame (design D7.1 rule 2).
		scheduler.spend(float(Time.get_ticks_usec() - t0) / 1000.0)
	if diagnostics:
		diagnostics.count("chunks_applied", applied)
		diagnostics.record("chunk_apply", (Time.get_ticks_usec() - start) / 1000)
	if not pipeline.has_pending_work():
		# The `all_applied` tail (material refresh + rebuild report) is one budget unit of its own
		# (DESIGN.md §7.4). If this frame's apply window is spent, it waits for the next frame: the
		# terrain is visually complete either way, the signal is a notification.
		if can_spend_tail(applied):
			_tail_deferred = false
			_emit_tail()
		else:
			_tail_deferred = true
			if diagnostics:
				diagnostics.count("tail_deferred")

func _emit_tail() -> void:
	# How often the pipeline drained. The tail is a full material refresh, so a
	# pipeline that keeps re-filling turns it into a per-frame cost; the counter makes that visible.
	if diagnostics:
		diagnostics.count("all_applied")
	var tail_start := Time.get_ticks_usec()
	all_applied.emit()
	var tail_ms := float(Time.get_ticks_usec() - tail_start) / 1000.0
	# Self-tuning estimate of what the tail costs (material refresh + report) so [method
	# can_spend_tail] asks for the real number instead of a fixed guess.
	_tail_estimate_ms = lerpf(_tail_estimate_ms, tail_ms, 0.5)

## True when an `all_applied` tail was deferred and is still waiting to run.
func tail_due() -> bool:
	return _tail_deferred and not pipeline.has_pending_work()

## Emit the deferred tail on a fresh frame. The host's frame step calls this; returns true when the
## tail actually ran.
func drain_tail() -> bool:
	if not _tail_deferred or pipeline.has_pending_work():
		return false
	_tail_deferred = false
	# A new frame: the tail is the first unit of it, so it is no longer measured against the
	# previous apply window.
	_budgeted_window = false
	_emit_tail()
	return true

## True when the frame that just committed still has room for one more budget unit: the
## `all_applied` tail (DESIGN.md §7.4). The host asks this before refreshing the material and
## closing the rebuild, so the tail never rides on top of an exhausted apply window; an unbudgeted
## window or a zero budget always allows it.
##
## [param applied] is the number of chunks this frame committed. A frame that committed anything
## hands the tail to the next frame unconditionally: the tail is a unit of its own (the material
## refresh costs ~9 ms at 1024 cells, more than an 8 ms budget), so it can never share a frame with
## commits without breaking the budget by construction.
func can_spend_tail(applied: int = 0) -> bool:
	if not _budgeted_window:
		return true
	if applied > 0:
		return false
	var budget_usec: int = int(host.chunk_apply_budget_ms) * 1000
	var spent_usec := Time.get_ticks_usec() - _budget_start_usec
	var tail_ms: int = 2
	if "tail_budget_ms" in host:
		tail_ms = int(host.tail_budget_ms)
	# The tail's own cost is measured, not assumed (it is the material refresh at this scale, a few
	# milliseconds at 512 cells and ~9 ms at 1024 - DESIGN.md §7.4 calls it 0.2-0.4 ms because it
	# measured the report only). Asking for room for the measured cost is what keeps the tail from
	# riding on top of an exhausted apply window.
	var needed_ms: float = maxf(float(tail_ms), _tail_estimate_ms)
	var remaining_ms := float(budget_usec - spent_usec) / 1000.0
	return remaining_ms >= needed_ms

func apply_chunk_result(result: Dictionary) -> void:
	var chunks = host.get_chunk_manager()
	var chunk = chunks.chunks.get(result["key"])
	if chunk == null:
		return
	if result.get("revision", -1) != chunk.edit_revision:
		# The chunk's level (or its heightmap) moved while this build was in flight. The work is
		# thrown away and the chunk is rebuilt: the counter is what makes a churn regression visible
		# instead of only showing up as "the terrain never settles".
		if diagnostics:
			diagnostics.count("mesh_results_dropped", 1)
		return
	if not chunk.streamed_in:
		# Streamed out while the job was in flight: drop the result instead of re-attaching a mesh
		# to a chunk nobody draws. The chunk is rebuilt when it comes back.
		if diagnostics:
			diagnostics.count("mesh_results_streamed_out", 1)
		return
	var lod_level: int = int(result.get("lod_level", chunk.lod_level))
	var mesh: ArrayMesh = MeshGen.mesh_from_arrays(result["arrays"])
	apply_skirts(mesh, chunk, result["arrays"], lod_level)
	chunk.mesh_instance.mesh = mesh
	chunk.mesh_instance.cast_shadow = host.cast_shadows
	chunk.heightmap = result["heightmap"]
	chunk.hole_mask = result.get("hole_mask")
	chunk.has_holes = result.get("has_holes", false)
	# Collision and navigation are built from the full-resolution composed map, never from the render
	# mesh: a LOD switch changes only the render geometry. Re-uploading the physics heightmap and
	# re-baking a voxel tile for a pure LOD change was 68 MB of physics data and ~1 s of nav-server
	# CPU per affected chunk per switch (667-751 switches in a 20 s orbit).
	# A streamed-out chunk released both products, so a missing shape/region always rebuilds.
	var collider_missing: bool = chunk.collision_shape == null or chunk.collision_shape.shape == null
	var content_moved: bool = not chunk.collider_source_valid or collider_missing \
		or chunk.collider_source_hash != chunk.image_hash \
		or chunk.collider_source_holes != chunk.holes_hash
	chunk.collider_source_hash = chunk.image_hash
	chunk.collider_source_holes = chunk.holes_hash
	chunk.collider_source_valid = true
	chunks.mark_clean(chunk, result["revision"])
	if content_moved:
		chunk.collision_revision += 1
		if result.get("hole_collision_deferred", false):
			_defer_hole_collision(chunk, Time.get_ticks_msec())
		else:
			_deferred_collision.erase(chunk.key)
			apply_collision(chunk, result.get("collision_faces", PackedVector3Array()),
				result.get("collision_heights", PackedFloat32Array()))
	# `chunk.nav_region` is null whenever navigation is tiled (the region lives on the tile), so it
	# cannot be part of this test - it would mark every chunk dirty on every rebuild.
	var tile = chunks.nav_tile_for(chunk, host.get_grid())
	chunk.nav_dirty = content_moved or not chunk.nav_source_valid or tile.region == null
	if chunk.nav_dirty and host.navigation_enabled:
		nav_due_msec = Time.get_ticks_msec() + host.navigation_debounce_ms
	if content_moved:
		queue_chunk_scatter(chunk)
	var material: Material = host.current_material()
	if material != null:
		chunk.mesh_instance.material_override = material
	var b: Rect2 = chunk.world_bounds
	var gy: float = host.global_position.y
	# The chunk's height bounds travel with the worker result (DESIGN.md §4.7).
	var lo: float = result.get("min_y", 0.0)
	var hi: float = result.get("max_y", lo)
	var aabb := AABB(Vector3(b.position.x, gy + lo, b.position.y),
		Vector3(b.size.x, maxf(hi - lo, 0.001), b.size.y))
	region_updated.emit(aabb)

## Seal the chunk's LOD boundaries (design D5.4): a wall down from every edge whose neighbour
## samples the shared edge at a different resolution. Added as **surface 1**, so surface 0 stays
## exactly the arrays the mesh worker produced - collision, the bake exporter and the existing
## vertex-count/seam tests keep reading the same vertex set they always read.
## Returns the number of skirt vertices added.
func apply_skirts(mesh: ArrayMesh, chunk, arrays: Array, lod_level: int) -> int:
	if not host.seam_skirts or arrays == null or arrays.size() < Mesh.ARRAY_MAX:
		return 0
	var chunks = host.get_chunk_manager()
	var edges: int = lod.edges_for(chunk.key, chunks.chunks)
	if edges == 0:
		return 0
	var step := mesh_step(chunk, lod_level)
	var dims := mesh_dims(chunk, step)
	return SeamBuilder.append_skirt_surface(mesh, arrays, dims, lod.skirt_depth(step), edges)

## Vertex grid (samples per side) of the mesh a chunk builds at [param step].
func mesh_dims(chunk, step: int) -> Vector2i:
	var s := maxi(step, 1)
	return Vector2i(
		(chunk.sample_rect.size.x - 1) / s + 1,
		(chunk.sample_rect.size.y - 1) / s + 1)

# --- Collision ------------------------------------------------------------------------------

## True when [param chunk] is inside the physics range. `collision_range <= 0` keeps collision for
## every chunk (the 0.7/1.x behaviour), so existing scenes see no change.
func collision_in_range(chunk) -> bool:
	var limit: float = host.collision_range
	if limit <= 0.0:
		return true
	var reference: Vector3 = _collision_reference()
	var b: Rect2 = chunk.world_bounds
	var here := Vector2(reference.x, reference.z)
	var nearest := Vector2(clampf(here.x, b.position.x, b.end.x), clampf(here.y, b.position.y, b.end.y))
	return here.distance_to(nearest) <= limit

## True when [param chunk] is inside the navigation range. `navigation_range <= 0` bakes every chunk.
func navigation_in_range(chunk) -> bool:
	var limit: float = host.navigation_range
	if limit <= 0.0:
		return true
	var reference: Vector3 = _collision_reference()
	var b: Rect2 = chunk.world_bounds
	var here := Vector2(reference.x, reference.z)
	var nearest := Vector2(clampf(here.x, b.position.x, b.end.x), clampf(here.y, b.position.y, b.end.y))
	return here.distance_to(nearest) <= limit

## Reference cell the navigation range was last evaluated for. A bake at 1024 chunks costs ~1.3 s per
## chunk, so only the area around the player is baked; moving into a new cell wakes the queue again.
var _nav_range_key: Vector2i = Vector2i(-2147483647, -2147483647)
## The `navigation_range` this pass last ran for. Negative means "never evaluated", which arms the
## queue like a grow does. Only used to tell a *grow* from a camera walk (register IX05).
var _nav_range_value: float = -1.0

## Arm the bake queue when the reference moves into a different chunk cell, so chunks that came into
## range are picked up, and release the navigation of tiles that left the range.
##
## A **grown** `navigation_range` arms the queue as well, whatever the cell key says: the key exists
## to throttle a camera walking across chunk borders, and letting it veto an assignment made the
## assignment a no-op - the tiles the old radius had freed stayed freed, so the terrain kept a
## navigation hole exactly where the old radius ended (register IX05). Reaching `<= 0` ("no limit")
## from a limited range is a grow to infinity and is treated the same way.
func update_navigation_range() -> void:
	var range_now: float = host.navigation_range
	var was := _nav_range_value
	_nav_range_value = range_now
	if range_now <= 0.0:
		# Nothing to release (there is no radius) and no cell to cross. Only the way *into* "no
		# limit" matters: the tiles a limited radius freed are in range again.
		if was > 0.0:
			nav_due_msec = Time.get_ticks_msec()
		return
	var grew: bool = was < 0.0 or range_now > was
	# Release first and unconditionally: a shrunken range has to drop what it no longer covers even
	# when the reference did not move into another cell. The release re-marks the freed tiles' chunks
	# dirty, which is exactly what the grow's re-arm below has to pick up - so the two do not fight:
	# the release decides *what* is unbaked, the arm decides *when* it is baked.
	release_out_of_range_navigation()
	var cell := maxf(float(host.chunk_size), 1.0)
	var reference: Vector3 = _collision_reference()
	var key := Vector2i(floori(reference.x / cell), floori(reference.z / cell))
	var crossed := key != _nav_range_key
	_nav_range_key = key
	if not (crossed or grew):
		return
	nav_due_msec = Time.get_ticks_msec()

## Drop navigation that is already baked outside the range. `navigation_range` used to gate only the
## bake queue, so shrinking it left every baked region in place while collision dropped its shapes -
## navigation polygons without a collider under them. A tile is released only when every member chunk
## is out of range, because a 4x4 tile is shared; the member chunks are re-marked dirty so the tile is
## baked again when it comes back into range.
func release_out_of_range_navigation() -> int:
	if host.navigation_range <= 0.0:
		return 0
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return 0
	var released := 0
	for tile in chunks.nav_tiles.values():
		if tile.region == null or tile.baking:
			continue
		var member_dirty: Array = []
		var any_in_range := false
		for chunk in chunks.chunks.values():
			if chunks.nav_tile_for(chunk, host.get_grid()).key != tile.key:
				continue
			member_dirty.append(chunk)
			if navigation_in_range(chunk):
				any_in_range = true
				break
		if any_in_range:
			continue
		tile.region.queue_free()
		tile.region = null
		tile.revision += 1
		tile.dirty = true
		for chunk in member_dirty:
			chunk.nav_dirty = true
		released += 1
	return released

## Point the physics range is measured from: the LOD camera (editor viewport or game camera), or
## the generator itself when there is none (headless, tools, tests).
func _collision_reference() -> Vector3:
	# Called once per chunk per batch; `find_camera()` walks the tree, so the answer is cached for the
	# frame it was taken in. A camera that moved within one frame has not moved far enough to matter,
	# and the range pass re-tests every crossing chunk on the next frame anyway.
	var frame := Engine.get_process_frames()
	if _collision_ref_frame == frame:
		return _collision_ref
	_collision_ref_frame = frame
	var camera: Camera3D = host.find_camera()
	if camera != null and camera.is_inside_tree():
		_collision_ref = camera.global_position
	else:
		_collision_ref = host.global_position
	return _collision_ref

## Add/remove collision shapes as chunks cross the physics range. Cheap when nothing changed: one
## distance test per chunk, and a shape is only (re)built for the chunks that crossed.
func update_collision_range() -> void:
	if host.collision_range <= 0.0:
		return
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	var start := Time.get_ticks_usec()
	var changed := 0
	for chunk in chunks.chunks.values():
		if chunk.heightmap == null:
			continue
		var wanted := collision_in_range(chunk)
		var active: bool = chunk.collision_shape != null \
			and chunk.collision_shape.shape != null and not chunk.collision_shape.disabled
		if wanted == active:
			continue
		apply_collision(chunk, chunk.collision_faces, chunk.collision_heights)
		changed += 1
	if changed > 0 and diagnostics:
		diagnostics.count("collision_range_flips", changed)
		diagnostics.record("collision", (Time.get_ticks_usec() - start) / 1000)
	# The pass itself walks every chunk (one distance test each) and can flip shapes: it is main-thread
	# work like any other unit, so it charges the frame accountant instead of leaving the apply window
	# its full 8 ms afterwards (design D7.1 rule 2).
	scheduler.spend(float(Time.get_ticks_usec() - start) / 1000.0)

## Build the chunk's collision shape. [param heights] / [param faces] come from the worker for a
## freshly built chunk; without them the CPU-side copy stored on the chunk is used, which is what
## lets a chunk outside the physics range restore its shape without rebuilding anything.
func apply_collision(chunk, faces: PackedVector3Array, heights: PackedFloat32Array = PackedFloat32Array()) -> void:
	if chunk.heightmap == null:
		return
	chunk.static_body.collision_layer = host.collision_layer
	chunk.static_body.collision_mask = host.collision_mask
	if not heights.is_empty():
		chunk.collision_heights = heights
	if not faces.is_empty():
		chunk.collision_faces = faces
	if not collision_in_range(chunk):
		# Out of the physics range: drop the shape (and the physics-side heightfield with it). Any CPU
		# data the chunk already carries stays, so re-entering the range is a plain re-assignment; a
		# chunk built out of range carries none, and gets it below when it crosses in.
		chunk.collision_shape.shape = null
		chunk.collision_shape.disabled = true
		chunk.height_shape = null
		chunk.collision_trimesh = null
		return
	if not chunk.has_holes and chunk.collision_heights.is_empty():
		# Built outside the physics range (no collision data) or a collision-only refresh of a chunk
		# from before the cache existed: take the heightmap the chunk already holds. This is the price
		# of a chunk *entering* the range, paid once and only for the chunks that crossed.
		chunk.collision_heights = chunk.heightmap.get_data().to_float32_array()
	chunk.collision_shape.disabled = false
	if not chunk.has_holes:
		var shape: HeightMapShape3D = chunk.height_shape if chunk.height_shape else HeightMapShape3D.new()
		chunk.height_shape = shape
		var w: int = chunk.heightmap.get_width()
		var d: int = chunk.heightmap.get_height()
		shape.map_width = w
		shape.map_depth = d
		shape.map_data = chunk.collision_heights
		chunk.collision_shape.shape = shape
		chunk.collision_shape.scale = Vector3(chunk.world_bounds.size.x / float(w - 1), 1.0, chunk.world_bounds.size.y / float(d - 1))
		chunk.collision_trimesh = null
		return
	if chunk.collision_faces.is_empty():
		chunk.collision_faces = CollisionBuilder.build_faces(chunk.heightmap, chunk.world_bounds.size, chunk.hole_mask, collision_budget(), 0)
	# The budget only ever applies to a holed chunk's triangle soup: a hole-free chunk's
	# HeightMapShape3D is exact by construction and no preset touches it. A holed chunk whose soup is
	# already below the budget is therefore the one place the preset can be a no-op (IX31). The note
	# runs after the faces are final, so it can quote the soup the budget left untouched.
	_note_collision_budget_inert(chunk)
	var trimesh: ConcavePolygonShape3D = chunk.collision_trimesh if chunk.collision_trimesh else ConcavePolygonShape3D.new()
	chunk.collision_trimesh = trimesh
	trimesh.set_faces(chunk.collision_faces)
	chunk.collision_shape.shape = trimesh
	chunk.collision_shape.scale = Vector3.ONE

func refresh_all_collision() -> void:
	# Queue every chunk instead of rebuilding them all now (DESIGN.md §6.3 / D7.1). A collision
	# quality or layer change used to redo every shape in one frame: 114.9 ms at 2048 cells in the
	# LOD flythrough. `step_collision_refresh()` spreads the same work over frames under the budget.
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	_collision_refresh_queue.clear()
	for chunk in chunks.chunks.values():
		# Streamed-out chunks have no heightmap and no shape left: nothing to refresh.
		if chunk.heightmap != null and chunk.streamed_in:
			_collision_refresh_queue.append(chunk.key)
	if _collision_refresh_queue.is_empty():
		collision_refresh_pending = false

## One budgeted slice of [method refresh_all_collision]: rebuilds shapes until the frame budget is
## spent, then leaves the rest of the queue for the next frame. Hole-free chunks only re-assign
## their cached heightfield; holed ones get their face soup rebuilt on the worker pool.
func step_collision_refresh(budgeted: bool = true) -> void:
	var chunks = host.get_chunk_manager()
	if chunks == null:
		_collision_refresh_queue.clear()
		collision_refresh_pending = false
		return
	if _collision_refresh_queue.is_empty():
		# Nothing queued yet: the pending flag means someone asked for a full refresh, so build the
		# queue here (`refresh_all_collision` only queues, it does not build shapes).
		refresh_all_collision()
		if _collision_refresh_queue.is_empty():
			return
	var start := Time.get_ticks_usec()
	var budget_usec: int = int(host.chunk_apply_budget_ms) * 1000
	var jobs: Array = []
	while not _collision_refresh_queue.is_empty():
		var chunk = chunks.chunks.get(_collision_refresh_queue.pop_front())
		if chunk == null or chunk.heightmap == null or not chunk.streamed_in:
			continue
		if not chunk.has_holes:
			# Reuses the cached heights; only the shape assignment is physics-side work.
			apply_collision(chunk, PackedVector3Array(), chunk.collision_heights)
		else:
			jobs.append({"key": chunk.key, "heightmap": chunk.heightmap, "hole_mask": chunk.hole_mask,
				"size": chunk.world_bounds.size, "budget": collision_budget(), "lod_level": 0,
				"revision": chunk.collision_revision})
		if budgeted and budget_usec > 0 and Time.get_ticks_usec() - start >= budget_usec:
			break
	if not jobs.is_empty():
		pipeline.use_threads = host.use_multithreading
		pipeline.dispatch_collision_jobs(jobs)
	if diagnostics:
		diagnostics.record("collision", (Time.get_ticks_usec() - start) / 1000)
		diagnostics.count("collision_refresh_chunks", _collision_refresh_queue.size())
	if _collision_refresh_queue.is_empty():
		collision_refresh_pending = false

func apply_collision_results(budgeted: bool) -> void:
	var chunks = host.get_chunk_manager()
	var applied := 0
	var start := Time.get_ticks_usec()
	var budget_usec: int = int(host.chunk_apply_budget_ms) * 1000
	while pipeline.has_collision_results():
		var t0 := Time.get_ticks_usec()
		var result: Dictionary = pipeline.pop_collision_result()
		var chunk = chunks.chunks.get(result["key"])
		# A streamed-out chunk has no shape to fill: its commit slot is spent, its shape is not.
		if chunk and chunk.streamed_in and result.get("revision", 0) == chunk.collision_revision:
			apply_collision(chunk, result.get("collision_faces", PackedVector3Array()))
		applied += 1
		scheduler.spend(float(Time.get_ticks_usec() - t0) / 1000.0)
		if budgeted and (not scheduler.can_spend() or (budget_usec > 0 and Time.get_ticks_usec() - start >= budget_usec)):
			break

func apply_collision_layers() -> void:
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	for chunk in chunks.chunks.values():
		chunk.static_body.collision_layer = host.collision_layer
		chunk.static_body.collision_mask = host.collision_mask

# --- Navigation -----------------------------------------------------------------------------

## Re-bake every chunk's navigation region now (manual schedule). [param synchronous] blocks.
func bake_navigation(synchronous: bool = false) -> void:
	mark_all_nav_dirty()
	nav_due_msec = Time.get_ticks_msec()
	if synchronous:
		bake_navigation_step(true)

func mark_all_nav_dirty() -> void:
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	for chunk in chunks.chunks.values():
		chunk.nav_dirty = true
	if host.navigation_enabled:
		nav_due_msec = Time.get_ticks_msec() + host.navigation_debounce_ms

## Re-arm a bake that is already scheduled against the current `navigation_debounce_ms`. Without it a
## changed debounce only takes effect on the *next* edit, because the due time was computed with the
## old value (the property reads its value per use, so the queue keeps the stale deadline).
func rearm_navigation() -> void:
	if nav_due_msec > 0 and host.navigation_enabled:
		nav_due_msec = Time.get_ticks_msec() + host.navigation_debounce_ms

func clear_navigation() -> void:
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	for chunk in chunks.chunks.values():
		if chunk.nav_region:
			chunk.nav_region.queue_free()
			chunk.nav_region = null
	chunks.clear_nav_tiles()
	nav_due_msec = 0

## Turn every dirty chunk into a navigation geometry job on the worker pool.
##
## The geometry build (grown extract, decimated face soup, `min_max` over the grown rect) is
## ~34 ms per chunk at the reference scale, so the old inline loop was 2 153 ms in one frame for a
## 1024-cell terrain - the default-on freeze users report above 512 cells. The main thread now only
## allocates the job dictionaries; the bake is kicked off in [method apply_navigation_results].
func bake_navigation_step(synchronous: bool = false) -> void:
	nav_due_msec = 0
	var final_map = host.get_final_map()
	if final_map == null:
		return
	var chunks = host.get_chunk_manager()
	if chunks == null:
		return
	if not synchronous and (nav_in_flight >= MAX_NAV_IN_FLIGHT or pipeline.has_nav_work()):
		# A bake is running, or the previous geometry group has not been collected yet.
		# `dispatch_navigation_jobs` abandons the group it replaces *and that group keeps running to
		# completion*, so dispatching on top of a live one is a work amplifier, not a queue: it turned
		# one 1024-chunk batch into ~500 abandoned two-job batches and made the frame loop 2.7x
		# slower. Wait for the slot instead, and re-arm so the queue continues.
		nav_due_msec = Time.get_ticks_msec() + maxi(int(host.navigation_debounce_ms), 50)
		return
	var grid = host.get_grid()
	var template: NavigationMesh = host.navigation_mesh_template
	var jobs: Array = []
	var truncated := false
	var dispatched: Dictionary = {}
	# Tiles already in flight when this call starts. `nav_in_flight` is incremented per claim below, so
	# reading it live next to `jobs.size()` (which is the same work) counted every job twice and a cap
	# of 6 admitted 3 (register IX18). One read before the loop is what makes the constant mean what
	# it says; the counter itself stays live, so `has_nav_work()` sees the batch as it grows.
	var in_flight_before := nav_in_flight
	for chunk in chunks.chunks.values():
		if not chunk.nav_dirty or chunk.heightmap == null:
			continue
		if not navigation_in_range(chunk):
			continue
		var tile = chunks.nav_tile_for(chunk, grid)
		if tile.baking or dispatched.has(tile.key):
			continue
		if not synchronous and in_flight_before + jobs.size() >= MAX_NAV_IN_FLIGHT:
			# Cap the *bakes*, not only the geometry jobs: each async bake is a full voxel
			# rasterisation on the navigation server (about a second at the reference scale), and
			# 1024 of them at once is what starved the renderer.
			truncated = true
			break
		# The tile is claimed here so a second call cannot queue it twice; `revision` is what lets a
		# result that arrives after the tile was invalidated be discarded (see below). Every member
		# chunk is cleared, not just the one that happened to be first in the loop.
		_claim_nav_tile(tile, chunks)
		dispatched[tile.key] = true
		nav_in_flight += 1
		jobs.append({
			"kind": ChunkJobs.JobKind.NAVIGATION,
			"key": tile.key,
			"revision": tile.revision,
			"chunk": tile,
			"grid": grid,
			"final_map": final_map,
			"nav_holes": host.get_navigation_hole_map(),
			"template": template,
			"nav_budget": host.navigation_triangle_budget,
		})
	if jobs.is_empty():
		return
	if synchronous or not host.use_multithreading:
		for job in jobs:
			var built := NavigationBuilder.make_job(job["chunk"], grid, final_map, job["nav_holes"],
				template, int(job["nav_budget"]))
			_commit_nav_geometry(job["key"], job["revision"], built.get("mesh"), built.get("geometry"), true)
		# The inline path finished every job before returning: nothing is in flight, so the cap that
		# was charged while claiming must be released or it would block the next bake forever.
		nav_in_flight = 0
		return
	_apply_worker_threads()
	pipeline.dispatch_navigation_jobs(jobs)
	if truncated:
		# More chunks are dirty than the cap allows: come back once a slot frees up.
		nav_due_msec = Time.get_ticks_msec() + maxi(int(host.navigation_debounce_ms), 50)

## Commit finished navigation geometry, at most one bake per budget window: the bake itself runs on
## the navigation server's own threads, so the frame cost here is one call.
func apply_navigation_results(budgeted: bool = true) -> void:
	if not pipeline.has_navigation_results():
		return
	var start := Time.get_ticks_usec()
	var budget_usec: int = int(host.chunk_apply_budget_ms) * 1000
	while pipeline.has_navigation_results():
		var result: Dictionary = pipeline.pop_navigation_result()
		_commit_nav_geometry(result["key"], result["revision"],
			result.get("nav_mesh"), result.get("nav_geometry"), false)
		if budgeted and budget_usec > 0 and Time.get_ticks_usec() - start >= budget_usec:
			break

## Claim a navigation tile for a bake: bump its revision and clear the dirty flag of every member
## chunk, so the loop does not queue the same tile again through a sibling.
func _claim_nav_tile(tile, chunks) -> void:
	tile.revision += 1
	tile.baking = true
	tile.dirty = false
	for chunk in chunks.chunks.values():
		if chunk.nav_dirty and chunks.nav_tile_for(chunk, host.get_grid()).key == tile.key:
			chunk.nav_dirty = false
			chunk.nav_baking = true

## Kick off the bake of one chunk's finished geometry, or drop it when the chunk was invalidated
## while the job was in flight (its `nav_revision` moved on), which is the cancellation rule for the
## navigation kind.
func _commit_nav_geometry(key: Vector2i, revision: int, mesh, geometry, synchronous: bool) -> void:
	var chunks = host.get_chunk_manager()
	var tile = chunks.nav_tiles.get(key) if chunks else null
	if tile == null or mesh == null or geometry == null or revision != tile.revision:
		if tile != null:
			tile.baking = false
		nav_in_flight = maxi(nav_in_flight - 1, 0)
		_release_nav_tile(tile, chunks, revision)
		return
	if synchronous or not host.use_multithreading:
		NavigationServer3D.bake_from_source_geometry_data(mesh, geometry)
		on_nav_baked(key, revision, mesh)
		return
	_nav_bake_start[key] = Time.get_ticks_usec()
	NavigationServer3D.bake_from_source_geometry_data_async(mesh, geometry,
		_nav_trampoline.bind(weakref(self), key, revision, mesh))

static func _nav_trampoline(ref: WeakRef, key: Vector2i, revision: int, mesh: NavigationMesh) -> void:
	var applier = ref.get_ref()
	if is_instance_valid(applier):
		applier.on_nav_baked(key, revision, mesh, true)

func on_nav_baked(key: Vector2i, revision: int, mesh: NavigationMesh, was_async: bool = false) -> void:
	if diagnostics:
		diagnostics.count("nav_bakes")
		var started = _nav_bake_start.get(key, 0)
		if started > 0:
			_nav_bake_start.erase(key)
			var ms := float(Time.get_ticks_usec() - started) / 1000.0
			diagnostics.set_last("nav_bake_last", int(ms))
			diagnostics.record("nav_bake_sum", int(ms))
	if was_async:
		nav_in_flight = maxi(nav_in_flight - 1, 0)
	# An async bake can land after the generator left the tree; touching the host then is a
	# use-after-free (DESIGN.md §14).
	if _detached:
		return
	var chunks = host.get_chunk_manager()
	var tile = chunks.nav_tiles.get(key) if chunks else null
	if tile == null:
		return
	tile.baking = false
	# The tile's members are released either way: their claim has been answered.
	_release_nav_tile(tile, chunks, revision, false)
	if revision != tile.revision or not host.navigation_enabled or not host.is_inside_tree():
		return
	# Remember what this mesh was built from for every member chunk, so a later LOD-only re-mesh does
	# not bake again.
	for chunk in chunks.chunks.values():
		if chunks.nav_tile_for(chunk, host.get_grid()).key == tile.key:
			chunk.nav_source_hash = chunk.image_hash
			chunk.nav_source_holes = chunk.holes_hash
			chunk.nav_source_valid = true
	if tile.region == null or not is_instance_valid(tile.region):
		tile.region = NavigationRegion3D.new()
		tile.region.name = "NavTile_%d_%d" % [key.x, key.y]
		# Internal: a region is Terrainy's own node, not scene content, so it must not look like a
		# user edit to the change tracking.
		tile.region.set_meta("terrainy_internal", true)
		chunks.get_root().add_child(tile.region, false, Node.INTERNAL_MODE_BACK)
		tile.region.position = tile.center_local(host.get_grid())
	tile.region.navigation_mesh = mesh
	navigation_baked.emit(mesh, key)
	if _nav_has_dirty(chunks):
		nav_due_msec = Time.get_ticks_msec() + host.navigation_debounce_ms

## Clear the claim flags of a tile's member chunks. [param dirty] re-marks them as needing a bake,
## which is what a cancelled or superseded bake has to leave behind.
func _release_nav_tile(tile, chunks, revision: int, dirty: bool = true) -> void:
	if tile == null or chunks == null:
		return
	var fresh: bool = revision == tile.revision
	for chunk in chunks.chunks.values():
		if chunks.nav_tile_for(chunk, host.get_grid()).key != tile.key:
			continue
		chunk.nav_baking = false
		if dirty and fresh:
			chunk.nav_dirty = true

## True when any chunk still waits for a navigation bake.
func _nav_has_dirty(chunks) -> bool:
	for chunk in chunks.chunks.values():
		if chunk.nav_dirty:
			return true
	return false

## Maximum navigation bakes in flight at once.
##
## Each async bake is a full voxel rasterisation on the navigation server. With one region per chunk a
## rebuild marked 1024 of them dirty at once, which saturated every core and starved the renderer - the
## cap of two was what made that survivable. Navigation is baked per tile now (4x4 chunks by default),
## so a full rebuild queues ~20 bakes: six keeps the server busy and the frames at ~12 ms mean, where
## two left the queue draining for 11 s longer (settle 35 s -> 24 s, mean frame 34 ms -> 12 ms).
const MAX_NAV_IN_FLIGHT := 6

## Physics-range reference (see [method _collision_reference]) and the frame it was taken in.
var _collision_ref: Vector3 = Vector3.ZERO
var _collision_ref_frame: int = -1

## Cancel in-flight navigation work and release the chunks it claimed.
##
## The pipeline cannot stop a WorkerThreadPool group, so `cancel_navigation_jobs` only abandons it -
## its results never arrive. Left alone, every claimed chunk keeps `nav_baking = true` and is skipped
## by [method bake_navigation_step] for the rest of the session, and `nav_in_flight` never returns to
## zero so [method is_baking_navigation] answers true forever.
func cancel_navigation_work() -> void:
	if pipeline == null:
		return
	pipeline.cancel_navigation_jobs()
	nav_in_flight = 0
	var chunks = host.get_chunk_manager() if host != null else null
	var released := 0
	if chunks != null:
		for chunk in chunks.chunks.values():
			if chunk.nav_baking:
				chunk.nav_baking = false
				chunk.nav_dirty = true
				released += 1
		for tile in chunks.nav_tiles.values():
			tile.baking = false
	if released > 0 and host != null and host.navigation_enabled:
		nav_due_msec = Time.get_ticks_msec() + maxi(int(host.navigation_debounce_ms), 50)

## Navigation meshes that exist (region key -> NavigationMesh). With tiling the keys are tile
## coordinates, one entry per region instead of one per chunk.
func navigation_meshes() -> Dictionary:
	var out := {}
	var chunks = host.get_chunk_manager()
	if chunks:
		for chunk in chunks.chunks.values():
			if chunk.nav_region and chunk.nav_region.navigation_mesh:
				out[chunk.key] = chunk.nav_region.navigation_mesh
		for key in chunks.nav_tiles:
			var tile = chunks.nav_tiles[key]
			if tile.region != null and is_instance_valid(tile.region) and tile.region.navigation_mesh:
				out[key] = tile.region.navigation_mesh
	return out

# --- LOD ------------------------------------------------------------------------------------

## LOD switch distances in meters, one per further level (each level halves the mesh resolution).
## With `lod_auto` the distances are derived from the world-space cell size and the camera
## projection: level n starts where one cell still covers `lod_pixel_error` pixels of the viewport.
## That is scale independent - the fixed meter distances of 0.x made every chunk of a 4 km terrain
## jump straight to the coarsest level and turned the terrain into countable triangles.
func lod_distances_for(camera: Camera3D) -> PackedFloat32Array:
	return lod.distances_for(camera, host.get_grid())

## Distance from [param point] (XZ) to the nearest point of the chunk rectangle.
static func _distance_to_bounds(bounds: Rect2, point: Vector2) -> float:
	var nearest := Vector2(
		clampf(point.x, bounds.position.x, bounds.end.x),
		clampf(point.y, bounds.position.y, bounds.end.y))
	return point.distance_to(nearest)

## Re-evaluate LOD targets and residency now and build everything the queue holds, ignoring the
## frame budget. The per-frame path is [method lod_step]; this entry point exists for tools and
## tests that need the switch to happen synchronously. [param now_msec] is the frame clock the level
## cooldown is measured against (-1 = read it).
func update_lod(now_msec: int = -1) -> void:
	lod_step(now_msec)
	drain()

# --- Scatter --------------------------------------------------------------------------------

func scatter_nodes() -> Array:
	var out: Array = []
	_collect_scatter(host, out)
	return out

func _collect_scatter(node: Node, out: Array) -> void:
	for child in node.get_children():
		if child is TerrainScatterNode:
			if child.enabled and child.visible:
				out.append(child)
		elif child is Node3D and not (child is TerrainPaintLayer):
			_collect_scatter(child, out)

## True when any chunk still carries scatter instances - the one case where an empty scatter-node list
## still leaves something to clean up (an instance whose node was deleted).
func _chunks_have_scatter(chunks) -> bool:
	for chunk in chunks.chunks.values():
		if not chunk.scatter.is_empty():
			return true
	return false

func queue_chunk_scatter(chunk) -> void:
	if not scatter_queue.has(chunk.key):
		scatter_queue.append(chunk.key)

## Scatter waits for the material.
##
## Trees are the most visible thing in a scene, and they used to land while the surface was still
## shaded with the pre-palette material - grey ground with trees on it, which reads as placeholder junk
## and buries the one thing the progressive build is for (the terrain looking finished early). The
## queue keeps its items and drains once the rebuild's chunks are applied and the palette is on the
## ground, which is the same moment the colours appear.
func scatter_gate_open() -> bool:
	if host == null:
		return true
	if host.is_rebuilding_meshes():
		return false
	return not host.is_material_pending()

func process_scatter_queue(unbudgeted: bool = false) -> void:
	if not unbudgeted and not scatter_gate_open():
		return
	var final_map = host.get_final_map()
	var chunks = host.get_chunk_manager()
	if final_map == null or chunks == null:
		return
	var scatters := scatter_nodes()
	# A terrain with no scatter nodes has nothing to place, but a rebuild still marks every chunk
	# dirty and the loop below then calls refresh_chunk() for each of them - on a contended frame that
	# measured 21.5 ms at 1024 cells for work that cannot produce a single instance (RESULTS.md §6).
	# One pass with an empty-dictionary test replaces it.
	if scatters.is_empty() and not _chunks_have_scatter(chunks):
		scatter_dirty_all = false
		scatter_queue.clear()
		return
	if scatter_dirty_all:
		scatter_dirty_all = false
		scatter_queue.clear()
		for key in chunks.chunks.keys():
			scatter_queue.append(key)
	while not scatter_queue.is_empty():
		var unit_start := Time.get_ticks_usec()
		if diagnostics:
			diagnostics.count("scatter_refreshes")
		var item = scatter_queue.pop_front()
		if item is int:
			# A scatter node changed: every chunk refreshes that node only.
			var node := instance_from_id(item) as TerrainScatterNode
			for chunk in chunks.chunks.values():
				ScatterBuilder.refresh_chunk(host, chunk, [node] if node and scatters.has(node) else [],
					host.get_grid(), final_map, host.get_hole_map(), item)
		else:
			var chunk = chunks.chunks.get(item)
			# A streamed-out chunk has no instances to refresh.
			if chunk and chunk.streamed_in:
				# Same heightmap, same holes, no scatter edit: the instances on the chunk are still
				# correct. A rebuild queued every chunk twice (once from the commit, once from the
				# dirty-all expansion) and the placement pass cost more than the compose.
				var want := hash([chunk.image_hash, chunk.holes_hash, host.get_scatter_epoch(),
					host.placement_key()])
				if chunk.scatter_hash == want and chunk.scatter.size() > 0:
					if diagnostics:
						diagnostics.count("scatter_skipped")
				else:
					chunk.scatter_hash = want
					ScatterBuilder.refresh_chunk(host, chunk, scatters, host.get_grid(), final_map, host.get_hole_map())
		scheduler.spend(float(Time.get_ticks_usec() - unit_start) / 1000.0)
		if not unbudgeted and not scheduler.can_spend():
			break
