@tool
extends RefCounted

## Turns a finished compose job into the committed terrain: adopts its results into the
## [TerrainState], decides which chunks changed, and hands those to stage 7.
##
## This is the one main-thread step of a rebuild, so everything expensive that can live in the
## worker already did: the composed Image comes back ready-made (the worker converted it), and the
## per-chunk pixel slicing moved into the chunk jobs. What is left is the dirty-chunk detection and
## the (now reference-only) job preparation; both are recorded as `commit` / `chunk_jobs` phases.

const RebuildController = preload("res://addons/terrainy/gen/build/rebuild_controller.gd")

## Chunk count above which a full rebuild cannot stay interactive in the editor (design D3.4). Warned
## once per generator.
const CHUNK_COUNT_WARN := 512

var _host = null
var _state = null
var _chunk_count_warned: bool = false

func _init(host, state) -> void:
	_host = host
	_state = state

## Commit [param job]. Returns false when the job was stale: the paint changed after it was built, so
## its result would clobber a newer stroke. The caller then composes again.
## [param layout_dirty] re-lays-out the chunks even when the grid did not change.
func apply(job: Dictionary, chunks, applier, diagnostics, layout_dirty: bool) -> bool:
	var commit_start := Time.get_ticks_usec()
	var result: Dictionary = job["result"]
	var timings: Dictionary = result["timings"]
	for key in timings:
		diagnostics.record(key, timings[key])
	diagnostics.count("fields_evaluated", job.get("evaluated", 0))
	diagnostics.count("fields_reused", job.get("reused", 0))
	if int(job.get("paint_epoch", _state.paint_epoch)) != _state.paint_epoch:
		_state.paint_signature = ""
		return false
	var old_image: Image = _state.final_image
	_adopt(job, timings)
	diagnostics.record("commit_adopt", (Time.get_ticks_usec() - commit_start) / 1000)

	var t_grid := Time.get_ticks_usec()
	chunks.nav_tile_chunks = maxi(_host.navigation_tile_chunks, 1)
	var grid_changed: bool = chunks.update_grid(_state.grid, _host.chunk_size)
	if grid_changed:
		# The shapes that exist describe a world that no longer exists, so readiness has to be earned
		# again. A rebuild that keeps the grid leaves it true - that is the difference between "a
		# resize" and "an edit". (`layout_dirty` alone is not enough: force_rebuild sets it to
		# re-lay-out the same chunks, and that must not cost a game its ready state.)
		_host.forget_ready()
	diagnostics.record("commit_grid", (Time.get_ticks_usec() - t_grid) / 1000)
	_warn_chunk_count(chunks.chunks.size())

	var t_hash := Time.get_ticks_usec()
	# Untyped on purpose: annotating this as `Dictionary` makes GDScript copy the whole table
	# (1024 entries of `Array`) to convert it, which cost ~95 ms of the commit frame.
	var precomputed = result["chunk_hashes"] if result.has("chunk_hashes") else {}
	var dirty: Array
	if grid_changed or layout_dirty or old_image == null or old_image.get_size() != _state.final_image.get_size():
		dirty = _seed_hashes(chunks, precomputed, diagnostics)
		# No scatter-epoch bump: the chunks' image/holes hashes already say whether their instances are
		# stale, and bumping here would refresh every chunk on every rebuild no matter what changed.
		applier.scatter_dirty_all = true
	else:
		dirty = _changed_chunks(chunks, precomputed)
	diagnostics.record("commit_hash", (Time.get_ticks_usec() - t_hash) / 1000)
	_state.material_dirty = true

	var t_dispatch := Time.get_ticks_usec()
	applier.dispatch(dirty, _host.get_rebuild_id())
	diagnostics.record("commit_dispatch", (Time.get_ticks_usec() - t_dispatch) / 1000)
	diagnostics.record("commit", (Time.get_ticks_usec() - commit_start) / 1000)
	if old_image != _state.final_image:
		RebuildController.release_later([old_image])
	return true

## Commit [param plan] when nothing that shapes the terrain changed. Settings such as
## chunk_resolution dirty chunks without changing the composition: forward them to stage 7. An empty
## dispatch also closes the rebuild (all_applied) and refreshes the material, so this path must not
## end the rebuild itself.
func apply_unchanged(plan, chunks, applier) -> void:
	_state.plan = plan
	_state.material_dirty = true
	applier.dispatch(chunks.dirty_chunks() if chunks != null else [], _host.get_rebuild_id())

