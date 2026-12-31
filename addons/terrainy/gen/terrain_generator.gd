@tool
@icon("res://addons/terrainy/icons/generator.svg")
class_name TerrainGenerator
extends "res://addons/terrainy/gen/terrain_settings.gd"

## Root of a Terrainy 2 terrain: owns the composition tree below it, the rebuild pipeline and
## the output (chunk meshes, collision, navigation, material, scatter).
##
## Pipeline (see docs/terrainy2-design.md §4):
##   1 plan scan -> 2 field eval -> 3 compose -> 4 Global pass -> 5 paint -> 6 control maps
##   -> 7 dirty chunks (mesh + LOD, collision, navigation, scatter)
## Stages 1 and 7 run on the main thread; stages 2-6 run as one worker task (or inline when
## use_multithreading is off). Finished chunks are applied under chunk_apply_budget_ms per
## frame, so generation never blocks the editor or the game for longer than the budget.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const PaintController = preload("res://addons/terrainy/gen/paint/paint_controller.gd")
const PaintPatcher = preload("res://addons/terrainy/gen/paint/paint_patcher.gd")
const TerrainState = preload("res://addons/terrainy/gen/build/terrain_state.gd")
const TerrainQueries = preload("res://addons/terrainy/gen/terrain_queries.gd")
const CompositionCommit = preload("res://addons/terrainy/gen/build/composition_commit.gd")
const ScatterTracker = preload("res://addons/terrainy/gen/build/scatter_tracker.gd")
const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")
const ChunkApplier = preload("res://addons/terrainy/gen/build/chunk_applier.gd")
const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const Diagnostics = preload("res://addons/terrainy/gen/build/diagnostics.gd")
const BakeExporter = preload("res://addons/terrainy/gen/build/bake_exporter.gd")
const GpuPaint = preload("res://addons/terrainy/gen/build/gpu/gpu_paint.gd")

## How long teardown waits for worker groups *after* cancelling them. Cancelling first (see
## [method _exit_tree]) is what makes this short: the groups' results are detached and the wait only
## covers the tail of a job already running. 1500 ms is long enough for one chunk-sized unit and
## short enough that reloading a scene with a rebuild in flight does not look like a hang; the old
## 5000 ms was spent twice (wait + shutdown) before anything was cancelled, which is the reload
## freeze users report.
const TEARDOWN_WAIT_MS := 1500

## Fired per applied dirty region (one chunk's world AABB, generator space -> world).
signal terrain_region_updated(aabb: AABB)
signal paint_layers_changed
signal navigation_mesh_baked(navigation_mesh: NavigationMesh, chunk: Vector2i)
signal terrain_build_failed(message: String)
## The terrain has collision for its whole surface, and that collision is the composed terrain.
##
## Fired once per build cycle: shortly after the first build applied its chunk shapes, and again
## after a rebuild that changed the chunk layout ([member terrain_resolution], [member terrain_size]
## or [member chunk_size]) - a resize makes the terrain a different world, so
## a body has to be placed again. A rebuild that keeps the layout (a paint stroke, a field edit, an
## LOD change) does not fire it: the collision under you stays valid, it just gets newer heights.
##
## Gameplay that drops a body in at scene start should hold it until this fires.
signal terrain_ready
## Editor hook: terrain_size / paint_layer_grid changed while paint layers hold data. The
## plugin answers with resample_paint_layers() or by reverting the property. Without a
## listener the layers are resampled bilinearly right away.
signal paint_resample_requested(old_size: float, new_size: float, old_grid: int, new_grid: int)

# --- Parts ----------------------------------------------------------------------------------

## The committed terrain; see [TerrainState].
var _state = TerrainState.new()
var _queries = null
var _commit = null
var _patcher = null
var _scatter = null
var _ready_done: bool = false
var _built_once: bool = false
var _chunks = null
var _material_builder = null
var _diagnostics = null
var _last_rebuild_report: String = ""
var _paint = null
var _applier = null
var _rebuild = null
## Latched [signal terrain_ready] state: set when the build applied its chunk shapes, cleared when the
## chunk layout changed (a resize), because then the shapes describe a terrain that no longer exists.
var _terrain_ready: bool = false
## Main-thread microseconds the last terrain step took, and the worst one since the last reset.
## Written by ChunkApplier.process(); surfaced through get_diagnostics() so a game (or a benchmark)
## can assert that the frame budget is actually being respected.
var _frame_work_last_us: int = 0
var _frame_work_peak_us: int = 0

func _init() -> void:
	if paint_section.is_empty():
		paint_section = "gen_%08x" % (randi() & 0x7fffffff)
	_queries = TerrainQueries.new(self, _state)
	_commit = CompositionCommit.new(self, _state)
	_patcher = PaintPatcher.new(self, _state)
	_scatter = ScatterTracker.new(self)
	_rebuild = RebuildController.new(self)
	_rebuild.compose_reused.connect(_on_compose_reused)
	_rebuild.build_failed.connect(func(message: String) -> void: terrain_build_failed.emit(message))
	_applier = ChunkApplier.new(self)
	_applier.region_updated.connect(_on_region_updated)
	_applier.navigation_baked.connect(func(mesh: NavigationMesh, key: Vector2i) -> void:
		navigation_mesh_baked.emit(mesh, key))
	_applier.all_applied.connect(_on_chunks_applied)
	_paint = PaintController.new(self)
	_paint.rebuild_requested.connect(request_rebuild)
	_paint.resample_requested.connect(func(old_size: float, new_size: float, old_grid: int, new_grid: int) -> void:
		paint_resample_requested.emit(old_size, new_size, old_grid, new_grid))

