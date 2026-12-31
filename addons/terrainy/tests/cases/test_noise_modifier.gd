extends "res://addons/terrainy/tests/framework/test_case.gd"

## The noise modifier ("Roughen"): relief layers added to the terrain inside a mask.

const TerrainGrid = preload("res://addons/terrainy/gen/eval/terrain_grid.gd")

func _layer(weight: float = 2.0, frequency: float = 0.1, layer_seed: int = 3) -> TerrainReliefSource:
	var layer := TerrainReliefSource.new()
	layer.weight = weight
	layer.noise.frequency = frequency
	layer.noise_seed = layer_seed
	return layer

## A Roughen at [param pos] acting through a region mask of [param size]. The mask has a hard edge
## unless [param soft], so inside it the added height is the relief itself.
func _roughen(pos: Vector3 = Vector3.ZERO, size: Vector2 = Vector2(20, 20), soft: bool = false) -> TerrainNoiseModifier:
	var mod := TerrainNoiseModifier.new()
	mod.name = "Roughen"
	mod.position = pos
	mod.relief_layers = [_layer()] as Array[TerrainReliefSource]
	var mask := TerrainMaskRegion.new()
	mask.size = size
	if not soft:
		mask.falloff = null
	mod.mask = mask
	return mod

## What layer [param index] of [param mod] yields at a world XZ, worked out from the node alone:
## the layer's noise with the generator's seed folded in, looked up in the node's local space.
func _relief(gen: TerrainGenerator, mod: TerrainNoiseModifier, x: float, z: float, index: int = 0) -> float:
	var layer := mod.relief_layers[index]
	var noise := layer.noise.duplicate() as FastNoiseLite
	noise.seed = layer.effective_seed(gen.noise_seed)
	var local := mod.global_transform.affine_inverse() * Vector3(x, mod.global_position.y, z)
	return noise.get_noise_2d(local.x, local.z) * layer.weight + layer.offset

func _bytes(gen: TerrainGenerator) -> PackedByteArray:
	return gen.get_final_map().data.to_byte_array()

func test_noise_is_added_inside_the_mask_and_nowhere_else() -> void:
	var hill := make_field(6.0, Vector2(50, 50))
	var gen := build(make_generator(), [hill])
	var smooth := {}
	for z in range(-30, 31, 3):
		for x in range(-30, 31, 3):
			smooth[Vector2(x, z)] = h_at(gen, x, z)
	var mod := _roughen(Vector3(8, 0, -6))
	gen.add_child(mod)
	gen.rebuild_now()
	var inside := 0
	var moved := 0
	for at: Vector2 in smooth:
		var delta: float = h_at(gen, at.x, at.y) - smooth[at]
		if at.distance_to(Vector2(8, -6)) < 9.5:
			inside += 1
			t.check_almost_eq(delta, _relief(gen, mod, at.x, at.y), "inside: the terrain plus the relief at %s" % at, 1e-4)
			if absf(delta) > 0.05:
				moved += 1
		elif at.distance_to(Vector2(8, -6)) > 10.5:
			t.check_eq(delta, 0.0, "outside the mask nothing changes at %s" % at)
	t.check(inside >= 20 and moved > inside / 2, "the patch is visibly rough (%d of %d samples moved)" % [moved, inside])
	# A soft mask fades the relief toward its edge instead of ending it.
	(mod.mask as TerrainMaskRegion).falloff = TerrainMaskRegion.new().falloff
	hill.enabled = false
	gen.rebuild_now()
	var faded := 0.0
	var whole := 0.0
	for z in range(-10, -1):
		faded += absf(h_at(gen, 17, z))
		whole += absf(_relief(gen, mod, 17, z))
	t.check(whole > 0.1 and faded < whole * 0.5, "near a soft edge the relief is faded (%.3f of %.3f)" % [faded, whole])
	t.check_almost_eq(h_at(gen, 9, -4), _relief(gen, mod, 9, -4), "and whole in the middle", 1e-4)

