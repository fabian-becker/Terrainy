extends "res://addons/terrainy/tests/framework/test_case.gd"

## Regression C1: **dispatch order** - a rebuild queues its dirty chunks near-to-far from the view,
## not in the order the chunk grid happens to have been created.
##
## WHAT WAS BROKEN
##   `ChunkApplier.dispatch()` queued every dirty chunk into `Priority.EDIT` in `dirty` order, and
##   `dirty` comes from `chunk_manager.update_grid()`, which creates the chunk grid row-major from
##   the -X/-Z corner. FIFO inside the class therefore drained corner-to-corner: on the demo's first
##   build (1032 chunks, 2048 m) the four corners 1.4 km away were built first and the chunk under
##   the player landed in the middle of the batch. `Priority.NEAR` existed and was used by the LOD
##   pass, but never by `dispatch()`.
##
## WHAT THIS ASSERTS (and why each one is worth a test)
##   - the **first** chunk handed to the worker pool is the one containing the camera. Not "the queue
##     is sorted": the actual batch the pool receives, read from the pipeline's group-task holder.
##     On the broken code this was `(0, 0)` while the camera stood in `(5, 2)`.
##   - the first N units of that batch are monotone in distance to the view, so a rebuild that spans
##     several frames keeps building outwards instead of jumping back to a corner.
##   - the near ring took the top class and the rest the lower one (`dispatch_near` / `dispatch_far`,
##     the diagnostic counters a probe reads).
##   - a unit queued *later* that is nearer jumps ahead of the far tail (the reason the queue keeps
##     itself distance-ordered instead of sorting one array once and draining it FIFO).
##   - class dominance still beats distance: an EDIT - a real edit - outranks a NEAR rebuild, and the
##     starvation guard still promotes what has waited.
##
## Fixture: 256 cells over 256 m, 32 cell chunks -> 8 x 8 = 64 chunks, camera off-centre in
## (5, 2). Small enough to build inside one frame, big enough that a corner-to-corner order and a
## near-to-far order disagree in the very first key.

const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")
const ChunkScheduler = preload("res://addons/terrainy/gen/build/chunk_scheduler.gd")

const RESOLUTION := 256
const SIZE := 256.0
const CHUNK_SIZE := 32
## The chunk the camera is parked in: neither a corner nor the middle of the grid.
const CAMERA_CHUNK := Vector2i(5, 2)

var _cameras: Array[Camera3D] = []
var _root_size_before: Vector2i = Vector2i.ZERO

func after_all() -> void:
	_free_cameras()
	if _root_size_before != Vector2i.ZERO:
		tree.root.size = _root_size_before
		_root_size_before = Vector2i.ZERO
	super.after_all()

func _free_cameras() -> void:
	for camera in _cameras:
		if is_instance_valid(camera):
			if camera.get_parent() != null:
				camera.get_parent().remove_child(camera)
			camera.free()
	_cameras.clear()

## A current camera at [param position]. It has to enter the tree first: `current = true` only
## reaches the viewport (which is what `find_camera()` reads) once the camera is in the tree.
func _camera_at(position: Vector3) -> Camera3D:
	_free_cameras()
	if _root_size_before == Vector2i.ZERO:
		_root_size_before = tree.root.size
	tree.root.size = Vector2i(1280, 720)
	var camera := Camera3D.new()
	camera.fov = 70.0
	spawn(camera)
	_cameras.append(camera)
	camera.global_position = position
	camera.look_at(Vector3(position.x, 0.0, position.z - 1.0))
	camera.current = true
	return camera

## A generator with an 8 x 8 chunk grid, built once (composed and meshed) so the chunk grid, the
## final image and the world bounds all exist before the case dispatches anything.
func _terrain() -> TerrainGenerator:
	return build(make_generator(RESOLUTION, SIZE, func(g: TerrainGenerator) -> void:
		g.chunk_size = CHUNK_SIZE))

## Keys of the jobs the pipeline was handed, in pool order - the batch itself, not a re-derivation of
## the queue. The pipeline keeps its jobs in the group-task holder for as long as the group runs, and
## the case reads it immediately after the drain, before anything polls.
func _batch_keys(applier) -> Array:
	var keys: Array = []
	var holder: Dictionary = applier.pipeline._mesh_holder
	for job in holder.get("jobs", []):
		keys.append(job["key"])
	return keys

func _chunk_center(chunks, key: Vector2i) -> Vector2:
	return chunks.chunks[key].world_bounds.get_center()