func _ready() -> void:
	_diagnostics = Diagnostics.new()
	_apply_debug_settings()
	_material_builder = MaterialBuilder.new()
	_rebuild.diagnostics = _diagnostics
	_applier.diagnostics = _diagnostics
	_applier.pipeline.diagnostics = _diagnostics
	if _chunks == null:
		_chunks = ChunkManager.new(self)
	_ready_done = true
	TerrainyAPI.register(self)
	var tree := get_tree()
	if tree and not tree.node_added.is_connected(_on_tree_node_changed):
		tree.node_added.connect(_on_tree_node_changed)
		tree.node_removed.connect(_on_tree_node_changed)
	# Paint layers that already exist are not covered by `node_added` (it never fires for children
	# that were there before `_ready()`), so subscribe them here as well.
	for child in get_children():
		_watch_paint_layer(child)
	load_paint()
	# `auto_update = false` means "build when I say so". In the editor that must also cover the scene
	# opening: at 4096 cells the load rebuild is a 13-25 s freeze right after the scene appears, and
	# it currently ignores the flag (immediate requests bypass it). A game build always builds.
	if auto_update or not Engine.is_editor_hint():
		request_rebuild(not Engine.is_editor_hint())
	set_process(true)

func _exit_tree() -> void:
	var tree := get_tree()
	if tree and tree.node_added.is_connected(_on_tree_node_changed):
		tree.node_added.disconnect(_on_tree_node_changed)
		tree.node_removed.disconnect(_on_tree_node_changed)
	# Teardown order matters (DESIGN.md §14), and the order is: **cancel first, then wait briefly**.
	# Cancelling is what makes the wait short - the old code waited before it cancelled, which meant
	# blocking the main thread for the rest of an 11-12 s compose plus two 5 s busy-poll loops (the
	# "reload the editor and it freezes" report). The compose task is abandoned rather than awaited:
	# it cannot be cancelled and it never touches the host.
	_rebuild.abandon_task()
	if _applier:
		# The wait result is checked, not ignored (DESIGN.md §14): if a group is still alive when the
		# budget runs out, the scene tree is about to be torn down underneath a running worker - the
		# exact situation the old `free()`-mid-rebuild segfault came from. Nothing can be fixed at
		# that point, so it must at least be visible instead of silent.
		_applier.cancel_all_work()
		if not _applier.pipeline.wait_for_pending(TEARDOWN_WAIT_MS):
			var live: Dictionary = _applier.pipeline.live_group_ids()
			push_warning("[Terrainy] teardown: worker groups still alive after %d ms (mesh=%d collision=%d nav=%d abandoned=%s) - cancelling, waiting once more" % [
				TEARDOWN_WAIT_MS, int(live["mesh"]), int(live["collision"]), int(live["nav"]),
				str(live["abandoned"])])
		_applier.shutdown(TEARDOWN_WAIT_MS)
	if _paint.has_pending_save():
		save_paint()
	TerrainyAPI.unregister(self)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSFORM_CHANGED and _ready_done:
		request_rebuild()
	elif what == NOTIFICATION_ENTER_TREE:
		set_notify_transform(true)
		# First entry: `_ready()` has not run yet, nothing to revive. Every later entry follows an
		# `_exit_tree()` that detached the applier (`shutdown()`), and `_ready()` never runs again -
		# so without this a re-parented generator could never rebuild.
		if _ready_done and _applier != null and _applier.is_detached():
			_applier.revive()
			# `_exit_tree` unregisters from the API; re-entry has to put the terrain back on the list
			# (`register()` only runs from `_ready()`, which does not run twice).
			TerrainyAPI.register(self)
		if Engine.is_editor_hint():
			update_configuration_warnings()

func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	var node := get_parent()
	while node != null:
		if node is TerrainGenerator:
			out.append("Nested inside the TerrainGenerator '%s'. Each generator builds its own terrain from its own subtree, and the outer one skips this one. Move it out unless that is intended." % node.name)
			break
		node = node.get_parent()
	if is_equal_approx(min_height, max_height):
		out.append("Min Height equals Max Height, so every height is clamped to one value.")
	return out

# --- Change notifications -------------------------------------------------------------------

## Called by composable nodes on every parameter / transform change.
func notify_node_changed(_node: Node) -> void:
	request_rebuild()

func notify_scatter_changed(node: Node) -> void:
	# The node's own parameters changed, so every chunk's instances for it are stale: bump the epoch
	# as well, or a later dirty-all pass would treat the chunks as up to date.
	_scatter.epoch += 1
	if not _applier.scatter_queue.has(node.get_instance_id()):
		_applier.scatter_queue.append(node.get_instance_id())

func notify_paint_structure_changed() -> void:
	_state.paint_epoch += 1
	_state.invalidate_paint()
	_patcher.pin_texture_bindings(get_paint_layers())
	request_rebuild()
	paint_layers_changed.emit()