func test_strength_scales_the_relief_and_zero_changes_nothing() -> void:
	var hill := make_field(6.0, Vector2(50, 50))
	var gen := build(make_generator(), [hill])
	var plain := _bytes(gen)
	var base := h_at(gen, -3, 5)
	var mod := _roughen(Vector3(-5, 0, 4))
	gen.add_child(mod)
	gen.rebuild_now()
	t.check(_bytes(gen) != plain, "at full strength the terrain changes")
	var relief := _relief(gen, mod, -3, 5)
	t.check(absf(relief) > 0.01, "the probe has relief to scale (%.3f)" % relief)
	t.check_almost_eq(h_at(gen, -3, 5), base + relief, "all of it at full strength", 1e-4)
	mod.strength = 0.25
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -3, 5), base + 0.25 * relief, "a quarter strength adds a quarter of the relief", 1e-4)
	mod.strength = 0.0
	gen.rebuild_now()
	t.check_eq(_bytes(gen), plain, "strength 0 leaves every height exactly as it was")
	mod.strength = 5.0
	t.check_eq(mod.strength, 1.0, "the strength stops at 1: the layers carry the amplitude")
	mod.relief_layers[0].weight = 4.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, -3, 5), base + 2.0 * relief, "twice the amount of the layer is twice the relief", 1e-4)
	# Without an active layer the modifier is a no-op, and says so.
	mod.relief_layers[0].enabled = false
	gen.rebuild_now()
	t.check_eq(_bytes(gen), plain, "a muted stack adds nothing")
	t.check("No relief layer adds anything" in "\n".join(mod._get_configuration_warnings()), "and the scene tree warns about it")
	mod.relief_layers[0].enabled = true
	t.check(not ("No relief layer" in "\n".join(mod._get_configuration_warnings())), "the warning goes with the layer back on")

func test_layers_stack_like_a_fields_relief() -> void:
	var gen := build(make_generator())
	var mod := _roughen()
	var second := _layer(1.0, 0.3, 9)
	second.offset = 0.5
	mod.relief_layers = [mod.relief_layers[0], second] as Array[TerrainReliefSource]
	gen.add_child(mod)
	gen.rebuild_now()
	var a := _relief(gen, mod, 3, -2, 0)
	var b := _relief(gen, mod, 3, -2, 1)
	t.check_almost_eq(h_at(gen, 3, -2), a + b, "Add layers sum, offset included", 1e-4)
	second.blend = TerrainReliefSource.Blend.MULTIPLY
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 3, -2), a * (1.0 + b), "a Multiply layer scales what the layers above it added", 1e-4)
	second.follow_profile = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 3, -2), a * (1.0 + b), "follow_profile means nothing to a modifier", 1e-4)
	# Stretch and rotation are the layer's, as on a field.
	second.enabled = false
	mod.relief_layers[0].scale = Vector2(4, 1)
	mod.relief_layers[0].rotation = PI * 0.5
	gen.rebuild_now()
	var layer := mod.relief_layers[0]
	var noise := layer.noise.duplicate() as FastNoiseLite
	noise.seed = layer.effective_seed(gen.noise_seed)
	t.check_almost_eq(h_at(gen, 3, -2), noise.get_noise_2d(2.0 / 4.0, 3.0) * layer.weight, "a layer's rotation and scale turn and stretch its lookup", 1e-4)

func test_the_noise_is_anchored_to_the_node() -> void:
	var gen := build(make_generator())
	var mod := _roughen(Vector3(-10, 0, -8), Vector2(16, 16))
	gen.add_child(mod)
	gen.rebuild_now()
	var offsets := [Vector2(0, 0), Vector2(3, 1), Vector2(-4, 2), Vector2(2, -5), Vector2(-3, -3)]
	var before := []
	for o: Vector2 in offsets:
		before.append(h_at(gen, -10 + o.x, -8 + o.y))
	var fixed := h_at(gen, -6, -6)
	mod.position = Vector3(-7, 0, -5)
	gen.rebuild_now()
	for i in offsets.size():
		var o: Vector2 = offsets[i]
		t.check_almost_eq(h_at(gen, -7 + o.x, -5 + o.y), before[i], "the same relief, %s from the node's new place" % o, 1e-5)
	t.check(absf(h_at(gen, -6, -6) - fixed) > 1e-3, "a point on the ground gets other relief once the node has moved")
	t.check_eq(h_at(gen, -16, -12), 0.0, "and where only the old patch was, the ground is flat again")
	# Turning the node turns the pattern with it.
	mod.rotation.y = PI * 0.5
	gen.rebuild_now()
	for i in offsets.size():
		var o: Vector2 = offsets[i]
		var turned := Vector3(o.x, 0, o.y).rotated(Vector3.UP, PI * 0.5)
		t.check_almost_eq(h_at(gen, -7 + turned.x, -5 + turned.z), before[i], "turned a quarter, %s lands where the node's axes point" % o, 1e-4)
	# The generator carries its children: moving the whole terrain moves nothing on it.
	mod.rotation.y = 0.0
	gen.rebuild_now()
	var local := h_at(gen, -7 + 3, -5 + 1)
	gen.position = Vector3(40, 5, -20)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 40 - 7 + 3, -20 - 5 + 1), local, "a moved generator keeps its relief", 1e-5)

