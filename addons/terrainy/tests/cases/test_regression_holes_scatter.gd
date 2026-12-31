extends "res://addons/terrainy/tests/framework/test_case.gd"

## Regression sweep, area **holes-scatter**: TerrainHoleNode (3 exports) and TerrainScatterNode (19).
##
## Everything is asserted on data that exists headless: the hole map and the cut mesh/collider, the
## instance transforms [ScatterBuilder.place] produced, the MultiMesh wiring, the navigation polygons
## and the refresh counters. The MultiMesh *buffer* itself lives in the RenderingServer and is not
## stored by the dummy renderer, so the transforms are read from `chunk.scatter_transforms` - the
## exact array that is copied into the buffer - and the buffer is only checked for size and mesh.
##
## A defect in this file is a `t.skip("KNOWN GAP: ...")` beside the observation, never a red test:
## the sweep cards share one branch and one suite.

const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")

# --- helpers -------------------------------------------------------------------------------

## A scatter node on GLOBAL scope (no field ancestor would otherwise mean "unscoped" anyway, this
## just makes the intent explicit), so the tests that are not about scope do not depend on it.
func _scatter(density: float = 5.0) -> TerrainScatterNode:
	var s := TerrainScatterNode.new()
	s.mesh = BoxMesh.new()
	s.density = density
	s.placement_scope = TerrainTypes.Space.GLOBAL
	return s

func _placed(gen: TerrainGenerator, s: TerrainScatterNode) -> Array[Transform3D]:
	return ScatterBuilder.collect(gen, s)

## MultiMeshInstance3D nodes a chunk currently holds for [param s] (INTERNAL children, so the
## chunk's own dictionary is the reliable handle).
func _live_mmis(gen: TerrainGenerator, s: TerrainScatterNode) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi = chunk.scatter.get(s.get_instance_id())
		if mmi != null and is_instance_valid(mmi) and not mmi.is_queued_for_deletion():
			n += 1
	return n

func _same_transforms(a: Array[Transform3D], b: Array[Transform3D]) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		if a[i] != b[i]:
			return false
	return true

func _hole_samples(gen: TerrainGenerator) -> int:
	var map = gen.get_hole_map()
	if map == null:
		return 0
	var n := 0
	var data: PackedFloat32Array = map.data
	for value in data:
		if value >= 0.5:
			n += 1
	return n

## Independent re-derivation of [ScatterBuilder.place]'s slope estimate, so the slope filter can be
## checked against the map instead of against itself.
func _slope_at(gen: TerrainGenerator, x: float, z: float) -> float:
	var grid = gen.get_grid()
	var fm = gen.get_final_map()
	if fm == null:
		return 0.0
	var g: Vector2 = grid.sample_of(Vector2(x, z))
	var inv2c: float = 1.0 / (2.0 * grid.cell)
	var dx: float = (fm.sample_bilinear(g.x + 1.0, g.y) - fm.sample_bilinear(g.x - 1.0, g.y)) * inv2c
	var dz: float = (fm.sample_bilinear(g.x, g.y + 1.0) - fm.sample_bilinear(g.x, g.y - 1.0)) * inv2c
	return rad_to_deg(atan(sqrt(dx * dx + dz * dz)))

func _nav_gen() -> TerrainGenerator:
	return make_generator(64, 64.0, func(g: TerrainGenerator) -> void:
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.use_multithreading = false
		g.navigation_tile_chunks = 4)

func _nav_area(gen: TerrainGenerator) -> float:
	var area := 0.0
	for mesh in gen.get_navigation_meshes().values():
		var v: PackedVector3Array = mesh.get_vertices()
		for i in mesh.get_polygon_count():
			var p: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, p.size() - 1):
				area += 0.5 * absf((v[p[k]] - v[p[0]]).cross(v[p[k + 1]] - v[p[0]]).y)
	return area

## Mesh triangle count of a chunk's render mesh.
func _mesh_indices(chunk) -> int:
	var mesh: Mesh = chunk.mesh_instance.mesh
	if mesh == null:
		return 0
	return mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX].size()

# --- TerrainHoleNode: hole_shape ------------------------------------------------------------