# --- Palette addressing (paint) --------------------------------------------------------------

## Index of [param layer] in the composed palette (authored `texture_layers` first, then the
## contribution-owned layers the plan appended). -1 when it is not part of it.
func palette_index_of(layer: TerrainyTextureLayer) -> int:
	return _patcher.palette_index_of(layer)

## The palette layer at [param index], or null when nothing is allocated there. Authored layers
## occupy the first slots, contribution-owned layers come after them.
func palette_layer_at(index: int) -> TerrainyTextureLayer:
	return _patcher.palette_layer_at(index)

## Number of palette slots a TEXTURE stroke can address.
func palette_size() -> int:
	return _patcher.palette_size()

func _on_tree_node_changed(node: Node) -> void:
	if node == self or not is_inside_tree() or not _ready_done:
		return
	if node is TerrainPaintLayer:
		_watch_paint_layer(node, is_ancestor_of(node) and not _is_internal(node))
	if is_ancestor_of(node) and not _is_internal(node):
		_scatter.epoch += 1
		_applier.scatter_dirty_all = true
		request_rebuild()

## Subscribe/unsubscribe a paint layer's `layer_changed`. A paint layer's parameters (opacity,
## enabled, mask, invert_mask, smooth_radius, texture_layer_index, kind) are read when the paint stage
## runs, and its `signature` carries the revision - so requesting a rebuild is enough to make the
## compose signature differ. Without this subscription those edits never reach the terrain.
func _watch_paint_layer(node: Node, watch: bool = true) -> void:
	if not (node is TerrainPaintLayer):
		return
	var layer: TerrainPaintLayer = node
	if watch:
		if not layer.layer_changed.is_connected(_on_paint_layer_changed):
			layer.layer_changed.connect(_on_paint_layer_changed)
	elif layer.layer_changed.is_connected(_on_paint_layer_changed):
		layer.layer_changed.disconnect(_on_paint_layer_changed)

func _on_paint_layer_changed(layer: Node = null) -> void:
	if layer is TerrainPaintLayer:
		_patcher.layer_announced(layer)
	request_rebuild()

## True for the nodes this generator owns and creates itself (the chunk skeleton): they are not
## composition children, so their arrival must not look like a user changing the scene.
func _is_internal(node: Node) -> bool:
	if node == null:
		return true
	if _chunks != null:
		var root: Node3D = _chunks.get_root()
		if root != null and (node == root or root.is_ancestor_of(node)):
			return true
	return false

func _on_texture_layer_changed() -> void:
	_state.material_dirty = true
	request_rebuild()

## Queue a rebuild. Without [param immediate] it waits for [member auto_update] and, in the editor, for
## a pause in the edits.
func request_rebuild(immediate: bool = false) -> void:
	if not _ready_done:
		return
	if not auto_update and _built_once and not immediate:
		return
	_rebuild.request(immediate)

func _mark_all_chunks() -> void:
	if _chunks:
		_chunks.mark_all_dirty()
	request_rebuild()

# --- Settings hooks (see terrain_settings.gd) -------------------------------------------------

var _suppress_resample: bool = false

func _setting_changed(setting: StringName) -> void:
	match setting:
		&"noise_seed":
			_applier.scatter_dirty_all = true
		&"custom_material", &"texture_array_size":
			_state.material_dirty = true
		&"collision_quality", &"collision_triangle_budget":
			_applier.collision_refresh_pending = true
		&"collision_layer", &"collision_mask":
			_applier.apply_collision_layers()
		&"navigation_enabled":
			if navigation_enabled:
				_applier.mark_all_nav_dirty()
			else:
				_applier.clear_navigation()
		&"navigation_mesh_template", &"navigation_triangle_budget":
			_applier.mark_all_nav_dirty()
		&"navigation_debounce_ms":
			# A bake that is already due was armed against the old debounce.
			_applier.rearm_navigation()
		&"chunk_size":
			_rebuild.layout_dirty = true
		&"view_distance":
			_applier.lod.invalidate()
		&"debug_diagnostics", &"debug_logging":
			_apply_debug_settings()

func _apply_debug_settings() -> void:
	if _diagnostics != null:
		_diagnostics.set_report_enabled(debug_logging)
		_diagnostics.warn_enabled = debug_diagnostics or Engine.is_editor_hint()

## An index-addressed TEXTURE paint layer is pinned to the resource it named before the slots moved.
func _palette_changed(previous: Array) -> void:
	_patcher.pin_texture_bindings(get_paint_layers(), previous)

func _on_sizing_changed(old_size: float, old_grid: int) -> void:
	if not _ready_done or _suppress_resample:
		return
	if _paint.has_painted_layers():
		if paint_resample_requested.get_connections().is_empty():
			_paint.resample(old_size, old_grid, 0)
		else:
			# Only the FIRST change of a prompt owns the snapshot, and the prompt and the Cancel path
			# both read it: a second change inside the same dialog (size 256, then grid 192) used to
			# record the already-changed size as the "old" one, so Cancel rolled back to the
			# intermediate sizing and the pixels no longer matched the terrain (IX29).
			_paint.store_pending(old_size, old_grid)
			var pending: Dictionary = _paint.pending()
			paint_resample_requested.emit(pending["old_size"], terrain_size, pending["old_grid"], paint_layer_grid)
	elif old_grid != paint_layer_grid:
		_paint.clear_layers()
	request_rebuild()
	terrain_resized.emit()

