extends "res://addons/terrainy/tests/framework/test_case.gd"

## `collision_settle_ms`: a holed chunk keeps its previous triangle collider while edits go on and
## gets one rebuild once they settle; `rebuild_now()` never leaves one waiting; a game (the default
## -1 outside the editor) never waits at all.

const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")

var _hole: TerrainHoleNode

## 256 cells of 1 m in 128-cell chunks, a sloped whole-terrain field and a hole inside one chunk.
func _gen(settle_ms: int) -> TerrainGenerator:
	var gen := make_generator(256, 256.0, func(g):
		g.chunk_size = 128
		g.collision_settle_ms = settle_ms)
	var f := make_field(6.0)
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.relief_layers = [TerrainReliefSource.from_preset("gentle")] as Array[TerrainReliefSource]
	_hole = TerrainHoleNode.new()
	_hole.size = Vector3(10, 200, 10)
	_hole.position = Vector3(64, 0, 64)
	return build(gen, [f, _hole])

## Grow the hole. (Its setter commits at once; a transform change is only delivered at the end of a
## frame, and a case runs inside one.)
func _edit_hole(by: float) -> void:
	_hole.size += Vector3(by, 0, by)

func _holed_chunk(gen: TerrainGenerator):
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.has_holes:
			return chunk
	return null

static func _faces(chunk) -> PackedVector3Array:
	var shape = chunk.collision_shape.shape
	return shape.get_faces() if shape is ConcavePolygonShape3D else PackedVector3Array()

## The soup the chunk's current heightmap and hole mask call for.
func _expected(gen: TerrainGenerator, chunk) -> PackedVector3Array:
	return CollisionBuilder.build_faces(chunk.heightmap, chunk.world_bounds.size, chunk.hole_mask,
		CollisionBuilder.budget_for_quality(gen.collision_quality), 0)

## Pump frames until the chunk meshes of the current edit are applied (the collider may still wait).
func _apply_meshes(gen: TerrainGenerator) -> bool:
	var deadline := Time.get_ticks_msec() + 20000
	while Time.get_ticks_msec() < deadline:
		step(gen)
		if not gen.is_rebuilding_meshes() and gen.deferred_hole_collision_count() > 0:
			return true
		if not gen.is_rebuilding():
			return false
		OS.delay_usec(500)
	return false

func test_a_holed_collider_waits_for_the_edit_to_settle() -> void:
	var gen := _gen(400)
	var chunk = _holed_chunk(gen)
	t.check(chunk != null, "one chunk is holed")
	if chunk == null:
		gen.queue_free()
		return
	var before := _faces(chunk)
	t.check(not before.is_empty(), "built with its triangle collider right away (first build)")
	t.check_eq(before, _expected(gen, chunk), "and it matches the surface")

	_edit_hole(6.0)
	t.check(_apply_meshes(gen), "the edit's chunk mesh applied and the collider is waiting")
	t.check_eq(gen.deferred_hole_collision_count(), 1, "one chunk waits")
	t.check_eq(_faces(chunk), before, "meanwhile the chunk keeps its previous collider")
	t.check(gen.is_rebuilding(), "and the generator does not report settled yet")

	t.check(settle(gen), "settles")
	t.check_eq(gen.deferred_hole_collision_count(), 0, "nothing waits any more")
	var after := _faces(chunk)
	t.check(after != before, "the collider was rebuilt")
	t.check_eq(after, _expected(gen, chunk), "for the grown hole")
	gen.queue_free()

func test_rebuild_now_never_leaves_a_collider_waiting() -> void:
	var gen := _gen(5000)
	var chunk = _holed_chunk(gen)
	_edit_hole(6.0)
	t.check(_apply_meshes(gen), "a collider is waiting")
	gen.rebuild_now()
	t.check_eq(gen.deferred_hole_collision_count(), 0, "rebuild_now() built it")
	t.check_eq(_faces(chunk), _expected(gen, chunk), "for the current surface")
	# And a rebuild_now() edit itself never defers.
	_edit_hole(-3.0)
	gen.rebuild_now()
	t.check_eq(gen.deferred_hole_collision_count(), 0, "a synchronous rebuild does not defer")
	t.check_eq(_faces(chunk), _expected(gen, chunk), "and its collider is current")
	gen.queue_free()

func test_a_game_rebuilds_holed_colliders_immediately() -> void:
	var gen := _gen(-1)
	t.check(not Engine.is_editor_hint(), "this suite runs as a game")
	var chunk = _holed_chunk(gen)
	var first_rebuild := gen.get_rebuild_id()
	_edit_hole(6.0)
	var deferred := 0
	var deadline := Time.get_ticks_msec() + 20000
	while gen.is_rebuilding() and Time.get_ticks_msec() < deadline:
		step(gen)
		deferred = maxi(deferred, gen.deferred_hole_collision_count())
		OS.delay_usec(500)
	t.check(gen.get_rebuild_id() > first_rebuild, "the edit rebuilt the terrain")
	t.check_eq(deferred, 0, "-1 outside the editor: never deferred")
	t.check_eq(_faces(chunk), _expected(gen, chunk), "the collider follows the edit at once")
	gen.queue_free()