## The three shapes must not be interchangeable. A volume 8 m across is centred 3 m *below* the
## surface, so at the surface the cylinder still cuts a 4 m radius disc, the sphere only
## 4*sqrt(1-(3/4)^2) = 2.65 m and the box keeps its full square to the corner. Three probe points
## therefore separate all three shapes:
##   (2,0) inside every shape | (3,0) out of the sphere | (3,3) out of the cylinder (diagonal 4.24).
func test_hole_shapes_cut_different_silhouettes() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 8, 8)
	var gen := build(make_generator(), [hole])
	var surface := h_at(gen, 0.0, 0.0)
	hole.position = Vector3(0.0, surface - 3.0, 0.0)
	gen.rebuild_now()
	t.check(not TerrainyAPI.get_hole_at(gen, Vector3(100, 0, 100)), "no hole outside the extent")
	var probe := func(x: float, z: float) -> bool:
		return TerrainyAPI.get_hole_at(gen, Vector3(x, 0.0, z))
	hole.hole_shape = TerrainHoleNode.HoleShape.CYLINDER
	gen.rebuild_now()
	t.check(probe.call(2.0, 0.0), "cylinder cuts 2 m off the axis")
	t.check(probe.call(3.0, 0.0), "cylinder cuts 3 m off the axis")
	t.check(not probe.call(3.0, 3.0), "cylinder leaves the 4.24 m diagonal solid")
	hole.hole_shape = TerrainHoleNode.HoleShape.BOX
	gen.rebuild_now()
	t.check(probe.call(3.0, 3.0), "box cuts its corner (the difference to a cylinder)")
	hole.hole_shape = TerrainHoleNode.HoleShape.SPHERE
	gen.rebuild_now()
	t.check(probe.call(2.0, 0.0), "sphere cuts 2 m off the axis at the surface")
	t.check(not probe.call(3.0, 0.0), "a sphere 3 m up is only 2.65 m wide, unlike the cylinder")

# --- TerrainHoleNode: size ------------------------------------------------------------------

func test_hole_size_sets_the_cut_extent_and_is_clamped() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 100, 8)
	var gen := build(make_generator(), [hole])
	hole.position = Vector3(0.0, h_at(gen, 0.0, 0.0), 0.0)
	gen.rebuild_now()
	var small := _hole_samples(gen)
	t.check(small > 30, "an 8 m cylinder holes a disc of samples (%d)" % small)
	hole.size = Vector3(16, 100, 16)
	gen.rebuild_now()
	var big := _hole_samples(gen)
	t.check(big > small * 3 and big < small * 5, "16 m cuts ~4x the area of 8 m (%d vs %d)" % [big, small])
	# The setter clamps `size` to 0.01 m: a degenerate extent stays a legal box (exactly the sample
	# under the hole's centre) instead of becoming an inverted volume that cuts nothing.
	hole.size = Vector3.ZERO
	gen.rebuild_now()
	t.check(hole.size == Vector3(0.01, 0.01, 0.01), "a zero size is clamped to 0.01 m")
	t.check(TerrainyAPI.get_hole_at(gen, Vector3.ZERO), "and the clamped hole still cuts its centre sample")
	t.check_eq(_hole_samples(gen), 1, "exactly one sample is cut")
	hole.size = Vector3(-8, -8, -8)
	t.check(hole.size == Vector3(0.01, 0.01, 0.01), "a negative size is clamped as well")

# --- TerrainHoleNode: the cut reaches mesh + collider, never the height map -------------------

func test_hole_cuts_mesh_and_collider_but_not_the_heightmap() -> void:
	var plain := build(make_generator(), [])
	var reference := h_at(plain, 0.0, 0.0)
	var plain_chunk = plain.get_chunk_manager().chunk_at_world(Vector2(1.0, 1.0))
	var full := _mesh_indices(plain_chunk)
	t.check(plain_chunk.collision_shape.shape is HeightMapShape3D, "an unholed chunk collides as a heightfield")
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 100, 8)
	var gen := build(make_generator(), [hole])
	var chunk = gen.get_chunk_manager().chunk_at_world(Vector2(0.5, 0.5))
	t.check(chunk.has_holes, "the chunk knows it is holed")
	t.check(_mesh_indices(chunk) < full, "triangles are removed from the render mesh (%d of %d)" % [
		_mesh_indices(chunk), full])
	t.check(chunk.collision_shape.shape is ConcavePolygonShape3D, "a holed chunk collides as a trimesh")
	# No triangle of the collider reaches into the hole: the boundary ring sits on the 4 m rim.
	var faces: PackedVector3Array = chunk.collision_shape.shape.get_faces()
	var centre: Vector2 = chunk.world_bounds.get_center()
	var nearest := 1.0e9
	for v in faces:
		nearest = minf(nearest, Vector2(centre.x + v.x, centre.y + v.z).length())
	t.check(nearest > 2.5, "the collision mesh has no triangle inside the hole (nearest %.2f m)" % nearest)
	# The height map is untouched: a hole is a render/collision cut, not a height edit.
	t.check_almost_eq(h_at(gen, 0.0, 0.0), reference, "the composed height under the hole is unchanged", 1e-5)
	t.check(not gen.get_final_map().data.is_empty(), "the composed map is still published")