## Resample every paint layer so strokes keep their world XZ anchoring after terrain_size or
## paint_layer_grid changed. interpolation: 0 = bilinear, 1 = nearest.
func resample_paint_layers(old_size: float, old_grid: int, interpolation: int = 0) -> void:
	_paint.resample(old_size, old_grid, interpolation)

## Confirm the resample the editor asked about, using the sizing captured when it was prompted.
func resample_pending_paint_layers(interpolation: int = 0) -> void:
	var pending: Dictionary = _paint.pending()
	if pending.is_empty():
		return
	_paint.resample(pending["old_size"], pending["old_grid"], interpolation)

## Abandon a pending resample prompt by restoring the previous sizing (editor "Cancel").
func cancel_paint_resample() -> void:
	var pending: Dictionary = _paint.pending()
	if pending.is_empty():
		return
	_paint.clear_pending()
	# The paint data still matches the previous sizing: restore it without another prompt.
	_suppress_resample = true
	terrain_size = pending["old_size"]
	paint_layer_grid = pending["old_grid"]
	_suppress_resample = false
	request_rebuild()
	terrain_resized.emit()

# --- Lifecycle and rebuild ------------------------------------------------------------------

func _process(_delta: float) -> void:
	if not _ready_done:
		return
	var now := Time.get_ticks_msec()
	var t := Time.get_ticks_usec()
	# A rebuild tail that did not fit in the frame that finished the chunks (material refresh +
	# report) runs here, as the first unit of a fresh frame (DESIGN.md §7.4), instead of stacking on
	# top of an exhausted apply window.
	if _applier.tail_due():
		_applier.drain_tail()
	_rebuild.process(now)
	# The rebuild stage is part of this frame's budget like any other stage (DESIGN.md §7.4): the
	# compose commit at 2048 cells (256 chunks) costs ~9 ms on its own, and letting the applier open
	# a fresh 8 ms window behind it produced a 17.2 ms frame. Charging the elapsed time makes the
	# job assembly wait for the next frame instead of overshooting.
	_applier.charge_frame(float(Time.get_ticks_usec() - t) / 1000.0)
	_applier.process(now)
	_paint.poll(now)

## True while any stage of a rebuild is queued, running or being applied.
func is_rebuilding() -> bool:
	return _rebuild.is_rebuilding() or _applier.is_busy()

## True once the terrain has collision for its whole surface, and that collision is composed ground.
##
## This is the query behind [signal terrain_ready], for code that cannot wait on a signal (a tool, a
## spawn check, a test). It is true from the moment the build applied its chunk shapes. A rebuild that
## keeps the chunk layout leaves it true (the collision is still there, it just gets newer heights); a
## layout change - a resize or a chunk size change - clears it until the new layout's chunks are applied, and
## [signal terrain_ready] fires again at that point.
##
## `is_ready()` is not `not is_rebuilding()`: the terrain is rebuilt by every edit, and only the
## first build (and a resize) ever has to wait for a floor.
func is_ready() -> bool:
	return _terrain_ready

## Called by [ChunkApplier] at the end of its main-thread step.
func note_frame_work_us(elapsed_us: int) -> void:
	_frame_work_last_us = elapsed_us
	_frame_work_peak_us = maxi(_frame_work_peak_us, elapsed_us)

## Forget the worst frame measured so far (benchmarks and soak tests call this after settling).
func reset_frame_stats() -> void:
	_frame_work_last_us = 0
	_frame_work_peak_us = 0

## Worker threads the per-chunk jobs may use: [member max_worker_threads] when set, otherwise
## OS.get_processor_count() - 1 (at least 1) so the main thread keeps a core.
func effective_worker_threads() -> int:
	if max_worker_threads > 0:
		return max_worker_threads
	return maxi(OS.get_processor_count() - 1, 1)

## Pool budget the compose hands to its own passes (field evaluation, blends, modifiers).
##
## Half the logical cores, never more than [method effective_worker_threads]: the passes are
## memory-heavy pixel loops, and on an SMT machine more bands than physical cores measurably hurt
## (8-core/16-thread reference box, 2048 cells: 15 bands 15.0 s vs 8 bands 10.2 s of compose).
##
## This is a COST knob only, never a determinism input: every banded pass writes its own rows of
## the output and recomputes its per-row world coordinate from the row index, so the same scene
## composes to bit-identical heights whatever this returns (pinned by
## `test_band_parallelism::test_compose_is_identical_across_worker_thread_counts`). It is not
## exported for that reason -- there is nothing to reproduce by hand, and [member max_worker_threads]
## already caps it from above.
func compose_worker_threads() -> int:
	if not use_multithreading:
		return 1
	return clampi(OS.get_processor_count() / 2, 1, effective_worker_threads())

func is_rebuilding_meshes() -> bool:
	return (
		_rebuild.task_id >= 0
		or not _rebuild.job.is_empty()
		or _applier.has_worker_work()
	)

