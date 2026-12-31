extends "res://addons/terrainy/tests/framework/test_case.gd"

## Register C2: a body spawned with the scene must be able to wait for the ground.
##
##   (b) `terrain_ready` fires exactly once, `is_ready()` is true inside the handler, a same-layout
##       rebuild does not fire it again, and a resize does;
##   (c) after the commit exactly one surface covers a sample point, within 0.05 m of the composed
##       height.
##
## Physics-query note: the whole suite runs inside a single frame, so `queue_free()`d nodes from an
## earlier case are still alive and still in the physics space while a later case runs. Every case
## therefore builds its terrain on **its own collision layer** and queries only that layer, instead
## of trusting an unfiltered ray.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")
const ChunkManager = preload("res://addons/terrainy/gen/build/chunk_manager.gd")

## Field plateau height the (a)/(c) cases ray at.
const PLATEAU := 8.0
## World XZ the (a)/(c) rays use: inside a composition cell, a chunk cell *and* a preview cell.
## A point exactly on a sample - (0, 0), the terrain center - sits on the shared edge of two
## heightfield triangles, and whether the ray hits there is a numerical coin flip. The product is
## fine either way; a test that wants a stable answer asks inside a cell.
const PROBE := Vector2(1.5, 1.5)
## Per-case collision layers. Deliberately not 1 (the default): a body left behind by a previous case
## would otherwise answer this case's rays, and `queue_free()` only runs at the end of the frame.
const LAYER_B := 1 << 7
const LAYER_C := 1 << 8

# --- (b) terrain_ready / is_ready() -------------------------------------------------------------

func test_b_terrain_ready_fires_once_and_is_ready_inside_the_handler() -> void:
	var gen := _plateau_generator(LAYER_B)
	var fired := [0]
	var ready_inside := [false]
	gen.terrain_ready.connect(func() -> void:
		fired[0] += 1
		ready_inside[0] = gen.is_ready())
	t.check(not gen.is_ready(), "not ready before anything was built")
	var built := _pump_until(gen, func() -> bool: return gen.is_ready())
	t.check(built, "the first build reaches ready")
	t.check_eq(fired[0], 1, "terrain_ready fired exactly once")
	t.check(ready_inside[0], "is_ready() is already true inside the handler")
	# A rebuild that keeps the layout: the collision under a body is still there, so no new signal.
	gen.force_rebuild()
	t.check(_pump_until(gen, func() -> bool: return not gen.is_rebuilding()), "the rebuild settles")
	t.check_eq(fired[0], 1, "a same-layout rebuild does not re-emit terrain_ready")
	t.check(gen.is_ready(), "is_ready() stays true across an edit")
	# A resize changes the chunk layout: the old shapes describe a terrain that no longer exists.
	gen.terrain_resolution = 64
	t.check(_pump_until(gen, func() -> bool: return fired[0] >= 2), "a resize re-emits terrain_ready")
	t.check_eq(fired[0], 2, "exactly once more, not once per frame")
	t.check(gen.is_ready(), "ready again after the resize")

# --- (c) after the commit: one floor, and it is the composed ground -----------------------------

func test_c_after_the_commit_exactly_one_floor_covers_the_sample_point() -> void:
	var gen := _plateau_generator(LAYER_C)
	t.check(_pump_until(gen, func() -> bool: return gen.is_ready()), "the build reaches ready")
	var chunks: int = gen.get_chunk_manager().chunks.size()
	t.check_eq(_chunk_shapes(gen), chunks, "every chunk carries its own shape")
	_resync_physics(gen)
	var point := PROBE
	var expected: float = gen.get_height_at(Vector3(point.x, 10000.0, point.y))
	# Bounded rays that stay above the ground: Godot 4.7's heightfield segment test is unreliable for
	# a segment that runs far past the shape's lowest sample (measured: over a floor whose data
	# bottoms out at 0, a 500..-500 ray misses while 100..1 hits), and the question here is the
	# surface at this column, not what exists a kilometre below it.
	var hit := _ray_down_to(gen, LAYER_C, point, expected + 50.0, expected - 2.0)
	t.check(not hit.is_empty(), "the sample point still has a floor (%s)" % _describe_hit(hit))
	if hit.is_empty():
		return
	t.check_almost_eq(float(hit["position"].y), expected,
		"the surviving floor is the composed height", 0.05)
	var collider = hit.get("collider")
	t.check(collider is StaticBody3D and String((collider as Node).get_parent().name).begins_with("Chunk_"),
		"answered by a chunk body (%s)" % _describe_hit(hit))
	# No doubled floor: nothing is stacked above the surface.
	var above := _ray_range(gen, LAYER_C,
		Vector3(point.x, expected + 0.05, point.y), Vector3(point.x, expected + 100.0, point.y))
	t.check(above.is_empty(), "nothing above the floor (no doubled floor) (%s)" % _describe_hit(above))