# --- TerrainHoleNode: punches_navigation ----------------------------------------------------

func test_punches_navigation_only_punches_navigation() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(16, 100, 16)
	hole.position = Vector3(-16, 0, -16)
	var gen := build(_nav_gen(), [hole])
	gen.bake_navigation(true)
	var area_without_punch := _nav_area(gen)
	var mesh_before := _mesh_indices(gen.get_chunk_manager().chunk_at_world(Vector2(-15, -15)))
	var faces_before: PackedVector3Array = gen.get_chunk_manager().chunk_at_world(
		Vector2(-15, -15)).collision_shape.shape.get_faces()
	t.check(area_without_punch > 0.0, "the navmesh baked (%.0f m^2)" % area_without_punch)
	hole.punches_navigation = true
	gen.rebuild_now()
	gen.bake_navigation(true)
	t.check(_nav_area(gen) < area_without_punch - 50.0, "the flag removes navigable area (%.0f -> %.0f)" % [
		area_without_punch, _nav_area(gen)])
	# The cut itself is not the flag's business: mesh and collider must be identical.
	t.check_eq(_mesh_indices(gen.get_chunk_manager().chunk_at_world(Vector2(-15, -15))), mesh_before,
		"the render mesh is the same with the flag on")
	var faces_after: PackedVector3Array = gen.get_chunk_manager().chunk_at_world(
		Vector2(-15, -15)).collision_shape.shape.get_faces()
	t.check_eq(faces_after.size(), faces_before.size(), "the collider is the same with the flag on")

# --- Both nodes: the inherited blend scope is hidden but still stored -------------------------

func test_blend_space_is_hidden_on_holes_and_scatter() -> void:
	for node in [TerrainHoleNode.new(), TerrainScatterNode.new()] as Array[Node]:
		var usage := -1
		for prop in node.get_property_list():
			if String(prop["name"]) == "space":
				usage = int(prop["usage"])
		t.check(usage >= 0, "%s still exposes `space` (storage compatibility)" % node.get_class())
		t.check(not (usage & PROPERTY_USAGE_EDITOR), "%s hides `space` from the inspector" % node.get_class())
		t.check(bool(usage & PROPERTY_USAGE_STORAGE), "%s still stores `space`" % node.get_class())
		node.free()

# --- TerrainScatterNode: mesh / material_override / cast_shadows wiring ----------------------

func test_multimesh_wiring_mesh_material_and_shadows() -> void:
	var s := _scatter(5.0)
	var mat := StandardMaterial3D.new()
	s.material_override = mat
	var gen := build(make_generator(), [s])
	var seen := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi: MultiMeshInstance3D = chunk.scatter.get(s.get_instance_id())
		if mmi == null:
			continue
		seen += 1
		t.check(mmi.multimesh != null and mmi.multimesh.mesh == s.mesh, "chunk %s carries the node's mesh" % chunk.key)
		t.check_eq(mmi.multimesh.instance_count, chunk.scatter_transforms[s.get_instance_id()].size(),
			"the buffer is sized to the placed instances")
		t.check(mmi.material_override == mat, "material_override reaches the MultiMesh")
		t.check_eq(mmi.cast_shadow, GeometryInstance3D.SHADOW_CASTING_SETTING_ON, "shadows default to ON")
	t.check_eq(seen, 4, "one MultiMesh per chunk")
	var before := _placed(gen, s).size()
	s.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	t.check(settle(gen), "settled after the shadow flag")
	for chunk in gen.get_chunk_manager().chunks.values():
		var mmi: MultiMeshInstance3D = chunk.scatter.get(s.get_instance_id())
		if mmi != null:
			t.check_eq(mmi.cast_shadow, GeometryInstance3D.SHADOW_CASTING_SETTING_OFF, "cast_shadows OFF is applied")
	t.check_eq(_placed(gen, s).size(), before, "and it only touches the instance flag")
	# No mesh, no instances: the buffer is not created either.
	s.mesh = null
	t.check(settle(gen), "settled after clearing the mesh")
	t.check_eq(_placed(gen, s).size(), 0, "a null mesh places nothing")
	t.check_eq(_live_mmis(gen, s), 0, "and leaves no empty MultiMesh behind")

# --- TerrainScatterNode: density ------------------------------------------------------------