## True while navigation regions are waiting for (or running) a bake.
func is_baking_navigation() -> bool:
	return _applier.is_baking_navigation()

## Rebuild synchronously (bakes, tests, tools): composes on the calling thread and applies
## every chunk before returning.
func rebuild_now() -> void:
	if not _ready_done:
		return
	_rebuild.rebuild_now()
	_applier.drain()
	if _applier.collision_refresh_pending:
		# Unbudgeted: the synchronous path owes the caller a finished terrain, so the queued
		# collision rebuild is drained in one go instead of a slice per frame.
		_applier.refresh_all_collision()
		while _applier.collision_refresh_pending:
			_applier.step_collision_refresh(false)
		_applier.apply_collision_results(false)
		_applier.drain()
	_applier.process_scatter_queue(true)

## Force a full recomposition (clears every cache).
func force_rebuild() -> void:
	_state.invalidate_all()
	_rebuild.layout_dirty = true
	_scatter.epoch += 1
	_applier.scatter_dirty_all = true
	request_rebuild(true)

# --- Geometry -------------------------------------------------------------------------------

func get_grid():
	if _state.grid == null or not _grid_matches():
		_state.grid = TerrainGrid.new(terrain_resolution, terrain_size, _center_xz())
	return _state.grid

func _center_xz() -> Vector2:
	var p := global_position if is_inside_tree() else position
	return Vector2(p.x, p.z)

func _grid_matches() -> bool:
	return _state.grid.resolution == terrain_resolution and is_equal_approx(_state.grid.size, terrain_size) \
		and _state.grid.origin.is_equal_approx(_center_xz() - Vector2(terrain_size, terrain_size) * 0.5)

## World XZ rect of the terrain.
func get_terrain_world_rect() -> Rect2:
	var c := _center_xz()
	return Rect2(c - Vector2(terrain_size, terrain_size) * 0.5, Vector2(terrain_size, terrain_size))

## Context the plan scan and paint snapshots see. The rebuild passes the palette it is about to
## install (PlanBuilder appends contribution-owned indices to [param owned_layers] by reference);
## the paint path passes nothing and gets the current one.
func composition_context(grid, palette = null, owned_layers = null) -> Dictionary:
	var context := {
		"grid": grid,
		"generator": self,
		"generator_xform": global_transform if is_inside_tree() else transform,
		"noise_seed": noise_seed,
		"palette": palette if palette != null else _state.palette,
		"owned_layers": owned_layers if owned_layers != null else _state.owned,
		"isolate": preview_isolate_node,
	}
	# Paint goes over as nodes-to-skip plus ready snapshots: the plan scan must not have to know
	# the paint layer type, and paint is the generator's business.
	var paint_nodes := get_paint_layers()
	# An authored or legacy `.tscn` addresses its TEXTURE layers by index; give them the identity of
	# the palette entry that index names before the slots can move (IX07). Cheap and main-thread.
	_patcher.pin_texture_bindings(paint_nodes)
	var snapshots: Array = []
	for layer in paint_nodes:
		if layer.enabled:
			snapshots.append(layer.make_snapshot(context))
	context["paint_nodes"] = paint_nodes
	context["paint_snapshots"] = snapshots
	# The plan scan reports what it had to drop into the rebuild's diagnostics (`plan_hidden_container`,
	# `plan_unreachable_node`, `plan_contribution_no_layer`); the counter belongs to this rebuild.
	context["diagnostics"] = _diagnostics
	return context

# --- RebuildController collaboration ----------------------------------------------------------

func get_eval_cache() -> Dictionary:
	return _state.eval_cache

func get_eval_grid_signature() -> String:
	return _state.eval_grid_signature

func get_paint_epoch() -> int:
	return _state.paint_epoch

func get_unit_weights() -> Dictionary:
	return _state.unit_weights

func get_compose_signature() -> String:
	return _state.compose_signature

func get_paint_signature() -> String:
	return _state.paint_signature

## Called by RebuildController after the plan scan. Palette and owned indices are recomputed
## every rebuild; the plan scan appends contribution-owned indices into [param owned] by
## reference, so this must be the same array capture_palette() then used.
func set_palette(palette: Array, owned: Array, capture: Array) -> void:
	_state.palette = palette
	_state.owned = owned
	_state.palette_capture = capture

## Called by RebuildController when the compose signature is unchanged: commit the new plan and
## refresh the material without composing.
func _on_compose_reused(plan) -> void:
	_commit.apply_unchanged(plan, _chunks, _applier)

## Commit a finished compose job; see [CompositionCommit].
func apply_composition(job: Dictionary) -> void:
	var layout_dirty: bool = _rebuild.layout_dirty
	if not _commit.apply(job, _chunks, _applier, _diagnostics, layout_dirty):
		request_rebuild()
		return
	_rebuild.layout_dirty = false
	_built_once = true

## The chunk layout changed: the terrain has to earn [method is_ready] again.
func forget_ready() -> void:
	_terrain_ready = false

## Rebuild the chunks under [param samples], a rect of the composition grid.
func rebuild_chunks_in(samples: Rect2i) -> void:
	_applier.dispatch(_chunks.mark_dirty_for_samples(samples), get_rebuild_id())

