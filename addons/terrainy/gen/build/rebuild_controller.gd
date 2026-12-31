extends RefCounted

## Rebuild orchestration: debounce, the compose worker task, and stages 2-6 of the pipeline.
##
## Extracted from TerrainGenerator. It owns the rebuild lifecycle (request → plan scan → worker
## task → result) and the compose job itself; the host owns the commit step (`apply_composition`),
## which writes the result into the node's composition state and hands stage 7 to ChunkApplier.
##
## The host is duck-typed (a TerrainGenerator) and must provide:
##
##   properties: texture_layers, base_height, min_height, max_height, noise_seed,
##               preview_isolate_node,
##               use_multithreading, paint_layer_grid
##   methods:    get_grid(), get_terrain_world_rect(), composition_context(grid, palette, owned),
##               get_procedural_map(), get_eval_cache(), get_unit_weights(),
##               get_compose_signature(), get_paint_signature(),
##               set_palette(palette, owned, capture), apply_composition(job)
##
## It emits:
##
##   compose_reused(plan)   nothing that shapes the terrain changed; the host commits the new
##                          plan and refreshes the material without a compose
##   build_failed(message)  the host re-emits terrain_build_failed

const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const HeightRange = preload("res://addons/terrainy/gen/eval/height_range.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const PaintStage = preload("res://addons/terrainy/gen/paint/paint_stage.gd")
const ControlMaps = preload("res://addons/terrainy/gen/build/control_maps.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const DirtyRect = preload("res://addons/terrainy/gen/eval/dirty_rect.gd")
const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const HMap = preload("res://addons/terrainy/gen/eval/hmap.gd")

const EDITOR_DEBOUNCE_MS := 150

signal compose_reused(plan)
signal build_failed(message: String)

var host = null
var diagnostics = null

var job: Dictionary = {}
var task_id: int = -1
var requested: bool = false
var due_msec: int = 0
## A layout change (chunk_size) forces a recompose even when the signatures match.
var layout_dirty: bool = true
var rebuild_id: int = 0

func _init(p_host) -> void:
	host = p_host

# --- Lifecycle ------------------------------------------------------------------------------

## Queue a rebuild, debounced in the editor so dragging a slider does not compose per frame.
func request(immediate: bool = false) -> void:
	requested = true
	var delay := EDITOR_DEBOUNCE_MS if Engine.is_editor_hint() and not immediate else 0
	due_msec = Time.get_ticks_msec() + delay
	host.set_process(true)

## One main-thread step: publish a finished task, then start the queued one when it is due.
func process(now_msec: int) -> void:
	poll_task()
	if requested and task_id < 0 and job.is_empty() and now_msec >= due_msec:
		requested = false
		start()

func is_rebuilding() -> bool:
	return requested or task_id >= 0 or not job.is_empty()

## Rebuild synchronously (bakes, tests, tools): composes on the calling thread. The host drains
## stage 7 afterwards.
func rebuild_now() -> void:
	wait_for_task()
	requested = false
	start(true)
	wait_for_task()
	poll_task()

func wait_for_task() -> void:
	if task_id >= 0:
		WorkerThreadPool.wait_for_task_completion(task_id)

## Forget the compose task without waiting for it. Teardown only.
##
## `WorkerThreadPool` cannot cancel a task, and waiting for it blocks the main thread for the rest
## of a compose - 11-12 s at 4096 cells, which is the "reload Godot and it freezes" report. The task
## touches only the job dictionary and the immutable plan/grid snapshots (never the host) and
## `poll_task` is not called again, so its result is simply never published. The dictionary stays
## alive through the bound reference the task holds.
func abandon_task() -> void:
	task_id = -1
	job = {}
	requested = false

func poll_task() -> void:
	if job.is_empty():
		return
	if task_id >= 0:
		if not WorkerThreadPool.is_task_completed(task_id):
			return
		WorkerThreadPool.wait_for_task_completion(task_id)
		task_id = -1
	var finished := job
	job = {}
	if not finished.has("result"):
		var msg := "terrainy: composition failed (rebuild #%d)" % finished["rebuild_id"]
		push_error(msg)
		build_failed.emit(msg)
		return
	host.apply_composition(finished)
	# The job still holds the previous terrain's maps (a dirty-rect job's `prev`) and the worker's
	# intermediates; dropping the last reference here would free them in this frame.
	release_later([finished])
	finished = {}

# --- Plan scan and job construction ---------------------------------------------------------

func start(synchronous: bool = false) -> void:
	rebuild_id += 1
	diagnostics.begin_rebuild(rebuild_id)
	# `paint_used` is per rebuild: one GPU stamp must not report "used" for the rest of the session.
	if host._paint != null:
		host._paint.gpu_stamps = 0
	var t0 := Time.get_ticks_msec()
	var grid = host.get_grid()
	var palette: Array = []
	for layer in host.texture_layers:
		palette.append(layer)
	# PlanBuilder appends contribution-owned palette indices into this array (shared by
	# reference), so it must be the same array capture_palette() then reads.
	var owned: Array = []
	var plan = PlanBuilder.build(host, host.composition_context(grid, palette, owned))
	var gen_y: float = host.global_position.y if host.is_inside_tree() else host.position.y
	var palette_capture: Array = MaterialBuilder.capture_palette(palette, owned, gen_y)
	host.set_palette(palette, owned, palette_capture)
	diagnostics.record("plan", Time.get_ticks_msec() - t0)
	diagnostics.count("units", plan.unit_count)
	# Everything that shapes the composite besides the plan. A dirty-rect compose needs it unchanged:
	# the previous composite is only a valid base when only the plan moved.
	var env_sig := "%s|%s|%s|%s|%s" % [
		var_to_str(grid.signature()), var_to_str(host.base_height), var_to_str(host.min_height),
		var_to_str(host.max_height), var_to_str(gen_y) ]
	var compose_sig: String = env_sig + "|" + plan.signature
	var paint_parts := PackedStringArray()
	for layer in plan.paint_layers:
		paint_parts.append(layer["signature"])
	var paint_rest := "|holes:" + str(plan.holes.map(func(h): return h["signature"])) \
		+ "|palette:" + var_to_str(palette_capture) + "|pg:%d" % host.paint_layer_grid \
		+ "|array:%d" % host.texture_array_size
	var paint_sig := ",".join(paint_parts) + paint_rest
	# The same, with each layer's data revision taken out (`uid:kind:revision:settings`): equal when
	# the paint changed only by strokes, which the host tracks as a grid rect.
	var struct_parts := PackedStringArray()
	for part in paint_parts:
		var f := part.split(":", true, 3)
		struct_parts.append(part if f.size() < 4 else "%s:%s:%s" % [f[0], f[1], f[3]])
	var paint_struct_sig := ",".join(struct_parts) + paint_rest
	var procedural = host.get_procedural_map()
	var reuse_procedural: bool = compose_sig == host.get_compose_signature() and procedural != null
	if reuse_procedural and paint_sig == host.get_paint_signature() and not layout_dirty:
		# Nothing that shapes the terrain changed (e.g. a scatter or material-only edit).
		diagnostics.count("compose_reused")
		compose_reused.emit(plan)
		return
	# Field snapshot signatures do not include the grid, so maps evaluated on a different grid
	# must not be reused (they are in that grid's sample coordinates).
	var same_grid: bool = var_to_str(grid.signature()) == host.get_eval_grid_signature()
	var eval_cache: Dictionary = host.get_eval_cache() if same_grid else {}
	# Per-chunk region rects for the dirty detection (DESIGN.md §4.8). Hashing every chunk's region
	# on the main thread cost 11-13 ms at 1024 cells and ~48 ms at 2048, inside the commit frame; the
	# worker has the composed map anyway, so it hashes the regions while it is there. A plain
	# `{key: Rect2i}` snapshot, copied here, is all the worker gets - it never sees a chunk object.
	# Derived from the grid, not from the live chunks: on the first rebuild no chunk exists yet, so the
	# worker returned no hashes and the commit fell back to hashing every region on the main thread.
	var hash_rects: Dictionary = ChunkManager.predicted_rects(grid, host.chunk_size)
	# Dirty-rect compose (design §4.1): only the plan changed, and the previous results it splices
	# into are all there. [DirtyRect] decides whether the window is worth it; empty = full compose.
	var dirty_window := {}
	# Strokes since the last commit: the paint may differ from the committed one by data revisions
	# only, inside a rect the host tracked. Anything else about the paint changed means a full run.
	var paint_ok: bool = paint_sig == host.get_paint_signature()
	var paint_rect := Rect2i()
	if not paint_ok and host.has_method("paint_dirty_state"):
		var st: Dictionary = host.paint_dirty_state()
		if bool(st["valid"]) and String(st["struct"]) == paint_struct_sig and (st["rect"] as Rect2i).has_area():
			paint_ok = true
			paint_rect = (st["rect"] as Rect2i).intersection(grid.full_rect())
	if bool(host.get("use_dirty_rect_compose")) and same_grid and paint_ok and not layout_dirty \
			and procedural != null and host.get_final_map() != null and host.get_plan() != null \
			and host.get_compose_signature().begins_with(env_sig + "|"):
		if not reuse_procedural:
			dirty_window = DirtyRect.plan_window(host.get_plan(), plan, grid, DirtyRect.MAX_WINDOW_SHARE,
				paint_rect)
		elif paint_rect.has_area():
			# Only strokes: the composite stands as it is; the painted map, the planes and the hashes
			# are redone over the stroked rect (the worker grows it by the paint stage's reach).
			dirty_window = {"dirty": paint_rect, "exact": paint_rect, "window": paint_rect, "halo": 0}
	diagnostics.count("dirty_rect_composes" if not dirty_window.is_empty() else "full_composes")
	var new_job := {
		"plan": plan, "grid": grid, "base_height": host.base_height, "min_height": host.min_height,
		"max_height": host.max_height, "previous_cache": eval_cache, "reuse_procedural": reuse_procedural,
		"procedural": procedural if reuse_procedural else null,
		"unit_weights": host.get_unit_weights() if reuse_procedural else {},
		"world": host.get_terrain_world_rect(), "palette": palette_capture, "paint_grid": host.paint_layer_grid,
		"texture_array_size": host.texture_array_size,
		"generator_y": gen_y, "compose_sig": compose_sig, "paint_sig": paint_sig,
		"paint_epoch": host.get_paint_epoch(), "rebuild_id": rebuild_id,
		"hash_rects": hash_rects,
		# Pool budget the compose hands to its own passes (field evaluation, blends, modifiers).
		"worker_threads": host.compose_worker_threads(),
		"dirty": dirty_window,
		"paint_struct_sig": paint_struct_sig,
	}
	if not dirty_window.is_empty():
		# Read-only references to the committed results. The main thread never writes these objects
		# in place while a compose runs, except `_final` (a paint stroke pastes into it) -- the job
		# holds its buffer, so such a write copies on the main thread and leaves this one intact; the
		# commit then drops the job anyway (`paint_epoch`).
		var planes: Dictionary = host.get_planes()
		new_job["prev"] = {
			"procedural": procedural, "final_data": host.get_final_map().data,
			"final_rect": host.get_final_map().rect, "unit_weights": host.get_unit_weights(),
			"plane_size": int(planes.get("size", -1)), "claims": (planes.get("claims", []) as Array).size(),
			"has_modulation": bool(planes.get("has_modulation", false)),
			"modulation": (planes.get("modulation", []) as Array).size(),
			"chunk_hashes": _committed_hashes(),
		}
	var threaded: bool = host.use_multithreading and not synchronous
	job = new_job
	if threaded:
		task_id = WorkerThreadPool.add_task(run_compose_job.bind(job), false, "terrainy compose")
	else:
		run_compose_job(job)
		poll_task()

## Drop [param items] on a pool thread. Freeing a full-grid map is a few ms of the frame that drops
## its last reference (5.8 ms per 4097² hole mask, measured); a commit replaces a dozen of them.
## The caller must hold no other reference: whatever this array owns alone is freed off the frame.
static func release_later(items: Array) -> void:
	if items.is_empty():
		return
	WorkerThreadPool.add_task(func() -> void: items.clear(), false, "terrainy release")

## `{key: [image_hash, holes_hash, sample_rect]}` of every chunk whose hashes describe the
## committed terrain -- what a dirty-rect compose reuses for the chunks it cannot have changed.
func _committed_hashes() -> Dictionary:
	var out := {}
	var manager = host.get_chunk_manager()
	if manager == null:
		return out
	for chunk in manager.chunks.values():
		if chunk.hashes_valid:
			out[chunk.key] = [chunk.image_hash, chunk.holes_hash, chunk.sample_rect]
	return out

# --- Stages 2-6 -----------------------------------------------------------------------------

## Merge the composer's own stage timings into the worker's stage timings, so the rebuild report says
## *which* pass of a 10 s compose is the expensive one instead of reporting one opaque number.
static func _compose_timings(compose_ms: int, paint_ms: int, controls_ms: int, phases: Dictionary) -> Dictionary:
	var out := {"compose": compose_ms, "paint": paint_ms, "controls": controls_ms}
	for key in phases:
		# Field sizes are logged in megasamples; keep the fraction instead of truncating to 0.
		out["compose_" + str(key)] = int(phases[key]) if float(phases[key]) >= 1.0 else 1
	return out

## Worker safe: only touches the job dictionary and the immutable plan snapshots.
static func run_compose_job(job: Dictionary) -> void:
	var t0 := Time.get_ticks_msec()
	var grid = job["grid"]
	var plan = job["plan"]
	var procedural
	var unit_weights: Dictionary
	var cache: Dictionary
	var dirty: Dictionary = job.get("dirty", {})
	var window: Rect2i = dirty.get("window", Rect2i())
	if job["reuse_procedural"]:
		procedural = job["procedural"]
		unit_weights = job["unit_weights"]
		cache = job["previous_cache"]
	else:
		var composer := Composer.new()
		composer.previous_cache = job["previous_cache"]
		composer.worker_threads = int(job.get("worker_threads", 1))
		composer.window = window
		procedural = composer.compose(plan, grid, job["base_height"], job["min_height"], job["max_height"])
		job["compose_phases"] = composer.phase_ms.duplicate()
		if composer.failed and composer.worker_threads > 1:
			# A banded pass did not finish. Retry once with every pass inline: the same code paths,
			# no threads, so a failure that came from the split cannot repeat -- and the second
			# result is what the compose publishes.
			push_error("[Terrainy] compose failed on %d worker threads: retrying inline" % composer.worker_threads)
			composer = Composer.new()
			composer.previous_cache = job["previous_cache"]
			composer.worker_threads = 1
			composer.window = window
			job["retried_inline"] = true
			procedural = composer.compose(plan, grid, job["base_height"], job["min_height"], job["max_height"])
		unit_weights = composer.unit_weights
		cache = composer.cache
		job["evaluated"] = composer.evaluated
		job["reused"] = composer.reused
		if composer.failed:
			# Fail closed, even after the inline retry: no result means the commit is skipped
			# whole (poll_task reports the failure, build_failed is emitted) and the previous
			# terrain, its evaluation cache and its meshes stay exactly as they were. A
			# half-written map must never become the terrain or the next rebuild's _eval_cache.
			job["failed"] = true
			return
		if not dirty.is_empty():
			# The window composite and weights are exact over the dirty "exact" rect; splice that part
			# into the previous full results (design §4.1).
			var prev: Dictionary = job["prev"]
			var exact: Rect2i = dirty["exact"]
			# `paste` builds a new buffer, so the committed map is only read: no copy before it.
			var whole = HMap.new(Rect2i())
			whole.rect = prev["procedural"].rect
			whole.data = prev["procedural"].data
			whole.paste(procedural.extract(exact))
			procedural = whole
			unit_weights = splice_weights(prev["unit_weights"], unit_weights, composer.full_rects, exact, plan)
	var t1 := Time.get_ticks_msec()
	var world: Rect2 = job["world"]
	var final_map
	# The part of the final map this job recomputes: all of it, or (dirty-rect compose) the exact rect
	# grown by the paint stage's own reach -- a SMOOTH paint layer carries the change that far.
	var final_rect: Rect2i = grid.full_rect()
	if not dirty.is_empty():
		final_rect = (dirty["exact"] as Rect2i)
		if PaintStage.has_height_layers(plan.paint_layers):
			final_rect = final_rect.grow(PaintStage.margin_for(plan.paint_layers, grid))
		final_rect = final_rect.intersection(grid.full_rect())
	if not dirty.is_empty() and PaintStage.has_height_layers(plan.paint_layers):
		# The previous final map outside the region is still the painted, clamped terrain: repaint and
		# clamp the region exactly like the full pass does, and paste it in.
		var region = PaintStage.apply_region(procedural, grid, plan.paint_layers, final_rect, world)
		var lo_r: float = job.get("min_height", -INF)
		var hi_r: float = job.get("max_height", INF)
		if lo_r > -INF or hi_r < INF:
			var band_r: Vector2 = HeightRange.normalised(lo_r, hi_r)
			var rd: PackedFloat32Array = region.data
			for i in rd.size():
				rd[i] = clampf(rd[i], band_r.x, band_r.y)
			region.data = rd
		var prev_final: Dictionary = job["prev"]
		final_map = HMap.new(Rect2i())
		final_map.rect = prev_final["final_rect"]
		final_map.data = prev_final["final_data"]
		final_map.paste(region)
	elif PaintStage.has_height_layers(plan.paint_layers):
		final_map = PaintStage.apply_region(procedural, grid, plan.paint_layers, grid.full_rect(), world)
		# The compose clamp runs before the paint stage, so a height stroke could leave the surface
		# outside [min_height, max_height] (a 4 m raise under a 2 m ceiling reached 6 m). Clamp the
		# painted map too, banded exactly like the compose clamp so a big grid stays cheap.
		var lo: float = job.get("min_height", -INF)
		var hi: float = job.get("max_height", INF)
		if lo > -INF or hi < INF:
			var clamper := Composer.new()
			clamper.worker_threads = int(job.get("worker_threads", 1))
			# Geometry from the map itself: the painted map's rect and its buffer are not always the
			# same shape (the paint stage returns a clipped sub-map), and an over-long row count would
			# run off the end of the buffer.
			var width: int = maxi(final_map.rect.size.x, 1)
			var rows: int = mini(final_map.rect.size.y, int(final_map.data.size() / width))
			if rows > 0:
				# The same reading of the pair the compose clamp and the clamp modifier take
				# ([HeightRange]): a painted map must not resolve a swapped range differently from
				# the compose that produced it.
				var band: Vector2 = HeightRange.normalised(lo, hi)
				var clamped: PackedFloat32Array = clamper._clamp_rows(final_map.data, width, rows,
					band.x, band.y)
				if clamped.is_empty():
					# The banded clamp did not finish: publish nothing rather than a surface outside
					# the band the author set.
					push_error("[Terrainy] the paint-stage clamp did not finish: no result")
					job["failed"] = true
					return
				final_map.data = clamped
	else:
		final_map = procedural.duplicate_map()
	# The Image the chunk workers slice is built here, in the worker, instead of on the main
	# thread when the result is committed (a full-grid float -> byte copy).
	var final_image: Image = final_map.to_image()
	var t2 := Time.get_ticks_msec()
	var holes = compute_holes(plan.holes, final_map, grid, job["generator_y"], false)
	var nav_holes = compute_holes(plan.holes, final_map, grid, job["generator_y"], true)
	# Per-chunk region hashes for the commit's dirty detection (DESIGN.md §4.8). Same call the main
	# thread used (`HMap.extract(rect).data`), so the values - and therefore the dirty decisions -
	# are identical; only the thread changed. `[image_hash, holes_hash, rect]`: the rect travels
	# with the hash so the commit can refuse a hash for a chunk whose rect has moved since.
	var hash_rects: Dictionary = job.get("hash_rects", {})
	# A dirty-rect compose changed nothing outside `final_rect`: a chunk that does not touch it keeps
	# its committed hashes (same rect, same buffers, same values), so only the touching ones are hashed.
	var reuse_hashes: Dictionary = {}
	if not dirty.is_empty():
		var touched := final_rect.grow(1)
		var prev_hashes: Dictionary = job["prev"].get("chunk_hashes", {})
		var to_hash := {}
		for key in hash_rects:
			var r: Rect2i = hash_rects[key]
			var entry = prev_hashes.get(key)
			if not r.intersects(touched) and entry is Array and entry.size() == 3 and entry[2] == r:
				reuse_hashes[key] = entry
			else:
				to_hash[key] = r
		hash_rects = to_hash
	var chunk_hashes := chunk_region_hashes(hash_rects, final_map.data, final_map.rect,
		holes.data if holes != null else PackedFloat32Array(), holes.rect if holes != null else Rect2i(),
		holes != null, int(job.get("worker_threads", 1)))
	chunk_hashes.merge(reuse_hashes)
	var units: Array = []
	for unit in plan.all_units():
		if not unit.contributions.is_empty():
			units.append({"node_id": unit.node_id, "contributions": unit.contributions})
	var planes = null
	var planes_patch = null
	if not dirty.is_empty():
		planes_patch = control_patch(job, grid, world, final_map, units, unit_weights, plan.paint_layers,
			final_rect)
	if planes_patch == null:
		planes = ControlMaps.build(grid, world, final_map, units, unit_weights, plan.paint_layers,
			job["palette"], job["paint_grid"], -1, Rect2i(), int(job.get("texture_array_size", 0)),
			int(job.get("worker_threads", 1)))
		planes["units"] = units
	var t3 := Time.get_ticks_msec()
	job["result"] = {
		"procedural": procedural, "final": final_map, "final_image": final_image,
		"holes": holes, "nav_holes": nav_holes, "chunk_hashes": chunk_hashes,
		"planes": planes, "planes_patch": planes_patch, "unit_weights": unit_weights, "cache": cache,
		"timings": _compose_timings(t1 - t0, t2 - t1, t3 - t2, job.get("compose_phases", {})),
	}

## The full unit weight maps of a dirty-rect compose: the previous maps, with the part inside
## [param exact] taken from the window compose's maps. [param full_rects] (from the composer) is the
## rect each map has in a full compose; outside [param exact] nothing an edit touched can differ, so
## the previous values stand -- and a unit that is new or changed lies inside [param exact] whole.
## The weight-scale meta always comes from this compose. A unit of [param plan] the window compose
## never reached (it sits in a group with nothing inside the window) is unchanged whole and keeps
## its previous map.
static func splice_weights(prev: Dictionary, window: Dictionary, full_rects: Dictionary,
		exact: Rect2i, plan = null) -> Dictionary:
	var out := {}
	if plan != null:
		for unit in plan.all_units():
			if not window.has(unit.node_id) and prev.has(unit.node_id):
				out[unit.node_id] = prev[unit.node_id]
	for id in window:
		var win = window[id]
		var full: Rect2i = full_rects.get(id, win.rect)
		var scale = win.get_meta(HMap.WEIGHT_SCALE_META) if win.has_meta(HMap.WEIGHT_SCALE_META) else null
		var m = HMap.new(Rect2i())
		m.rect = full
		var old = prev.get(id)
		var part: Rect2i = full.intersection(exact).intersection(win.rect)
		if full.size.x <= 0 or full.size.y <= 0:
			m.rect = Rect2i()
		elif old != null and old.rect == full and (part.size.x <= 0 or part.size.y <= 0):
			m.data = old.data
		else:
			if old != null and old.rect == full:
				# Shared until the paste below, which builds a new buffer (the old map is only read).
				m.data = old.data
			else:
				var zeros := PackedFloat32Array()
				zeros.resize(full.size.x * full.size.y)
				m.data = zeros
				if old != null:
					m.paste(old)
			if part.size.x > 0 and part.size.y > 0:
				m.paste(win.extract(part))
		if scale != null:
			m.set_meta(HMap.WEIGHT_SCALE_META, scale)
		out[id] = m
	return out

## Control planes for a dirty-rect compose: the claim pixels and modulation rows that can see
## [param final_rect] (grown by the two samples a gate or a bilinear read reaches), built by the same
## code as the full planes and blitted into them at commit. Null when the previous planes have a
## different shape (size, palette, modulation present or not): then the full build runs.
static func control_patch(job: Dictionary, grid, world: Rect2, final_map, units: Array,
		unit_weights: Dictionary, paint_layers: Array, final_rect: Rect2i):
	var prev: Dictionary = job["prev"]
	var palette: Array = job["palette"]
	var array_size := int(job.get("texture_array_size", 0))
	var paint_grid: int = job["paint_grid"]
	var threads := int(job.get("worker_threads", 1))
	var size := ControlMaps.plane_size_for(grid, paint_layers, palette.size(), paint_grid, array_size)
	if size != int(prev["plane_size"]) or palette.size() != int(prev["claims"]):
		return null
	var reach := final_rect.grow(2).intersection(grid.full_rect())
	var mod := ControlMaps.modulation_rows(grid, final_map, units, unit_weights, palette,
		reach.position.y, reach.end.y, threads, reach.position.x, reach.end.x)
	if bool(mod["has_modulation"]) != bool(prev["has_modulation"]):
		return null
	if bool(mod["has_modulation"]) and int(prev["modulation"]) != palette.size():
		return null
	var wr := Rect2(grid.origin + Vector2(reach.position) * grid.cell, Vector2(reach.size) * grid.cell)
	var px := world.size.x / float(size)
	var region := Rect2i(Vector2i(((wr.position - world.position) / px).floor()) - Vector2i(2, 2),
		Vector2i((wr.size / px).ceil()) + Vector2i(5, 5))
	var part := ControlMaps.build(grid, world, final_map, units, unit_weights, paint_layers, palette,
		paint_grid, size, region, array_size, threads)
	return {
		"region": part["region"], "claims": part["claims"], "has_claims": part["has_claims"],
		"modulation": mod, "units": units, "size": size,
	}

## `{key: [image_hash, holes_hash, rect]}` for every rect in [param hash_rects], in its key order.
## The hashed buffers are exactly what `HMap.extract(rect).data` returns ([method region_data]), so
## the values are unchanged; the chunks are spread over [param threads] bands. The bands only read
## packed arrays -- no object call, which would serialise them on the engine.
static func chunk_region_hashes(hash_rects: Dictionary, data: PackedFloat32Array, rect: Rect2i,
		hole_data: PackedFloat32Array, hole_rect: Rect2i, has_holes: bool, threads: int) -> Dictionary:
	var keys: Array = hash_rects.keys()
	var count := keys.size()
	var hash_one := func(i: int) -> Array:
		var r: Rect2i = hash_rects[keys[i]]
		return [
			hash(region_data(data, rect, r)),
			hash(region_data(hole_data, hole_rect, r)) if has_holes else 0,
			r,
		]
	var groups := clampi(threads * 4, 1, maxi(count, 1))
	var slots: Array = []
	if threads > 1 and count > 1:
		slots = BandTask.run_item_slots(threads, groups, func(g: int) -> Array:
			var out: Array = []
			var i := g
			while i < count:
				out.append(hash_one.call(i))
				i += groups
			return out)
	var entries: Array = []
	entries.resize(count)
	if slots.size() == groups and not slots.has(null):
		for g in groups:
			var part: Array = slots[g]
			for j in part.size():
				entries[g + j * groups] = part[j]
	else:
		for i in count:
			entries[i] = hash_one.call(i)
	var out := {}
	for i in count:
		out[keys[i]] = entries[i]
	return out

## The buffer `HMap.extract(sub).data` returns for a map with [param data] over [param rect], built
## from the packed array alone (same clip, same full-map shortcut, same row slices).
static func region_data(data: PackedFloat32Array, rect: Rect2i, sub: Rect2i) -> PackedFloat32Array:
	var clipped := rect.intersection(sub)
	if clipped.size.x <= 0 or clipped.size.y <= 0:
		return PackedFloat32Array()
	if clipped == rect:
		return data.duplicate()
	var w := rect.size.x
	var ow := clipped.size.x
	var buf := PackedFloat32Array()
	for y in clipped.size.y:
		var src := (clipped.position.y + y - rect.position.y) * w + (clipped.position.x - rect.position.x)
		buf.append_array(data.slice(src, src + ow))
	return buf

## Hole masks (1 = hole) over the full grid, or null when no hole carves anything.
static func compute_holes(holes: Array, final_map, grid, generator_y: float, navigation_only: bool):
	var mask = null
	for snap in holes:
		if navigation_only and not snap["punches_navigation"]:
			continue
		var rect: Rect2i = grid.rect_for_world(snap["bounds"], 1)
		if rect.size.x <= 0 or rect.size.y <= 0:
			continue
		if mask == null:
			mask = HMap.new(grid.full_rect())
		var md: PackedFloat32Array = mask.data
		for y in rect.size.y:
			var gy := rect.position.y + y
			var wz: float = grid.origin.y + gy * grid.cell
			for x in rect.size.x:
				var gx := rect.position.x + x
				var i: int = gy * grid.samples + gx
				var world := Vector3(grid.origin.x + gx * grid.cell, generator_y + final_map.data[i], wz)
				if TerrainHoleNode.snapshot_contains(snap, world):
					md[i] = 1.0
	return mask