func test_layer_and_seed_edits_reach_the_terrain() -> void:
	var gen := build(make_generator())
	var mod := _roughen()
	gen.add_child(mod)
	gen.rebuild_now()
	var seen := {_bytes(gen): "as built"}
	var edits := [
		["a layer's amount", func(): mod.relief_layers[0].weight = 3.5],
		["a noise's frequency", func(): mod.relief_layers[0].noise.frequency = 0.23],
		["a layer's seed", func(): mod.relief_layers[0].noise_seed = 77],
		["the generator's seed", func(): gen.noise_seed = 4],
		["a new stack", func(): mod.relief_layers = [_layer(1.0, 0.4, 12)] as Array[TerrainReliefSource]],
		["one more layer", func(): mod.relief_layers = [mod.relief_layers[0], _layer(0.5, 0.6, 2)] as Array[TerrainReliefSource]],
		["the node's place", func(): mod.position = Vector3(2, 0, 1)],
	]
	for edit in edits:
		var what: String = edit[0]
		var signature: String = gen.get_compose_signature()
		edit[1].call()
		gen.rebuild_now()
		t.check(gen.get_compose_signature() != signature, "%s changes the compose signature" % what)
		var bytes := _bytes(gen)
		t.check(not seen.has(bytes), "%s changes the terrain (not the same as %s)" % [what, seen.get(bytes, "")])
		seen[bytes] = what
	# A layer taken off the stack no longer triggers anything.
	var dropped := mod.relief_layers[0]
	mod.relief_layers = [] as Array[TerrainReliefSource]
	var revision := mod.revision
	dropped.weight = 9.0
	t.check_eq(mod.revision, revision, "a removed layer is no longer listened to")

## Rebuild after an edit with the dirty-rect compose allowed, then recompose the same plan in full.
func _window_then_full(gen: TerrainGenerator, edit: Callable) -> Dictionary:
	edit.call()
	gen.use_dirty_rect_compose = true
	gen.rebuild_now()
	var windowed: int = diagnostics_of(gen).counter("dirty_rect_composes")
	var a := _bytes(gen)
	gen.use_dirty_rect_compose = false
	gen.get_state().compose_signature = ""
	gen.rebuild_now()
	var b := _bytes(gen)
	gen.use_dirty_rect_compose = true
	return {"windowed": windowed, "same": a == b}

func test_a_windowed_rebuild_equals_a_full_rebuild() -> void:
	var big := make_field(4.0, Vector2(256, 256))
	big.domain_falloff = null
	var hill := make_field(8.0, Vector2(60, 60), Vector3(30, 0, -20))
	var mod := _roughen(Vector3(41.3, 0, -27.7), Vector2(24, 17), true)
	mod.rotation.y = 0.4
	mod.relief_layers = [_layer(2.0, 0.11, 3), _layer(0.6, 0.37, 8)] as Array[TerrainReliefSource]
	mod.relief_layers[1].scale = Vector2(3, 1)
	var gen := build(make_generator(256, 256.0), [big, hill, mod])
	var rough := h_at(gen, 41, -28)
	var r := _window_then_full(gen, func(): mod.relief_layers[0].weight = 5.0)
	t.check_eq(r["windowed"], 1, "a layer edit recomposes a window, not the terrain")
	t.check(r["same"], "and the window equals the full compose byte for byte")
	t.check(absf(h_at(gen, 41, -28) - rough) > 1e-3, "the edit reached the heights")
	r = _window_then_full(gen, func(): mod.position += Vector3(-13.5, 0, 9.25))
	t.check_eq(r["windowed"], 1, "moving the node recomposes a window")
	t.check(r["same"], "identical to the full compose: the noise does not depend on the window")
	r = _window_then_full(gen, func(): mod.strength = 0.4)
	t.check(r["windowed"] == 1 and r["same"], "a strength edit too")
	# An edit next to the patch (a window that only cuts through it) leaves the relief as it is.
	r = _window_then_full(gen, func(): hill.profile_height = 11.0)
	t.check(r["windowed"] == 1 and r["same"], "a neighbour's edit recomposes part of the patch, identically")
	r = _window_then_full(gen, func(): mod.enabled = false)
	t.check(r["windowed"] == 1 and r["same"], "switching it off restores the ground below it")