## True while the terrain material still has to be rebuilt (palette, control planes, paint layers).
## The scatter queue waits for this so instances never appear on a surface that is not shaded yet.
func is_material_pending() -> bool:
	return _state.material_dirty

func get_scatter_epoch() -> int:
	return _scatter.epoch

## Hash of everything the placement pass reads that a chunk's own hashes do not carry.
func placement_key() -> int:
	return _scatter.placement_key()

## Called by [ScatterBuilder] for every refreshed chunk.
func note_scatter_cost(place_us: int, apply_us: int, instances: int, created_node: bool) -> void:
	_scatter.note_cost(place_us, apply_us, instances, created_node)

# --- Chunk results (material / bounds; the stage-7 work lives in ChunkApplier) ----------------

## Stage-7 application emits one AABB per applied chunk; surface it on the node's signal and the
## public API with this generator as the emitter.
func _on_region_updated(aabb: AABB) -> void:
	terrain_region_updated.emit(aabb)
	TerrainyAPI.signals.region_changed.emit(self, aabb)

func _on_chunks_applied() -> void:
	var start := Time.get_ticks_usec()
	# Readiness first: `terrain_ready` is what a game waits for, so it must not depend on the
	# material refresh below (which can be deferred to another frame by the tail budget).
	_note_build_applied()
	if Engine.is_editor_hint():
		# The ground may have moved under a road: say so in the scene dock (never re-drape here).
		refresh_route_markers()
	var t_builder := Time.get_ticks_usec()
	update_material()
	var builder_ms := (Time.get_ticks_usec() - t_builder) / 1000
	if _diagnostics:
		_diagnostics.record("material", (Time.get_ticks_usec() - start) / 1000)
		_diagnostics.record("material_builder", int(builder_ms))
		_scatter.flush(_diagnostics)
	_last_rebuild_report = _diagnostics.end_rebuild()

## Close the readiness cycle for the build that just applied its chunks. Called from the
## `all_applied` tail, i.e. once every chunk of the batch is applied.
func _note_build_applied() -> void:
	if _terrain_ready or _state.final == null:
		return
	if _applier != null and (_applier.has_mesh_work() or _applier.scheduler.has_work()):
		# `all_applied` means "the batch the worker pipeline was working on is applied", not "the
		# commit is finished": the scheduler still holds the rest of the commit's chunks. Readiness is
		# about the whole surface - measured at demo scale, the first `all_applied` arrived 0.28 s and
		# 266 chunks before the last shape. The next tail, the one with nothing left to apply, closes
		# the cycle.
		return
	_terrain_ready = true
	terrain_ready.emit()
	TerrainyAPI.signals.terrain_ready.emit(self)

func current_material() -> Material:
	return custom_material if custom_material else _material_builder.get_material()

## Bring the material in step with the palette, the planes and the settings. With
## [param plane_slices] only those slices of the bound plane arrays are uploaded (a texture stroke).
func update_material(plane_slices: PackedInt32Array = PackedInt32Array()) -> void:
	if _chunks == null or _material_builder == null:
		return
	if not plane_slices.is_empty():
		_material_builder.update_plane_slices(_state.planes, plane_slices)
	_material_builder.texture_array_size = texture_array_size
	var material: Material = _material_builder.update(_state.palette, _state.owned, custom_material,
		_state.planes, get_terrain_world_rect())
	if not plane_slices.is_empty():
		return
	for chunk in _chunks.chunks.values():
		if chunk.mesh_instance and chunk.mesh_instance.material_override != material:
			chunk.mesh_instance.material_override = material
	_state.material_dirty = false

# --- Navigation / scatter (public surface; the work lives in ChunkApplier) -------------------

## Re-bake every chunk's navigation region now (manual schedule). [param synchronous] blocks.
func bake_navigation(synchronous: bool = false) -> void:
	_applier.bake_navigation(synchronous)

## Navigation meshes of every chunk that has one (chunk key -> NavigationMesh).
func get_navigation_meshes() -> Dictionary:
	return _applier.navigation_meshes()

func get_scatter_nodes() -> Array:
	return _applier.scatter_nodes()

## Camera the LOD levels are chosen from (editor 3D viewport or the game viewport).
func find_camera() -> Camera3D:
	if Engine.is_editor_hint():
		if Engine.has_singleton("EditorInterface"):
			var ei = Engine.get_singleton("EditorInterface")
			var vp = ei.get_editor_viewport_3d(0)
			return vp.get_camera_3d() if vp else null
		return null
	var viewport := get_viewport()
	return viewport.get_camera_3d() if viewport else null

# --- Paint ----------------------------------------------------------------------------------

func get_paint_layers() -> Array:
	return _paint.layers()

func find_paint_layer(layer_name: String) -> TerrainPaintLayer:
	return _paint.find(layer_name)

## Add a paint layer child (editor tool / scripts). Returns it.
func add_paint_layer(kind: int, layer_name: String = "") -> TerrainPaintLayer:
	return _paint.add_layer(kind, layer_name)

## Min/max composed terrain height (generator-local) over a world XZ rect. Exact for the built
## grid; returns a zero vector before the first composition or outside the terrain.
func height_range_in_rect(world_rect: Rect2) -> Vector2:
	return _queries.height_range_in_rect(world_rect)