## The chunk a world XZ position falls into, derived from the grid arithmetic (not from the chunk
## dictionary), so the case can check that its expectation and the product agree.
func _chunk_of(gen: TerrainGenerator, world: Vector2) -> Vector2i:
	var grid = gen.get_grid()
	var sample: Vector2 = grid.sample_of(world)
	return Vector2i(int(floor(sample.x / float(CHUNK_SIZE))), int(floor(sample.y / float(CHUNK_SIZE))))

func _make_chunk(key: Vector2i):
	var chunk = ChunkManager.Chunk.new()
	chunk.key = key
	return chunk

# =============================================================================================
# 1. The order a rebuild is drained in
# =============================================================================================

## The chunk under the camera is the first one the workers get, and the batch grows outwards.
##
## Red on the pre-fix code: the first key was `(0, 0)` (the -X/-Z corner, 5 chunks and ~180 m away)
## while the camera stood in `(5, 2)`.
func test_the_first_dispatched_chunk_is_the_one_under_the_camera() -> void:
	var gen := _terrain()
	var chunks = gen.get_chunk_manager()
	var applier = applier_of(gen)
	var camera_world := _chunk_center(chunks, CAMERA_CHUNK)
	_camera_at(Vector3(camera_world.x, 60.0, camera_world.y))
	# The expectation is derived from the grid, not from the key the case parked the camera in: if
	# the two disagree the fixture is wrong and the test must say so instead of asserting a typo.
	t.check_eq(_chunk_of(gen, camera_world), CAMERA_CHUNK,
		"the fixture's camera position lies in the chunk the case expects")

	# Dispatch the whole grid the way the commit does (every chunk dirty, dirty order = the chunk
	# manager's creation order, which is row-major from the corner) and drain one unbudgeted batch.
	applier.scheduler.clear()
	chunks.mark_all_dirty()
	# The counters of the fixture's own build are still in the rebuild's counter dict (no
	# `begin_rebuild()` happens between two manual dispatches), so the case measures the delta this
	# dispatch added instead of the running total.
	var near_before: int = diagnostics_of(gen).counter("dispatch_near")
	var far_before: int = diagnostics_of(gen).counter("dispatch_far")
	applier.dispatch(chunks.chunks.values(), gen.get_rebuild_id())
	var near: int = diagnostics_of(gen).counter("dispatch_near") - near_before
	var far: int = diagnostics_of(gen).counter("dispatch_far") - far_before
	t.check_eq(applier.scheduler.queued(), chunks.chunks.size(), "every chunk of the rebuild was queued")
	applier._drain_queue(false)

	var keys := _batch_keys(applier)
	t.check(keys.size() > 0, "the drain handed a batch to the worker pool")
	if keys.is_empty():
		return
	t.check_eq(keys[0], CAMERA_CHUNK,
		"the first chunk handed to the workers is the one under the camera (was %s before the fix)"
			% [str(keys[0])])

	# Monotone in distance for the first N units: a rebuild that spans several frames must keep
	# building outwards instead of jumping back to a corner.
	var previous := 0.0
	var monotone := true
	var broken_at := -1
	for i in mini(keys.size(), 16):
		var dist := Vector2(camera_world).distance_to(_chunk_center(chunks, keys[i]))
		if i > 0 and dist < previous - 0.001:
			monotone = false
			broken_at = i
		previous = dist
	t.check(monotone,
		"the first %d units of the batch are monotone in distance to the view (out of order at %d: %s)"
			% [mini(keys.size(), 16), broken_at, str(keys.slice(0, mini(keys.size(), 16)))])

	# The class split the ordering uses: the near ring takes the top class, the far tail the lower
	# one. Read through the diagnostics counter a probe also reads.
	t.check(near > 0, "the near ring was dispatched into the top class (dispatch_near)")
	t.check(far > 0, "the far tail was dispatched into the lower class (dispatch_far)")
	t.check_eq(near + far, chunks.chunks.size(), "the two counters partition the rebuild")

	# ... and they agree with the classes actually queued: everything drained, so nothing is left.
	t.check_eq(applier.scheduler.queued(), 0, "the unbudgeted drain emptied the queue")

# =============================================================================================
# 2. Scheduler-level ordering rules the dispatch relies on
# =============================================================================================