func test_the_noise_pass_does_not_depend_on_threads_or_on_the_map_rect() -> void:
	var grid := TerrainGrid.new(256, 76.8)
	var mod := _roughen(Vector3(3.3, 2.0, -4.1), Vector2(40, 30), true)
	mod.rotation.y = 0.7
	spawn(mod)
	var context := {"grid": grid, "generator_xform": Transform3D.IDENTITY, "noise_seed": 5}
	var snap = mod.make_snapshot(context)
	var serial := HMap.new(grid.full_rect(), 1.5)
	var banded := HMap.new(grid.full_rect(), 1.5)
	t.check(snap.apply(serial, grid, 0.0, 1.0, 1), "the serial pass finishes")
	t.check(snap.apply(banded, grid, 0.0, 1.0, 8), "the banded pass finishes")
	t.check_eq(banded.data.to_byte_array(), serial.data.to_byte_array(), "eight bands give the bytes of one")
	t.check(serial.min_max().x < 1.4 and serial.min_max().y > 1.6, "and the map did get rougher")
	# A map that covers only part of the grid gets the relief of that part.
	var part := Rect2i(100, 90, 70, 61)
	var window := HMap.new(part, 1.5)
	t.check(snap.apply(window, grid, 0.0, 1.0, 4), "the pass over a window finishes")
	t.check_eq(window.data.to_byte_array(), serial.extract(part).data.to_byte_array(), "a window holds what the full map holds there")
	# The snapshot owns its noise: editing the node afterwards cannot reach a pass in flight.
	mod.relief_layers[0].noise.frequency = 0.9
	var later := HMap.new(grid.full_rect(), 1.5)
	snap.apply(later, grid, 0.0, 1.0, 1)
	t.check_eq(later.data.to_byte_array(), serial.data.to_byte_array(), "a snapshot is not changed by a later edit of the node")
	t.check(mod.make_snapshot(context).signature != snap.signature, "which a new snapshot signs for")
	context["noise_seed"] = 6
	var reseeded = mod.make_snapshot(context)
	context["noise_seed"] = 5
	t.check(reseeded.signature != mod.make_snapshot(context).signature, "the generator's seed is part of the signature")
	t.check(not snap.reads_neighbours() and not snap.uses_target_height(), "the op is pointwise: no halo, no datum")

func test_a_local_noise_roughens_only_its_field_and_a_group_noise_its_group() -> void:
	var hill := make_field(10.0, Vector2(30, 30), Vector3(-12, 0, 0))
	var local := _roughen(Vector3.ZERO, Vector2(200, 200))
	hill.add_child(local)
	local.space = TerrainTypes.Space.LOCAL
	var gen := build(make_generator(), [hill])
	t.check_eq(h_at(gen, 20, 20), 0.0, "a Local noise leaves the ground outside its field alone")
	local.enabled = false
	gen.rebuild_now()
	var smooth_flank := h_at(gen, -10, 1)
	local.enabled = true
	gen.rebuild_now()
	t.check(absf(h_at(gen, -10, 1) - smooth_flank) > 1e-3, "and roughens the field itself")
	# In a group the modifier marks what it touched, so the group blends the relief in.
	local.enabled = false
	var group := TerrainFieldGroup.new()
	var patch := _roughen(Vector3(15, 0, 15), Vector2(12, 12))
	group.add_child(patch)
	gen.add_child(group)
	gen.rebuild_now()
	t.check(absf(_relief(gen, patch, 17, 16)) > 0.01, "the probe has relief")
	t.check_almost_eq(h_at(gen, 17, 16), _relief(gen, patch, 17, 16), "a group whose only child is a noise still adds it", 1e-4)
	t.check_eq(h_at(gen, 15, 25), 0.0, "inside its mask only")