## Generator-local composed height at a world XZ (used by height brush ops).
func local_height_at(world_xz: Vector2) -> float:
	return _queries.local_height_at(world_xz)

## Apply a batch of brush stamps to [param layer] (CPU or GPU kernel) and update the terrain
## locally. Returns the touched paint pixel rect.
func paint_stamps(layer: TerrainPaintLayer, stamps: Array) -> Rect2i:
	return _paint.apply_stamps(layer, stamps)

## Refuse a TEXTURE stroke that addresses a palette slot nothing allocates (used by the brush,
## which refuses before any layer exists). One error per target, every refusal counted.
func refuse_paint_stroke(index: int, palette_size: int) -> void:
	_paint.refuse_target("", "", index, palette_size)

## Recompose the terrain under a changed paint pixel rect (strokes, undo).
func notify_paint_rect_changed(layer: TerrainPaintLayer, px_rect: Rect2i) -> void:
	if _patcher.apply_rect(layer, px_rect):
		_paint.schedule_save()
		paint_layers_changed.emit()

## Resolve the bundle path: the explicit override, else the referenced bundle, else derived from
## the edited scene.
func resolve_paint_bundle_path() -> String:
	return _paint.resolve_bundle_path()

## Schedule the debounced bundle save. For editor tools that mutate a layer's data directly
## (e.g. an undo/redo action) instead of going through paint_stamps().
func schedule_paint_save() -> void:
	_paint.schedule_save()

## Write every paint layer of this generator into the scene's bundle (merging the sections of
## other generators of the same file). Returns OK, or an error when there is nowhere to save.
func save_paint() -> Error:
	return _paint.save()

## True while painted data exists that no file holds. Set by a stroke / resample, cleared by a save
## that reached the disk - so a tool can tell "saved" from "the debounced save failed silently"
## (IX11). The debounced path reports the failure itself; this is the state it leaves behind.
func has_unsaved_paint() -> bool:
	return _paint != null and _paint.unsaved

## The path the last failed save could not write ("" = this generator has no bundle path at all).
func unsaved_paint_path() -> String:
	return _paint.unsaved_path if _paint != null else ""

## Load this generator's paint layers from the bundle. Missing data leaves layers empty.
func load_paint() -> void:
	_paint.load()

# --- Queries (TerrainyAPI) ------------------------------------------------------------------

func has_terrain() -> bool:
	return _state.final != null

## World height at a world XZ (bilinear). Outside the terrain: generator y + base_height.
func get_height_at(world_pos: Vector3) -> float:
	return _queries.height_at(world_pos)

## World height at a world XZ of the terrain BELOW [param node]: what is composed before the node,
## without the node itself and without anything above it in the stack (see
## [method get_heights_below]).
func get_height_below(node: Node, world_pos: Vector3) -> float:
	return get_heights_below(node, PackedVector3Array([world_pos]))[0]

## World heights at the XZ of [param world_points] of the terrain below [param node], one per point.
##
## [method get_height_at] holds the node's own effect, so a route cannot be laid on it and a level
## cannot be picked from it: the answer would follow the node. Here the stack is cut in front of
## the node:
## [br]- The cut is in front of the top-level node [param node] belongs to: a node inside a group
## or under a field reads the ground below that whole group or field.
## [br]- Left out with it are every sibling after it in the scene, every Global-space node (they
## run on the finished composite) and the paint layers. A Global-space node itself reads the whole
## tree and the Global-space nodes before it.
## [br]- Outside the terrain the height is generator y + [member base_height], as in
## [method get_height_at].
##
## The answer comes from the committed composition, not from the scene as it is this frame, and a
## few points are cheap (see [BelowSampler]); it is meant for a handful of them, not for a map.
## It equals a rebuild of the lower stack to float rounding.
## Three cases fall back to [method get_height_at]: a [param node] that is not below this
## generator, a terrain whose size changed since the last rebuild, and a compose that did not
## finish. While [member preview_isolate_node] is set the committed composition is the isolated
## node alone, so there is no ground to report: see [method knows_ground_below].
func get_heights_below(node: Node, world_points: PackedVector3Array) -> PackedFloat32Array:
	return _queries.heights_below(node, world_points)

## False while [method get_heights_below] has no ground to report: before the first rebuild, and
## while [member preview_isolate_node] shows one node alone.
func knows_ground_below() -> bool:
	return _queries.knows_ground_below()

## Check every route that takes its height from its curve against the ground it was laid on, and
## mark the ones the terrain has moved under (see [method TerrainFieldNode.update_route_stale]).
## The editor runs this after each rebuild; nothing is ever re-draped by it. Returns the number of
## stale routes.
func refresh_route_markers() -> int:
	return _queries.refresh_route_markers()

## World-space surface normal: central differences of [method get_height_at] with step
## [param eps] meters. Lives here, not only on the facade, so the generator's own queries do not
## have to reach out through the public API and back in.
func get_normal_at(world_pos: Vector3, eps: float = 1.0) -> Vector3:
	return _queries.normal_at(world_pos, eps)