## A unit queued **later** that is nearer overtakes the far tail. This is why the queue keeps itself
## distance-ordered instead of the applier sorting one array and then draining it FIFO: a rebuild of
## 1000 chunks spans many frames, and a paint stroke - or a chunk the camera just reached - arrives
## in the middle of it.
##
## Both chunks sit outside the near ring, so they land in the *same* class: the only thing that can
## order them is their distance, never their class. Drives the public dispatch path on purpose.
func test_a_nearer_unit_queued_later_overtakes_the_far_tail() -> void:
	var gen := _terrain()
	var chunks = gen.get_chunk_manager()
	var applier = applier_of(gen)
	var camera_world := _chunk_center(chunks, CAMERA_CHUNK)
	_camera_at(Vector3(camera_world.x, 60.0, camera_world.y))
	var far_key := Vector2i(0, 0)
	var nearer_key := Vector2i(2, 2)
	var ring := float(CHUNK_SIZE) * 2.0
	var far_dist := Vector2(camera_world).distance_to(_chunk_center(chunks, far_key))
	var nearer_dist := Vector2(camera_world).distance_to(_chunk_center(chunks, nearer_key))
	t.check(far_dist > ring and nearer_dist > ring,
		"both chunks are outside the near ring (%.1f m and %.1f m vs %.1f m)"
			% [far_dist, nearer_dist, ring])
	t.check(nearer_dist < far_dist, "the second chunk is the nearer one (%.1f m < %.1f m)"
		% [nearer_dist, far_dist])

	applier.scheduler.clear()
	applier.dispatch([chunks.chunks[far_key]], gen.get_rebuild_id())
	applier.dispatch([chunks.chunks[nearer_key]], gen.get_rebuild_id())

	var first = applier.scheduler.take_next()
	t.check(first != null and first.key == nearer_key,
		"the nearer unit queued second is taken first (got %s, expected %s)"
			% [str(first.key if first else null), str(nearer_key)])
	applier.scheduler.clear()

## Queued without a distance (LOD passes, a bake, a caller with no view) the class stays plain FIFO -
## the ordering must be opt-in, not something that silently reorders work that has no distance.
func test_a_class_without_distances_keeps_its_fifo_order() -> void:
	var scheduler = ChunkScheduler.new()
	scheduler.begin_frame(0)
	var a = _make_chunk(Vector2i(7, 7))
	var b = _make_chunk(Vector2i(0, 0))
	var c = _make_chunk(Vector2i(3, 3))
	scheduler.enqueue(a, ChunkScheduler.Priority.NEAR)
	scheduler.enqueue(b, ChunkScheduler.Priority.NEAR)
	scheduler.enqueue(c, ChunkScheduler.Priority.NEAR)
	var order: Array = []
	for i in 3:
		var chunk = scheduler.take_next()
		if chunk != null:
			order.append(chunk.key)
	t.check_eq(order, [Vector2i(7, 7), Vector2i(0, 0), Vector2i(3, 3)],
		"no distances means first in, first out")

## Class dominance still beats distance: an EDIT (a real user edit) outranks a NEAR rebuild. The
## ordering must not have flattened the seven classes into one distance queue.
func test_an_edit_still_beats_a_rebuild() -> void:
	var scheduler = ChunkScheduler.new()
	scheduler.begin_frame(0)
	var stroke = _make_chunk(Vector2i(0, 0))
	var rebuild = _make_chunk(Vector2i(4, 4))
	scheduler.enqueue(stroke, ChunkScheduler.Priority.EDIT)
	scheduler.enqueue(rebuild, ChunkScheduler.Priority.NEAR)

	var first = scheduler.take_next()
	t.check(first != null and first.key == Vector2i(0, 0),
		"the EDIT wins over the NEAR rebuild (got %s)" % [str(first.key if first else null)])

## The starvation guard is untouched by the ordering: a lower-class unit that has waited a full boost
## period still outranks a fresh top-class one (design D7.2). Distance ordering must not make a
## permanent stream of near edits immortal.
func test_distance_ordering_does_not_disable_the_starvation_guard() -> void:
	var scheduler = ChunkScheduler.new()
	scheduler.boost_after_frames = 4
	scheduler.begin_frame(0)
	var old = _make_chunk(Vector2i(2, 2))
	scheduler.enqueue(old, ChunkScheduler.Priority.NEAR)
	# Wait out the boost period, then queue a fresh EDIT.
	for frame in 5:
		scheduler.begin_frame(frame + 1)
	var edit = _make_chunk(Vector2i(8, 8))
	scheduler.enqueue(edit, ChunkScheduler.Priority.EDIT)

	var first = scheduler.take_next()
	t.check(first != null and first.key == Vector2i(2, 2),
		"the unit that waited a full boost period wins over the fresh edit (got %s)"
			% [str(first.key if first else null)])