func test_density_zero_and_extremes() -> void:
	var s := _scatter(0.0)
	var gen := build(make_generator(), [s])
	t.check_eq(_placed(gen, s).size(), 0, "density 0 places nothing")
	t.check_eq(_live_mmis(gen, s), 0, "density 0 creates no MultiMesh")
	s.density = 20.0
	t.check(settle(gen), "settled after raising the density")
	var dense := _placed(gen, s).size()
	# 64 m x 64 m at 20 per 100 m^2.
	t.check(dense > 700 and dense < 900, "density 20 is 20 per 100 m^2 (%d, expected ~819)" % dense)
	t.check_almost_eq(s.spacing(), sqrt(100.0 / 20.0), "spacing() follows the density", 1e-5)
	# The per-chunk ceiling: above 400 000 candidates the spacing is scaled until the chunk fits, so a
	# density that high still places (fewer) props. It used to bail out and place nothing at all while
	# its warning said the density was "clamped" (register IX15).
	s.density = 1000000.0
	s.max_instances_per_chunk = 100
	t.check(settle(gen), "settled with the extreme density")
	var note: Dictionary = ScatterBuilder.notes_for(s)
	t.check_eq(String(note.get("kind", "")), "thinned", "1e6 per 100 m^2 is thinned to fit the ceiling")
	t.check_eq(int(note.get("factor", 0)), 6, "a 0.01 m spacing on a 32 m chunk scales by 6 (0.06 m)")
	t.check(int(note.get("candidates", 0)) <= ScatterBuilder.MAX_CANDIDATES_PER_CHUNK,
		"and the thinned grid fits (%d)" % int(note.get("candidates", 0)))
	t.check(_placed(gen, s).size() > 0, "so it still places props (%d)" % _placed(gen, s).size())
	t.check_eq(_live_mmis(gen, s), 4, "one MultiMesh per chunk")

# --- TerrainScatterNode: noise_seed ---------------------------------------------------------

func test_noise_seed_is_the_only_placement_input() -> void:
	var s := _scatter(5.0)
	var gen := build(make_generator(), [s])
	var first := _placed(gen, s)
	t.check(first.size() > 20, "instances placed (%d)" % first.size())
	gen.rebuild_now()
	t.check(settle(gen), "settled after a rebuild")
	t.check(_same_transforms(_placed(gen, s), first), "a rebuild reproduces the instances bit for bit")
	s.noise_seed = 12345
	t.check(settle(gen), "settled after reseeding")
	var reseeded := _placed(gen, s)
	t.check(reseeded.size() > 0, "the reseeded node still places")
	t.check(not _same_transforms(reseeded, first), "another seed moves the instances")
	s.noise_seed = 0
	t.check(settle(gen), "settled after restoring the seed")
	t.check(_same_transforms(_placed(gen, s), first), "the original seed reproduces the original instances")

# --- TerrainScatterNode: masks are a keep probability ---------------------------------------

func test_masks_act_as_a_keep_probability() -> void:
	var s := _scatter(50.0)
	var m := TerrainMaskRegion.new()
	m.shape = 0  # circle
	m.size = Vector2(32, 32)
	m.offset = Vector2.ZERO
	m.relative_to_owner = false
	s.masks = [m]
	var gen := build(make_generator(), [s])
	var inner := 0
	var falloff := 0
	var outside := 0
	for xf in _placed(gen, s):
		var r := Vector2(xf.origin.x, xf.origin.z).length()
		if r < 8.0:
			inner += 1
		elif r > 12.0 and r < 15.5:
			falloff += 1
		elif r >= 16.5:
			outside += 1
	var inner_density := float(inner) / (PI * 64.0)
	var falloff_density := float(falloff) / (PI * (15.5 * 15.5 - 144.0))
	t.check(inner > 0 and falloff > 0, "instances land inside the mask and in its falloff (%d / %d)" % [
		inner, falloff])
	t.check(inner_density > falloff_density * 2.0, "the falloff is a density gradient (%.3f vs %.3f per m^2)" % [
		inner_density, falloff_density])
	t.check_eq(outside, 0, "and the mask is zero outside its footprint")
	# A hard edge (no falloff curve) is a boundary instead: nothing at all survives past the rim.
	m.falloff = null
	t.check(settle(gen), "settled after clearing the falloff")
	var hard_outside := 0
	for xf in _placed(gen, s):
		if Vector2(xf.origin.x, xf.origin.z).length() >= 16.0:
			hard_outside += 1
	t.check_eq(hard_outside, 0, "a falloff-less mask is a hard edge")

## The placement RNG is `hash([generator.noise_seed, scatter.noise_seed])` (scatter_builder.gd) and the
## refresh key carries the placement seed (`placement_key()`), so a reseed re-places the props even on
## ground whose composed heights do not move. This case used to assert the opposite - "the generator
## seed is not part of the refresh key", the transforms stayed bit-identical (register IX16).
func test_generator_seed_re_scatters_through_the_refresh_key() -> void:
	var s := _scatter(5.0)
	var gen := build(make_generator(), [s])
	var before := _placed(gen, s)
	t.check(before.size() > 20, "instances placed (%d)" % before.size())
	var key_before: int = gen.placement_key()
	gen.noise_seed = 987654
	t.check(settle(gen), "settled after reseeding the generator")
	t.check_not_eq(gen.placement_key(), key_before, "the placement key carries the generator seed")
	var after := _placed(gen, s)
	t.check(not _same_transforms(after, before), "a reseed on flat ground re-places the instances")
	t.check(absi(after.size() - before.size()) <= before.size() / 20,
		"and the same flat ground places about the same count (%d vs %d, only the jitter moved)" % [
			after.size(), before.size()])