## Slope in degrees at a world point, sampled from the composed map exactly like the scatter path
## does (central difference over one cell).
func get_slope_deg_at(world_pos: Vector3) -> float:
	return _queries.slope_deg_at(world_pos)

func get_hole_at(world_pos: Vector3) -> bool:
	return _queries.hole_at(world_pos)

func get_texture_blend_at(world_pos: Vector3) -> Dictionary:
	return _queries.texture_blend_at(world_pos)

func get_fields_at(world_pos: Vector3) -> Array[TerrainFieldNode]:
	return _queries.fields_at(world_pos)

## Strokes since the last commit: `{valid, rect, struct}` -- whether the stroked grid rect is all
## that changed in the paint, that rect, and the committed paint setup it is relative to. Not valid
## while a layer announced a data revision that no stroke rect accounted for (`set_data`, `clear`).
func paint_dirty_state() -> Dictionary:
	return _patcher.dirty_state()

## The plan of the committed composition (null before the first commit).
func get_plan():
	return _state.plan

## The committed control planes (claims / modulation), as [ControlMaps] built them.
func get_planes() -> Dictionary:
	return _state.planes

## Composite map access for tools (generator-local heights, full grid).
func get_final_map():
	return _state.final

func get_procedural_map():
	return _state.procedural

func get_hole_map():
	return _state.holes

## Navigation-only hole mask (holes that also cut navigation; see compute_holes).
func get_navigation_hole_map():
	return _state.nav_holes

## The composed heightmap as an Image (chunk jobs slice this per chunk).
func get_final_image() -> Image:
	return _state.final_image

## Monotonic id of the rebuild in flight; chunk results are validated against it.
func get_rebuild_id() -> int:
	return _rebuild.rebuild_id

func get_weight_planes() -> Dictionary:
	return _state.planes

func get_palette() -> Array:
	return _state.palette

## The committed terrain, for the parts of the pipeline and their tests.
func get_state():
	return _state

func get_chunk_manager():
	return _chunks

## Holed chunks keeping their previous collider until edits settle (see [member collision_settle_ms]).
func deferred_hole_collision_count() -> int:
	return _applier.deferred_hole_collision_count() if _applier else 0

func get_diagnostics() -> Dictionary:
	var chunks: int = _chunks.chunks.size() if _chunks else 0
	var streamed_out: int = _chunks.streamed_out_chunks().size() if _chunks else 0
	return {
		"rebuild_id": _rebuild.rebuild_id,
		"rebuilding": is_rebuilding(),
		# Readiness split out from `rebuilding` on purpose: "no rebuild in flight" and "the collision
		# under a body is the composed ground" are different questions (see is_ready()).
		"ready": _terrain_ready,
		"last_report": _last_rebuild_report,
		"grid": {"resolution": terrain_resolution, "size": terrain_size, "samples": terrain_resolution + 1},
		"chunks": chunks,
		"resident_chunks": chunks - streamed_out,
		"streamed_out_chunks": streamed_out,
		"dirty_chunks": _chunks.dirty_chunks().size() if _chunks else 0,
		# `paint` is "could": the switch is on and this build has a device. `paint_used` is "did".
		"gpu": {"rendering_device": RenderingServer.get_rendering_device() != null,
			"paint": use_gpu_paint and GpuPaint.is_available(),
			"paint_used": _paint != null and _paint.gpu_stamps > 0},
		"stats": _state.stats,
		"phases": _diagnostics._phases.duplicate() if _diagnostics else {},
		"counters": _diagnostics._counters.duplicate() if _diagnostics else {},
		"navigation_in_flight": _applier.nav_in_flight,
		# Frame budget + streaming: the two things track B is judged by (design §12.1, H4/H5/H6).
		"frame_budget": {
			"budget_ms": float(chunk_apply_budget_ms),
			"last_ms": float(_frame_work_last_us) / 1000.0,
			"peak_ms": float(_frame_work_peak_us) / 1000.0,
			"spent_ms": _applier.scheduler.spent_ms() if _applier and _applier.scheduler else 0.0,
			"overruns": _applier.scheduler.stats()["overruns"] if _applier and _applier.scheduler else 0,
			"slow_units": _applier.scheduler.stats()["slow_units"] if _applier and _applier.scheduler else 0,
		},
		"scheduler": _applier.scheduler.stats() if _applier and _applier.scheduler else {},
		"lod": {
			"enabled": enable_lod,
			"levels": lod_levels,
			"hysteresis": lod_hysteresis,
			"view_distance": view_distance,
			"changes": _applier.lod.stats()["changes"] if _applier and _applier.lod else 0,
			"flips": _applier.lod.stats()["flips"] if _applier and _applier.lod else 0,
		},
	}

# --- Bake -----------------------------------------------------------------------------------

## Bake chunks (static meshes + collision + navigation) and scatter into a PackedScene file.
func bake_to_scene(output_path: String) -> Error:
	if _chunks == null or _chunks.chunks.is_empty() or _state.final == null or _state.final_image == null:
		push_warning("[Terrainy] Nothing to bake yet")
		return ERR_UNAVAILABLE
	var scene: PackedScene = BakeExporter.export_terrain(self, _chunks.chunks.values(),
		current_material())
	if scene == null:
		return FAILED
	return ResourceSaver.save(scene, output_path)