func _adopt(job: Dictionary, timings: Dictionary) -> void:
	var result: Dictionary = job["result"]
	# The results this commit replaces, released on a pool thread instead of in this frame (see
	# [method RebuildController.release_later]). The old image is still compared by the caller.
	var replaced: Array = [_state.procedural, _state.final, _state.holes, _state.nav_holes,
		_state.unit_weights, _state.eval_cache]
	_state.grid = job["grid"]
	_state.plan = job["plan"]
	_state.procedural = result["procedural"]
	_state.final = result["final"]
	# The worker hands over the converted Image; the main thread used to build it from the float
	# map, which is a multi-megabyte copy at 1024+ cells and part of the commit hitch.
	var image: Image = result.get("final_image")
	_state.final_image = image if image != null else _state.final.to_image()
	_state.holes = result["holes"]
	_state.nav_holes = result["nav_holes"]
	_state.unit_weights = result["unit_weights"]
	_state.eval_cache = result["cache"]
	_state.eval_grid_signature = var_to_str(_state.grid.signature())
	var planes_patch = result.get("planes_patch")
	if planes_patch != null:
		_state.patch_planes(planes_patch)
		_state.set_planes(_state.planes)
	else:
		_state.set_planes(result["planes"])
	_state.compose_signature = job["compose_sig"]
	_state.paint_signature = job["paint_sig"]
	_state.paint_struct_signature = job.get("paint_struct_sig", "")
	# Every stroke so far is in this result (a stroke during the compose bumps the paint epoch, and the
	# job is dropped before it gets here), so the stroke bookkeeping starts over.
	_state.paint_dirty = Rect2i()
	_state.paint_dirty_valid = true
	# Announced revisions this result already contains are settled; a later one stays pending.
	for snap in _state.plan.paint_layers:
		var f: PackedStringArray = String(snap.get("signature", "")).split(":", true, 3)
		if f.size() >= 3 and _state.paint_unrected.has(f[0]) and int(_state.paint_unrected[f[0]]) <= int(f[2]):
			_state.paint_unrected.erase(f[0])
	_state.stats = {
		"units": _state.plan.unit_count, "post_units": _state.plan.post.size(), "holes": _state.plan.holes.size(),
		"paint_layers": _state.plan.paint_layers.size(), "evaluated": job.get("evaluated", 0),
		"reused": job.get("reused", 0), "timings": timings,
	}
	RebuildController.release_later(replaced)

# --- Which chunks changed ---------------------------------------------------------------------

## Every chunk is dirty: seed its hashes so the next compose can compare against this result.
func _seed_hashes(chunks, precomputed, diagnostics) -> Array:
	var fallbacks := 0
	for chunk in chunks.chunks.values():
		chunk.image_hash = _hash_of(precomputed, chunk, 0)
		chunk.holes_hash = _hash_of(precomputed, chunk, 1)
		chunk.hashes_valid = true
		if not _covers(precomputed.get(chunk.key), chunk):
			fallbacks += 1
	diagnostics.count("hash_fallbacks", fallbacks)
	chunks.mark_all_dirty()
	return chunks.chunks.values()

func _changed_chunks(chunks, precomputed) -> Array:
	var dirty: Array = []
	for chunk in chunks.chunks.values():
		# One region hash per chunk instead of copying two image regions per chunk.
		var image_hash := _hash_of(precomputed, chunk, 0)
		var holes_hash := _hash_of(precomputed, chunk, 1)
		if chunk.is_dirty or not chunk.hashes_valid \
				or image_hash != chunk.image_hash or holes_hash != chunk.holes_hash:
			chunks.mark_dirty(chunk)
			dirty.append(chunk)
		chunk.image_hash = image_hash
		chunk.holes_hash = holes_hash
		chunk.hashes_valid = true
	return dirty

## One hash out of the compose worker's `{key: [image_hash, holes_hash, rect]}` table, or the inline
## pass when the entry is missing or was taken over another rect (DESIGN.md §4.8): a layout change
## that slipped in between compose and commit must not adopt a stale value.
func _hash_of(precomputed, chunk, index: int) -> int:
	var entry = precomputed.get(chunk.key)
	if _covers(entry, chunk):
		return int(entry[index])
	var map = _state.final if index == 0 else _state.holes
	return hash(map.extract(chunk.sample_rect).data) if map != null else 0

static func _covers(entry, chunk) -> bool:
	return entry is Array and entry.size() == 3 and entry[2] == chunk.sample_rect

## Warn about an oversized chunk grid once, but never inside the commit frame: `push_warning`
## captures a script backtrace and formats it, ~90 ms of the first rebuild at 1024 chunks. The
## message is a hint, not a reaction to a failure, so it is deferred to the end of the frame.
func _warn_chunk_count(count: int) -> void:
	if _chunk_count_warned or count <= CHUNK_COUNT_WARN:
		return
	_chunk_count_warned = true
	var message := "[Terrainy] %d chunks (%d cells at %.2f m): above ~%d chunks a rebuild cannot stay interactive. Raise chunk_size, use a coarser cell size, or set auto_update off and build on demand." % [
		count, _host.terrain_resolution, _host.cell_size, CHUNK_COUNT_WARN]
	(func() -> void: push_warning(message)).call_deferred()