func test_mask_edit_refreshes_instances_without_a_rebuild() -> void:
	var s := _scatter(20.0)
	var m := TerrainMaskRegion.new()
	m.shape = 0
	m.size = Vector2(32, 32)
	m.relative_to_owner = false
	s.masks = [m]
	var gen := build(make_generator(), [s])
	var wide := _placed(gen, s).size()
	var rebuilds: int = gen.get_diagnostics()["rebuild_id"]
	t.check(wide > 0, "instances inside the wide mask (%d)" % wide)
	m.size = Vector2(8, 8)
	t.check(settle(gen), "settled after the mask edit")
	var narrow := _placed(gen, s).size()
	t.check(narrow > 0 and narrow < wide / 2, "a smaller mask removes instances (%d -> %d)" % [wide, narrow])
	t.check_eq(gen.get_diagnostics()["rebuild_id"], rebuilds, "the mask edit does not recompose the terrain")

# --- TerrainScatterNode: placement_scope ----------------------------------------------------

## GROUP is "the group I am in": with the scatter directly under the group, the footprint is the
## union of the group's shape children - a rectangle, so the gap between two spread-out fields is
## inside it too.
func test_placement_scope_group_uses_the_group_footprint() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false))
	var group := TerrainFieldGroup.new()
	gen.add_child(group)
	group.add_child(make_field(3.0, Vector2(24, 24), Vector3(-32, 0, 0)))
	group.add_child(make_field(3.0, Vector2(24, 24), Vector3(32, 0, 0)))
	var s := _scatter(8.0)
	s.placement_scope = TerrainTypes.Space.GROUP
	s.slope_max = 90.0
	group.add_child(s)
	gen.rebuild_now()
	t.check(settle(gen), "settled")
	t.check(ScatterBuilder._space_owner(s, TerrainTypes.Space.GROUP) == group, "GROUP resolves to the group")
	var inside := 0
	var outside := 0
	for xf in _placed(gen, s):
		var p := Vector2(xf.origin.x, xf.origin.z)
		if absf(p.x) <= 44.5 and absf(p.y) <= 12.5:
			inside += 1
		else:
			outside += 1
	t.check(inside > 0, "instances inside the group footprint (%d)" % inside)
	t.check_eq(outside, 0, "none outside it")

## Same scope, but the node sits inside one of the group's fields. Documented as "the enclosing
## group's footprint" (scatter_node.gd:9-11, scatter_builder.gd:108); the resolver returns the first
## TerrainFieldNode ancestor, so GROUP degrades to LOCAL and the group is never consulted.
func test_placement_scope_group_under_a_field_ancestor() -> void:
	var gen := build(make_generator(128, 128.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false))
	var group := TerrainFieldGroup.new()
	gen.add_child(group)
	var left := make_field(3.0, Vector2(24, 24), Vector3(-32, 0, 0))
	var right := make_field(3.0, Vector2(24, 24), Vector3(32, 0, 0))
	group.add_child(left)
	group.add_child(right)
	var s := _scatter(8.0)
	s.placement_scope = TerrainTypes.Space.GROUP
	s.slope_max = 90.0
	left.add_child(s)
	gen.rebuild_now()
	t.check(settle(gen), "settled")
	var reached_right := 0
	for xf in _placed(gen, s):
		if xf.origin.x > 20.0:
			reached_right += 1
	t.check_eq(ScatterBuilder._space_owner(s, TerrainTypes.Space.GROUP), group,
		"the resolver answers with the enclosing group, not the intermediate field")
	t.check(reached_right > 0,
		"instances reach the sibling field too, because GROUP spans the group's footprint (%d)" % reached_right)

# --- TerrainScatterNode: filters ------------------------------------------------------------