# --- helpers -----------------------------------------------------------------------------------

## A generator at 128 cells / 128 m with 32-cell chunks and a flat plateau at [constant PLATEAU] m.
## Its collision lives on [param layer], so this case's rays cannot see another case's bodies.
##
## It is parented to its own `SubViewport` with `own_world_3d`, i.e. its own `World3D` and physics
## space. The suite runs every case inside one frame, so the cases before this one left hundreds of
## bodies (queued for `queue_free`, freed only at the end of the frame) in the default space - and a
## ray query there stops finding a heightfield once that space has grown: measured, the same bounded
## ray answers in a fresh space and misses in the shared one. A private world asks the product
## question ("a ray at the spawn XZ hits the floor") without inheriting that state.
func _plateau_generator(layer: int) -> TerrainGenerator:
	var field := make_field(PLATEAU, Vector2(40, 40))
	field.domain_falloff = null
	var gen := make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.collision_range = 0.0
		g.collision_layer = layer
		g.collision_mask = layer)
	gen.add_child(field)
	var viewport := SubViewport.new()
	viewport.own_world_3d = true
	viewport.size = Vector2i(64, 64)
	spawn(viewport)
	viewport.add_child(gen)
	return gen

## Pump the generator's own frame step until [param predicate] holds. Cases run inside one frame, so
## nothing here may wait on a real frame; this is the same recipe `settle()` uses.
func _pump_until(gen: TerrainGenerator, predicate: Callable, budget_ms: int = 30000) -> bool:
	var deadline := Time.get_ticks_msec() + budget_ms
	while Time.get_ticks_msec() < deadline:
		step(gen)
		if predicate.call():
			return true
		OS.delay_usec(500)
	return false

func _chunk_shapes(gen: TerrainGenerator) -> int:
	var manager = gen.get_chunk_manager()
	if manager == null:
		return 0
	var n := 0
	for chunk in manager.chunks.values():
		if chunk.collision_shape != null and chunk.collision_shape.shape != null:
			n += 1
	return n

## Re-send every chunk body's transform to the physics server.
##
## The suite runs a whole case inside one frame, so no physics step happens between "a shape was
## assigned to a chunk body" and "a raycast asks about it". A chunk's CollisionShape3D is filled in
## long after its body entered the tree (`apply_collision`), and the body's broadphase entry keeps the
## AABB of a body without shapes until the next step recomputes it - in a game that step is 16 ms
## away, in here it never comes. Resending the body state is what one step does to the broadphase;
## it changes nothing about the shapes, the transforms or the terrain, so the rays below measure the
## product, not the harness.
func _resync_physics(gen: TerrainGenerator) -> void:
	var manager = gen.get_chunk_manager()
	if manager == null:
		return
	for chunk in manager.chunks.values():
		if chunk.static_body != null and chunk.static_body.is_inside_tree():
			PhysicsServer3D.body_set_state(chunk.static_body.get_rid(),
				PhysicsServer3D.BODY_STATE_TRANSFORM, chunk.static_body.global_transform)

func _ray_down_to(gen: TerrainGenerator, layer: int, point: Vector2, from_y: float, to_y: float) -> Dictionary:
	return _ray_range(gen, layer, Vector3(point.x, from_y, point.y), Vector3(point.x, to_y, point.y))

func _ray_range(gen: TerrainGenerator, layer: int, from: Vector3, to: Vector3) -> Dictionary:
	return _cast(gen.get_world_3d(), layer, from, to)

func _cast(world: World3D, layer: int, from: Vector3, to: Vector3) -> Dictionary:
	if world == null:
		return {}
	var space := world.direct_space_state
	if space == null:
		return {}
	var query := PhysicsRayQueryParameters3D.create(from, to, layer)
	query.collide_with_areas = false
	query.collide_with_bodies = true
	return space.intersect_ray(query)

## One-line description of a ray result, for assertion messages.
func _describe_hit(hit: Dictionary) -> String:
	if hit.is_empty():
		return "miss"
	var collider = hit.get("collider")
	var who := "?"
	if collider is Node:
		var node: Node = collider
		who = String(node.name)
		if node.get_parent() != null:
			who = String(node.get_parent().name) + "/" + who
	else:
		who = str(collider)
	return "hit %s at y=%.3f" % [who, float(hit.get("position", Vector3.ZERO).y)]