func test_slope_filters_reject_candidates() -> void:
	var s := _scatter(30.0)
	s.slope_max = 5.0
	var gen := build(make_generator(), [make_field(20.0, Vector2(44, 44)), s])
	var flat := _placed(gen, s)
	t.check(flat.size() > 0, "the plateau keeps instances at slope_max 5 (%d)" % flat.size())
	var worst := 0.0
	for xf in flat:
		worst = maxf(worst, _slope_at(gen, xf.origin.x, xf.origin.z))
	t.check(worst <= 5.0 + 0.01, "every instance is on <= 5 deg ground (worst %.2f)" % worst)
	s.slope_max = 90.0
	s.slope_min = 15.0
	t.check(settle(gen), "settled")
	var steep := _placed(gen, s)
	t.check(steep.size() > 0, "the flanks keep instances at slope_min 15 (%d)" % steep.size())
	var lowest := 90.0
	for xf in steep:
		lowest = minf(lowest, _slope_at(gen, xf.origin.x, xf.origin.z))
	t.check(lowest >= 15.0 - 0.01, "every instance is on >= 15 deg ground (best %.2f)" % lowest)
	s.slope_min = 89.0
	t.check(settle(gen), "settled")
	t.check_eq(_placed(gen, s).size(), 0, "slope_min 89 leaves nothing on this hill")
	# An inverted range is not clamped and not reported: it just places nothing.
	s.slope_min = 40.0
	s.slope_max = 5.0
	t.check(settle(gen), "settled")
	t.check_eq(_placed(gen, s).size(), 0, "slope_min > slope_max places nothing (no clamp, no warning)")

func test_elevation_filters_reject_candidates() -> void:
	var s := _scatter(30.0)
	var gen := build(make_generator(), [make_field(20.0, Vector2(44, 44)), s])
	var top := h_at(gen, 0.0, 0.0)
	var all := _placed(gen, s).size()
	t.check(all > 0, "instances everywhere by default (%d)" % all)
	s.elevation_min = top + 5.0
	t.check(settle(gen), "settled")
	t.check_eq(_placed(gen, s).size(), 0, "an elevation floor above the surface places nothing")
	s.elevation_min = -10000.0
	s.elevation_max = -5.0
	t.check(settle(gen), "settled")
	t.check_eq(_placed(gen, s).size(), 0, "an elevation ceiling below the whole surface places nothing")
	s.elevation_min = top - 0.5
	s.elevation_max = top + 0.5
	t.check(settle(gen), "settled")
	var band := _placed(gen, s)
	t.check(band.size() > 0, "a band around the plateau keeps the plateau (%d)" % band.size())
	var worst := 0.0
	for xf in band:
		worst = maxf(worst, absf(h_at(gen, xf.origin.x, xf.origin.z) - top))
	t.check(worst <= 0.5 + 0.01, "every instance is inside the band (worst %.3f m)" % worst)

# --- TerrainScatterNode: instance transforms ------------------------------------------------

func test_scale_range_and_random_yaw_reach_the_transforms() -> void:
	var s := _scatter(20.0)
	s.scale_min = 2.0
	s.scale_max = 2.0
	s.random_yaw = false
	var gen := build(make_generator(), [s])
	var xfs := _placed(gen, s)
	t.check(xfs.size() > 20, "instances placed (%d)" % xfs.size())
	var worst_scale := 0.0
	var worst_yaw := 0.0
	for xf in xfs:
		var sc := xf.basis.get_scale()
		worst_scale = maxf(worst_scale, absf(sc.x - 2.0) + absf(sc.y - 2.0) + absf(sc.z - 2.0))
		worst_yaw = maxf(worst_yaw, absf(xf.basis.x.z))
	t.check(worst_scale < 0.001, "scale_min == scale_max pins the instance scale (worst %.5f)" % worst_scale)
	t.check(worst_yaw < 0.001, "random_yaw = false leaves every instance unrotated (worst %.5f)" % worst_yaw)
	# A range spreads the scale, and yaw covers the full circle.
	s.scale_min = 0.5
	s.scale_max = 1.5
	s.random_yaw = true
	t.check(settle(gen), "settled")
	xfs = _placed(gen, s)
	var lo := 1.0e9
	var hi := -1.0e9
	var yaw_lo := 1.0e9
	var yaw_hi := -1.0e9
	for xf in xfs:
		var sc := xf.basis.get_scale()
		lo = minf(lo, sc.x)
		hi = maxf(hi, sc.x)
		var yaw := atan2(xf.basis.z.x / sc.z, xf.basis.z.z / sc.z)
		yaw_lo = minf(yaw_lo, yaw)
		yaw_hi = maxf(yaw_hi, yaw)
	t.check(lo >= 0.5 - 0.001 and hi <= 1.5 + 0.001, "every instance scale is inside [0.5, 1.5] (%.3f..%.3f)" % [lo, hi])
	t.check(hi - lo > 0.4, "the range is used, not just its lower bound (%.3f..%.3f)" % [lo, hi])
	t.check(yaw_hi - yaw_lo > 2.0, "random_yaw spreads the instances around the circle (%.2f rad)" % (yaw_hi - yaw_lo))

func test_align_to_normal_and_height_offset_reach_the_transforms() -> void:
	var s := _scatter(30.0)
	s.height_offset = 3.0
	var gen := build(make_generator(), [make_field(20.0, Vector2(44, 44)), s])
	var xfs := _placed(gen, s)
	t.check(xfs.size() > 20, "instances placed (%d)" % xfs.size())
	var worst_offset := 0.0
	var worst_upright := 0.0
	for xf in xfs:
		worst_offset = maxf(worst_offset, absf(xf.origin.y - (h_at(gen, xf.origin.x, xf.origin.z) + 3.0)))
		worst_upright = maxf(worst_upright, 1.0 - xf.basis.y.normalized().dot(Vector3.UP))
	t.check(worst_offset < 0.01, "height_offset lifts every instance by 3 m (worst %.4f)" % worst_offset)
	t.check(worst_upright < 0.001, "align_to_normal = 0 keeps every instance upright (worst %.5f)" % worst_upright)
	s.align_to_normal = 1.0
	t.check(settle(gen), "settled")
	xfs = _placed(gen, s)
	var eps: float = gen.get_grid().cell
	var tilted := 0
	var worst_normal := 0.0
	for xf in xfs:
		var normal := gen.get_normal_at(Vector3(xf.origin.x, 0.0, xf.origin.z), eps).normalized()
		var d := xf.basis.y.normalized().dot(normal)
		worst_normal = maxf(worst_normal, 1.0 - d)
		if xf.basis.y.normalized().dot(Vector3.UP) < 0.999:
			tilted += 1
	t.check(tilted > 0, "align_to_normal = 1 tilts instances on a slope (%d of %d)" % [tilted, xfs.size()])
	t.check(worst_normal < 0.01, "the tilt is the surface normal (worst 1-dot %.5f)" % worst_normal)

# --- TerrainScatterNode: max_instances_per_chunk --------------------------------------------

func test_max_instances_per_chunk_caps_deterministically() -> void:
	var s := _scatter(100.0)
	var gen := build(make_generator(), [s])
	var chunks = gen.get_chunk_manager().chunks
	var per_chunk := {}
	for chunk in chunks.values():
		per_chunk[chunk.key] = chunk.scatter_transforms[s.get_instance_id()].size()
	t.check(per_chunk.size() == 4 and int(per_chunk.values()[0]) > 100, "an uncapped chunk is dense (%s)" % str(per_chunk))
	s.max_instances_per_chunk = 5
	t.check(settle(gen), "settled with the cap")
	var total := 0
	for chunk in chunks.values():
		var n: int = chunk.scatter_transforms[s.get_instance_id()].size()
		total += n
		t.check(n == 5, "chunk %s stops at the cap (%d)" % [chunk.key, n])
	t.check_eq(total, 20, "5 instances in each of the 4 chunks")
	var capped := _placed(gen, s)
	gen.rebuild_now()
	t.check(settle(gen), "settled")
	t.check(_same_transforms(_placed(gen, s), capped), "the cap truncates the same candidates every run")
	# The candidate loop is a (cz, cx) scan, so the truncation keeps the chunk's first row rather
	# than a spread of the chunk - a cap biases where the props are.
	var chunk = chunks.values()[0]
	var z_lo := 1.0e9
	var z_hi := -1.0e9
	for xf in chunk.scatter_transforms[s.get_instance_id()]:
		z_lo = minf(z_lo, xf.origin.z)
		z_hi = maxf(z_hi, xf.origin.z)
	t.check(z_hi - z_lo < 2.0, "the capped instances share one candidate row (z spread %.2f m)" % (z_hi - z_lo))

# --- Refresh gate: (image_hash, holes_hash, scatter_epoch) and the material ------------------

func test_rebuild_does_not_re_place_every_chunk() -> void:
	var s := _scatter(5.0)
	var gen := build(make_generator(), [s])
	var epoch: int = gen.get_scatter_epoch()
	var placed := _placed(gen, s).size()
	t.check(placed > 20, "instances placed (%d)" % placed)
	# A rebuild that rebuilds every chunk's collider (the chunks left the physics range and came
	# back) but whose heights and holes are unchanged: the props must not be placed again. That is
	# the shape of the bug this gate exists for - placement ran twice per rebuild.
	scatter_of(gen).flush(diagnostics_of(gen))  # clear the placement accumulator so this pass's real work is visible
	for chunk in gen.get_chunk_manager().chunks.values():
		chunk.collider_source_valid = false
	gen.get_chunk_manager().mark_all_dirty()
	gen.rebuild_now()
	t.check(settle(gen), "settled after the collider rebuild")
	var counters: Dictionary = gen.get_diagnostics()["counters"]
	# `scatter_refreshes` counts queue items (chunk_applier.gd:1211), `scatter_skipped` the ones the
	# gate rejected: one item per chunk and all of them skipped is "never placed twice".
	t.check_eq(int(counters.get("scatter_skipped", 0)), 4, "all four chunks took the skip path")
	t.check_eq(int(counters.get("scatter_refreshes", 0)), 4, "one queue item per chunk, not two")
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 0, "no chunk ran place() again")
	t.check_eq(gen.get_scatter_epoch(), epoch, "the commit does not bump the epoch")
	t.check_eq(_placed(gen, s).size(), placed, "the instances survive the rebuild")
	# A scatter edit bumps the epoch, so the very next pass re-places.
	s.density = 9.0
	t.check(gen.get_scatter_epoch() > epoch, "notify_scatter_changed bumps the epoch")
	t.check(settle(gen), "settled after the scatter edit")
	counters = gen.get_diagnostics()["counters"]
	t.check(int(counters.get("scatter_refreshes", 0)) > 0, "a scatter edit refreshes (%s)" % str(counters))
	t.check_eq(int(scatter_of(gen).cost["refreshes"]), 4, "and place() runs for every chunk")

func test_scatter_waits_for_the_material_gate() -> void:
	var s := _scatter(5.0)
	var gen := build(make_generator(), [s])
	var applier = applier_of(gen)
	var before := _placed(gen, s).size()
	t.check(before > 20, "instances placed (%d)" % before)
	s.density = 1.0
	gen.get_state().material_dirty = true
	t.check(not applier.scatter_gate_open(), "the gate is closed while the palette is pending")
	applier.process_scatter_queue(false)
	t.check_eq(_placed(gen, s).size(), before, "nothing is placed on the unshaded surface")
	gen.get_state().material_dirty = false
	t.check(applier.scatter_gate_open(), "the gate opens once the material is current")
	applier.process_scatter_queue(false)
	t.check(_placed(gen, s).size() < before, "the queued refresh drains then (%d)" % _placed(gen, s).size())

# --- Parenting is composition, not placement ------------------------------------------------
## A texture layer on the owning shape shades part of the terrain; it must not scope the scatter
## (there is no layer/surface mask in the plugin - masks are the only placement input).
func test_parent_texture_layer_does_not_scope_scatter() -> void:
	var s := _scatter(5.0)
	s.placement_scope = TerrainTypes.Space.GLOBAL
	var shape := make_field(6.0, Vector2(20, 20))
	var gen := build(make_generator(), [shape, s])
	var without := _placed(gen, s).size()
	t.check(without > 20, "instances placed (%d)" % without)
	var layer := TerrainyTextureLayer.new()
	layer.height_min = h_at(gen, 0.0, 0.0) - 1.0
	layer.height_max = h_at(gen, 0.0, 0.0) + 1.0
	var contribution := TerrainySurfaceContribution.new()
	contribution.texture_layer = layer
	shape.surface_contributions = [contribution]
	s.masks = []
	gen.rebuild_now()
	t.check(settle(gen), "settled after adding the layer")
	t.check_eq(_placed(gen, s).size(), without, "a parent's texture layer does not confine the instances")

# --- Holes versus scatter -------------------------------------------------------------------

## A hole is a placement filter for scatter in both navigation modes: place() reads the full hole
## map (scatter_builder.gd:71), so `punches_navigation` only decides whether the navmesh is punched.
func test_holes_block_scatter_in_both_navigation_modes() -> void:
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(12, 100, 12)
	var s := _scatter(20.0)
	var gen := build(make_generator(), [hole, s])
	for punches in [false, true]:
		hole.punches_navigation = punches
		gen.rebuild_now()
		applier_of(gen).process_scatter_queue(true)
		var total := 0
		var in_hole := 0
		var nearest := 1.0e9
		for xf in _placed(gen, s):
			total += 1
			var p := Vector2(xf.origin.x, xf.origin.z)
			nearest = minf(nearest, p.length())
			if gen.get_hole_at(Vector3(p.x, 0.0, p.y)):
				in_hole += 1
		t.check(total > 50, "instances placed with punches_navigation = %s (%d)" % [punches, total])
		t.check_eq(in_hole, 0, "no instance on a hole sample with punches_navigation = %s" % punches)
		# The 12 m hole has a 6 m radius; the bilinear hole sample insets its rim by up to one cell,
		# so "deep inside" is the honest assertion here (get_hole_at above is the exact contract).
		t.check(nearest > 4.5, "no instance deep inside the hole (nearest %.2f m)" % nearest)
		t.check(gen.get_chunk_manager().chunk_at_world(Vector2(0.5, 0.5)).has_holes,
			"the chunk is still holed with punches_navigation = %s" % punches)
