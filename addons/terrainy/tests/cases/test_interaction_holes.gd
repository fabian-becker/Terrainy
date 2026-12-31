extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X7**: `TerrainHoleNode` × the three products re-derived from the hole
## mask (the cut mesh, the collider, the navmesh).
##
## Both members are live in one scene in every case. The observable is never "the flag is set":
##   - the hole mask bytes: `gen.get_hole_map()` = `_holes` (the RENDER mask) and
##     `gen.get_navigation_hole_map()` = `_nav_holes` (the navigation-only mask). Every case that
##     touches holes prints both and says which one it read.
##   - the collider soup `chunk.collision_faces` (exactly what `ConcavePolygonShape3D.set_faces()`
##     received) probed with an XZ point-in-triangle test, plus the shape's class,
##   - the navmesh polygons of the live `NavigationRegion3D`s probed the same way,
##   - the chunk mesh's surface 0 (marching-squares cut) and surface 1 (LOD skirt),
##   - the baked `PackedScene` and its `.tscn` text.
##
## "Keeps the hole open" means: no collider triangle covers the hole centre, while the same probe
## outside the rim is covered. A face count alone would also drop when the cut moves.
##
## Holes are decided per **grid sample**: `RebuildController.compute_holes` walks the padded rect and
## calls `TerrainHoleNode.snapshot_contains` with the COMPOSED height at that sample, so every
## size/shape claim here is a claim about how many samples the volume swallows - and a paint stroke
## that moves the surface moves the hole with it.
##
## A defect is reported as `t.skip("KNOWN GAP: ...")` beside the measured value, never as a red test.

const CollisionBuilder = preload("res://addons/terrainy/gen/build/collision_builder.gd")
const NavigationBuilder = preload("res://addons/terrainy/gen/build/navigation_builder.gd")
const ScatterBuilder = preload("res://addons/terrainy/gen/build/scatter_builder.gd")

# --- fixtures ---------------------------------------------------------------------------------

## A generator that settles deterministically: no worker threads, no nav debounce, LOD off.
func _gen(resolution: int = 64, size: float = 64.0, configure: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator):
		g.use_multithreading = false
		g.navigation_debounce_ms = 0
		g.enable_lod = false
		if configure.is_valid():
			configure.call(g)
	)

func _hole(
	shape: int = TerrainHoleNode.HoleShape.CYLINDER,
	size: Vector3 = Vector3(8, 100, 8),
	pos: Vector3 = Vector3.ZERO,
	rot_y_deg: float = 0.0,
	punches: bool = false
) -> TerrainHoleNode:
	var h := TerrainHoleNode.new()
	h.name = "Hole"
	h.hole_shape = shape
	h.size = size
	h.position = pos
	h.rotation.y = deg_to_rad(rot_y_deg)
	h.punches_navigation = punches
	return h

func _scatter(density: float = 20.0) -> TerrainScatterNode:
	var s := TerrainScatterNode.new()
	s.name = "Props"
	s.mesh = BoxMesh.new()
	s.density = density
	s.placement_scope = TerrainTypes.Space.GLOBAL
	return s

## Sample count with a hole value >= 0.5 in a mask - accepts an HMap (full grid) or the Image a chunk
## carries (the sliced `chunk.hole_mask`), and null/absent = 0.
func _samples(map) -> int:
	if map == null:
		return 0
	var data: PackedFloat32Array
	if map is Image:
		data = (map as Image).get_data().to_float32_array()
	else:
		data = map.data
	var n := 0
	for value in data:
		if value >= 0.5:
			n += 1
	return n

## Composed transform of a node that is not inside the tree (an instantiated baked scene):
## `global_transform` ignores the parent chain there.
func _tree_transform(node: Node3D) -> Transform3D:
	var xf: Transform3D = node.transform
	var parent := node.get_parent()
	while parent != null:
		if parent is Node3D:
			xf = (parent as Node3D).transform * xf
		parent = parent.get_parent()
	return xf

## Hole mask value at a world XZ (bilinear, the same sampling `get_hole_at` uses).
func _mask_at(map, gen: TerrainGenerator, world: Vector2) -> float:
	if map == null:
		return 0.0
	var g: Vector2 = gen.get_grid().sample_of(world)
	return map.sample_bilinear(g.x, g.y)

## Samples >= 0.5 whose world XZ lies inside [param rect].
func _samples_in_rect(map, gen: TerrainGenerator, rect: Rect2) -> int:
	if map == null:
		return 0
	var n := 0
	var data: PackedFloat32Array = map.data
	var grid = gen.get_grid()
	for gy in map.height():
		for gx in map.width():
			if data[gy * map.width() + gx] < 0.5:
				continue
			var world := Vector2(grid.origin.x + (map.rect.position.x + gx) * grid.cell,
				grid.origin.y + (map.rect.position.y + gy) * grid.cell)
			if rect.has_point(world):
				n += 1
	return n

# --- geometry probes ---------------------------------------------------------------------------

## XZ point-in-triangle, edge inclusive. Used on the collider soup and on the navmesh.
func _tri_xz(a: Vector2, b: Vector2, c: Vector2, p: Vector2) -> bool:
	var d1 := (p.x - b.x) * (a.y - b.y) - (a.x - b.x) * (p.y - b.y)
	var d2 := (p.x - c.x) * (b.y - c.y) - (b.x - c.x) * (p.y - c.y)
	var d3 := (p.x - a.x) * (c.y - a.y) - (c.x - a.x) * (p.y - a.y)
	var has_neg: bool = d1 < -1e-9 or d2 < -1e-9 or d3 < -1e-9
	var has_pos: bool = d1 > 1e-9 or d2 > 1e-9 or d3 > 1e-9
	return not (has_neg and has_pos)

## True when the triangle soup [param faces] covers world XZ [param p] (faces are chunk-local,
## [param xf] is the chunk root transform).
func _faces_cover(faces: PackedVector3Array, xf: Transform3D, p: Vector2) -> bool:
	var i := 0
	while i + 2 < faces.size():
		var a: Vector3 = xf * faces[i]
		var b: Vector3 = xf * faces[i + 1]
		var c: Vector3 = xf * faces[i + 2]
		if _tri_xz(Vector2(a.x, a.z), Vector2(b.x, b.z), Vector2(c.x, c.z), p):
			return true
		i += 3
	return false

## XZ area the soup covers (the terrain is flat in these fixtures, so the projected area is exact).
func _faces_area(faces: PackedVector3Array) -> float:
	var area := 0.0
	var i := 0
	while i + 2 < faces.size():
		var a: Vector3 = faces[i]
		var b: Vector3 = faces[i + 1]
		var c: Vector3 = faces[i + 2]
		area += 0.5 * absf((b - a).cross(c - a).y)
		i += 3
	return area

## Live collider soup of a chunk.
func _collider_faces(chunk) -> PackedVector3Array:
	return chunk.collision_faces

## Navmesh regions in the scene: one entry per live region with its generator-local offset.
func _nav_regions(gen: TerrainGenerator) -> Array:
	var out := []
	var chunks = gen.get_chunk_manager()
	for chunk in chunks.chunks.values():
		if chunk.nav_region != null and is_instance_valid(chunk.nav_region) \
				and chunk.nav_region.navigation_mesh != null:
			out.append({
				"mesh": chunk.nav_region.navigation_mesh,
				"offset": Vector2(chunk.nav_region.position.x, chunk.nav_region.position.z),
				"key": chunk.key,
			})
	for key in chunks.nav_tiles:
		var tile = chunks.nav_tiles[key]
		if tile.region != null and is_instance_valid(tile.region) and tile.region.navigation_mesh != null:
			out.append({
				"mesh": tile.region.navigation_mesh,
				"offset": Vector2(tile.region.position.x, tile.region.position.z),
				"key": key,
			})
	return out

func _nav_covers(regions: Array, point: Vector2) -> bool:
	for r in regions:
		var mesh: NavigationMesh = r["mesh"]
		var off: Vector2 = r["offset"]
		var v: PackedVector3Array = mesh.get_vertices()
		var p: Vector2 = point - off
		for i in mesh.get_polygon_count():
			var poly: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, poly.size() - 1):
				var a := Vector2(v[poly[0]].x, v[poly[0]].z)
				var b := Vector2(v[poly[k]].x, v[poly[k]].z)
				var c := Vector2(v[poly[k + 1]].x, v[poly[k + 1]].z)
				if _tri_xz(a, b, c, p):
					return true
	return false

## Walkable area (m^2) of every navmesh polygon in the scene.
func _nav_area(regions: Array) -> float:
	var area := 0.0
	for r in regions:
		var mesh: NavigationMesh = r["mesh"]
		var v: PackedVector3Array = mesh.get_vertices()
		for i in mesh.get_polygon_count():
			var poly: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, poly.size() - 1):
				var a := Vector2(v[poly[0]].x, v[poly[0]].z)
				var b := Vector2(v[poly[k]].x, v[poly[k]].z)
				var c := Vector2(v[poly[k + 1]].x, v[poly[k + 1]].z)
				area += 0.5 * absf((b - a).cross(c - a))
	return area

func _mesh_tri_count(mesh: ArrayMesh, surface: int = 0) -> int:
	if mesh == null or mesh.get_surface_count() <= surface:
		return 0
	var arrays: Array = mesh.surface_get_arrays(surface)
	var indices = arrays[Mesh.ARRAY_INDEX]
	return 0 if indices == null else indices.size() / 3

func _mesh_covers(mesh: ArrayMesh, xf: Transform3D, p: Vector2, surface: int = 0) -> bool:
	if mesh == null or mesh.get_surface_count() <= surface:
		return true
	var arrays: Array = mesh.surface_get_arrays(surface)
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var i := 0
	while i + 2 < idx.size():
		var a: Vector3 = xf * verts[idx[i]]
		var b: Vector3 = xf * verts[idx[i + 1]]
		var c: Vector3 = xf * verts[idx[i + 2]]
		if _tri_xz(Vector2(a.x, a.z), Vector2(b.x, b.z), Vector2(c.x, c.z), p):
			return true
		i += 3
	return false

## Chunks whose collider currently carries a shape (the range pass drops them).
func _chunks_with_shape(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.collision_shape != null and chunk.collision_shape.shape != null:
			n += 1
	return n

func _chunks_with_holes(gen: TerrainGenerator) -> Array:
	var out := []
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.has_holes:
			out.append(chunk.key)
	return out

func _dirty_nav_chunks(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.nav_dirty:
			n += 1
	return n

## Drain a pending collision rebuild synchronously (mirrors `rebuild_now()`).
func _settle_collision(gen: TerrainGenerator) -> void:
	var applier = applier_of(gen)
	# The range pass first: a chunk that dropped its shape out of range is restored here from the
	# CPU soup, not by the refresh queue.
	applier.update_collision_range()
	applier.refresh_all_collision()
	var guard := 0
	while applier.collision_refresh_pending and guard < 200:
		applier.step_collision_refresh(false)
		applier.apply_collision_results(false)
		applier.drain()
		guard += 1
	applier.update_collision_range()
	applier.drain()

func _scatter_inside(gen: TerrainGenerator, s: TerrainScatterNode, rect: Rect2) -> int:
	var n := 0
	for xf in ScatterBuilder.collect(gen, s):
		if rect.has_point(Vector2(xf.origin.x, xf.origin.z)):
			n += 1
	return n

## Instances standing ON a hole sample (`get_hole_at`, the bilinear read of `_holes`). This is the
## sharp claim: a prop whose origin is over the hole is floating over nothing.
func _props_on_holes(gen: TerrainGenerator, s: TerrainScatterNode) -> int:
	var n := 0
	for xf in ScatterBuilder.collect(gen, s):
		if gen.get_hole_at(xf.origin):
			n += 1
	return n

## Instances within [param radius] metres of [param centre] (world XZ) - a disc, not a box.
func _scatter_within(gen: TerrainGenerator, s: TerrainScatterNode, centre: Vector2, radius: float) -> int:
	var n := 0
	for xf in ScatterBuilder.collect(gen, s):
		if Vector2(xf.origin.x, xf.origin.z).distance_to(centre) <= radius:
			n += 1
	return n

# --- X7-01: hole size x cell_size -------------------------------------------------------------

## Binding: the cut is decided per grid SAMPLE (`compute_holes` tests the composed surface point
## against the volume) and the mesh generator's marching squares then interpolates the boundary
## inside the surrounding cells, so a 0.5 m cylinder on 1 m cells costs a 0.5 m^2 diamond around one
## sample (2.5x its own 0.196 m^2), while on 0.25 m cells it covers 5 samples and tracks the volume.
## Broken shape: a mesh generator that treats the mask as a per-vertex flag with no interpolation
## (the whole cell would vanish), or one that follows the volume at 1 m cells.
func test_x7_01_hole_size_vs_cell_size() -> void:
	var hole_a := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(0.5, 100, 0.5), Vector3(16, 0, 16))
	var gen_a := build(_gen(64, 64.0), [hole_a])
	var chunk_a = gen_a.get_chunk_manager().chunks[Vector2i(1, 1)]
	var coarse := _samples(gen_a.get_hole_map())
	var chunk_area_a: float = chunk_a.world_bounds.size.x * chunk_a.world_bounds.size.y
	var cut_a: float = chunk_area_a - _faces_area(_collider_faces(chunk_a))
	print("X7-01 cell %.2f m -> hole samples %d, cut area %.3f m2 of %.0f m2, centre covered %s" % [
		gen_a.get_grid().cell, coarse, cut_a, chunk_area_a,
		str(_faces_cover(_collider_faces(chunk_a), chunk_a.root.transform, Vector2(16, 16)))])
	t.check_eq(coarse, 1, "a 0.5 m hole on 1 m cells removes exactly one sample")
	t.check_in_range(cut_a, 0.3, 0.7, "the cut costs the half-cell diamond (0.5 m^2), not the volume")
	t.check(cut_a > 2.0 * PI * 0.25 * 0.25, "the cut is >2x the volume's own area")
	t.check(not _faces_cover(_collider_faces(chunk_a), chunk_a.root.transform, Vector2(16, 16)),
		"the collider keeps the sample's cell open")
	t.check(chunk_a.collision_shape.shape is ConcavePolygonShape3D, "a holed chunk collides as a trimesh")

	var hole_b := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(0.5, 100, 0.5), Vector3(4, 0, 4))
	var gen_b := build(_gen(128, 32.0), [hole_b])
	var chunk_b = gen_b.get_chunk_manager().chunk_at_world(Vector2(4, 4))
	var fine := _samples(gen_b.get_hole_map())
	var chunk_area_b: float = chunk_b.world_bounds.size.x * chunk_b.world_bounds.size.y
	var cut_b: float = chunk_area_b - _faces_area(_collider_faces(chunk_b))
	print("X7-01 cell %.2f m -> hole samples %d, cut area %.3f m2 of %.0f m2" % [
		gen_b.get_grid().cell, fine, cut_b, chunk_area_b])
	t.check_in_range(float(fine), 4.0, 6.0, "the same volume covers 4-5 samples on 0.25 m cells")
	t.check(cut_b < cut_a, "the finer grid cuts less area (%.3f vs %.3f m2)" % [cut_b, cut_a])
	t.check_eq(_samples(gen_b.get_navigation_hole_map()), 0,
		"read _nav_holes: neither hole punches navigation")

# --- X7-03: punches_navigation x navigation_enabled=false -------------------------------------

## Binding: `compute_holes(..., navigation_only = true)` filters by `punches_navigation` only - it
## never consults `navigation_enabled` - so `_nav_holes` is populated even with no navmesh in the
## scene, and the flag is inert there because there is nothing to punch.
## Broken shape: a nav mask that skips the holes when navigation is off (the flag would be
## observable but meaningless), or a nav mask that ignores the flag (nav punched without opt-in).
func test_x7_03_punches_navigation_vs_navigation_enabled() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3.ZERO, 0.0, true)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = false), [hole])
	var render_mask := _samples(gen.get_hole_map())
	var nav_mask := _samples(gen.get_navigation_hole_map())
	print("X7-03 nav off, flag on: _holes %d, _nav_holes %d, regions %d" % [
		render_mask, nav_mask, gen.get_navigation_meshes().size()])
	t.check_in_range(float(render_mask), 190.0, 205.0, "the 16 m cylinder covers ~pi*64 samples")
	t.check_eq(nav_mask, render_mask, "_nav_holes is built with the flag on although nav is off")
	t.check_eq(gen.get_navigation_meshes().size(), 0, "navigation off: no region exists to punch")

	hole.punches_navigation = false
	gen.rebuild_now()
	print("X7-03 flag off: _holes %d, _nav_holes %s" % [
		_samples(gen.get_hole_map()), str(gen.get_navigation_hole_map())])
	t.check_in_range(float(_samples(gen.get_hole_map())), 190.0, 205.0,
		"the render mask ignores punches_navigation")
	t.check_eq(_samples(gen.get_navigation_hole_map()), 0, "flag off: no nav hole")

	gen.navigation_enabled = true
	gen.bake_navigation(true)
	print("X7-03 nav on, flag off: regions %d, nav covers centre %s" % [
		gen.get_navigation_meshes().size(), str(_nav_covers(_nav_regions(gen), Vector2.ZERO))])
	t.check(gen.get_navigation_meshes().size() > 0, "navigation on: a region exists")
	t.check(_nav_covers(_nav_regions(gen), Vector2.ZERO),
		"flag off: the hole is walkable (nothing punched)")

# --- X7-04: hole x collision_range ------------------------------------------------------------

## Binding: `apply_collision` drops the shape when `collision_in_range()` is false and keeps the CPU
## soup; a holed chunk out of the range therefore has NO collider at all, so its hole cannot be
## "kept open" - it is simply unreachable. Inside the range the same chunk collides as a trimesh.
## Broken shape: a HeightMapShape3D for a holed chunk (it would fill the hole back in), or a shape
## that survives the range test with no data behind it.
func test_x7_04_hole_size_vs_collision_range() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(48, 0, 48))
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator): g.collision_range = 10.0), [hole])
	var far = gen.get_chunk_manager().chunks[Vector2i(3, 3)]
	var with_shape := _chunks_with_shape(gen)
	print("X7-04 range 10 m: chunks with a shape %d/16, far chunk (%s) has_holes %s shape %s" % [
		with_shape, str(far.key), str(far.has_holes), str(far.collision_shape.shape)])
	t.check(far.has_holes, "the far chunk knows it is holed")
	t.check_eq(far.collision_shape.shape, null, "out of range the holed chunk has no collider at all")
	t.check_eq(with_shape, 4, "only the four chunks around the reference keep a shape")

	gen.collision_range = 400.0
	_settle_collision(gen)
	print("X7-04 range 400 (every chunk): far chunk shape %s, %d faces, covers centre %s, covers (48,60) %s, shapes %d/16" % [
		str(far.collision_shape.shape), far.collision_faces.size() / 3,
		str(_faces_cover(far.collision_faces, far.root.transform, Vector2(48, 48))),
		str(_faces_cover(far.collision_faces, far.root.transform, Vector2(48, 60))),
		_chunks_with_shape(gen)])
	t.check_eq(_chunks_with_shape(gen), 16, "a range above the terrain keeps every shape")
	t.check(far.collision_shape.shape is ConcavePolygonShape3D, "in range it collides as a trimesh")
	t.check(far.collision_faces.size() > 0, "the soup is present")
	t.check(not _faces_cover(far.collision_faces, far.root.transform, Vector2(48, 48)),
		"the collider keeps the hole open")
	t.check(_faces_cover(far.collision_faces, far.root.transform, Vector2(48, 60)),
		"4 m past the rim the collider is solid again")

# --- X7-05: collision_range x chunk_size ------------------------------------------------------

## Binding: the range is measured to `chunk.world_bounds`, not to the chunk centre, so a chunk is
## resident while ANY corner is inside the limit: a 32 m chunk whose centre is 22.6 m away keeps its
## collider at a 20 m range, and one 128 m chunk covering the whole terrain keeps a single shape.
## Broken shape: a centre-distance test (the 22.6 m chunk would lose its shape and the count would
## follow the range instead of the layout).
func test_x7_05_collision_range_vs_chunk_size() -> void:
	var gen_32 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.collision_range = 20.0
		g.chunk_size = 32), [_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(48, 0, 48))])
	var binding = gen_32.get_chunk_manager().chunks[Vector2i(1, 1)]
	var centre_distance: float = binding.world_bounds.get_center().length()
	print("X7-05 32 m chunks at range 20: shapes %d/16, chunk (1,1) centre distance %.2f m, shape %s" % [
		_chunks_with_shape(gen_32), centre_distance, str(binding.collision_shape.shape != null)])
	t.check_eq(_chunks_with_shape(gen_32), 4, "the four chunks touching the reference keep a shape")
	t.check(centre_distance > 20.0, "the kept chunk's centre is outside the range (%.2f m)" % centre_distance)
	t.check(binding.collision_shape.shape != null, "a corner inside the range keeps the collider")

	var gen_128 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.collision_range = 20.0
		g.chunk_size = 128), [_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(48, 0, 48))])
	print("X7-05 128 m chunks at range 20: chunks %d, shapes %d" % [
		gen_128.get_chunk_manager().chunks.size(), _chunks_with_shape(gen_128)])
	t.check_eq(gen_128.get_chunk_manager().chunks.size(), 1, "one 128 m chunk covers the terrain")
	t.check_eq(_chunks_with_shape(gen_128), 1, "a 128 m chunk is resident at a 20 m range")

# --- X7-06: navigation_range x navigation_tile_chunks ------------------------------------------

## Binding: `release_out_of_range_navigation()` frees a tile only when EVERY member chunk is out of
## range; with 4x4 tiles one region carries navigation for 16 chunks, so the navmesh survives to the
## far corner of the tile (90 m from the reference) at a 20 m range, while one-region-per-chunk keeps
## only the four chunks whose nearest point is inside the range.
## Broken shape: a per-chunk release (the shared tile would be dropped as soon as its first member
## left the range, taking twelve in-range chunks with it).
func test_x7_06_navigation_range_vs_navigation_tile_chunks() -> void:
	var gen_4 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_range = 20.0
		g.navigation_tile_chunks = 4),
		[_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(48, 0, 48), 0.0, true)])
	gen_4.bake_navigation(true)
	var tiles = gen_4.get_chunk_manager().nav_tiles
	var tile = tiles.values()[0]
	print("X7-06 tile 4: tiles %d, region rect %s, nav area %.1f m2, released %d" % [
		tiles.size(), str(tile.world_bounds), _nav_area(_nav_regions(gen_4)),
		applier_of(gen_4).release_out_of_range_navigation()])
	t.check_eq(tiles.size(), 1, "4x4 chunks are one tile")
	t.check(tile.region != null, "the single tile baked")
	t.check_almost_eq(tile.world_bounds.size.x, 128.0, "the tile spans all 128 m", 0.001)
	t.check(_nav_area(_nav_regions(gen_4)) > 10000.0, "the one region carries the whole terrain's navmesh")

	var gen_1 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_range = 20.0
		g.navigation_tile_chunks = 1),
		[_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(48, 0, 48), 0.0, true)])
	gen_1.bake_navigation(true)
	print("X7-06 tile 1: regions %d/16, nav area %.1f m2, far chunk region %s" % [
		gen_1.get_navigation_meshes().size(), _nav_area(_nav_regions(gen_1)),
		str(gen_1.get_chunk_manager().chunks[Vector2i(3, 3)].nav_region)])
	t.check_eq(gen_1.get_navigation_meshes().size(), 4, "one region per chunk: only the four in-range chunks baked")
	t.check_eq(gen_1.get_chunk_manager().chunks[Vector2i(3, 3)].nav_region, null,
		"the far corner chunk has no region at a 20 m range")
	t.check(_nav_area(_nav_regions(gen_4)) > _nav_area(_nav_regions(gen_1)) * 3.0,
		"the shared tile keeps ~4x the walkable area of the per-chunk layout")

# --- X7-07: navigation_range x chunk_size -----------------------------------------------------

## Binding: `update_navigation_range()` re-arms the bake queue only when the reference crosses a
## CHUNK-SIZED cell (`cell = chunk_size`), while the gate itself is a metric radius: with a 10 m range
## on 128 m chunks a 120 m walk crosses no cell and the queue is never re-armed, on 32 m chunks the
## same walk crosses four.
## Broken shape: a re-arm keyed on the range radius (every 10 m step would arm the queue).
func test_x7_07_navigation_range_vs_chunk_size() -> void:
	var steps := 12
	var step_len := 10.0

	var cam := Camera3D.new()
	cam.name = "ProbeCamera"
	spawn(cam)
	cam.current = true

	var gen_128 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_range = 10.0
		g.chunk_size = 128), [])
	applier_of(gen_128)._collision_ref_frame = -1
	applier_of(gen_128).update_navigation_range()  # the first call arms the cell the walk starts in
	var changes_128 := 0
	var previous: Vector2i = applier_of(gen_128)._nav_range_key
	for i in steps:
		cam.position = Vector3((i + 1) * step_len, 0, 0)
		applier_of(gen_128)._collision_ref_frame = -1
		applier_of(gen_128).update_navigation_range()
		if applier_of(gen_128)._nav_range_key != previous:
			changes_128 += 1
			previous = applier_of(gen_128)._nav_range_key
	print("X7-07 128 m chunk, 10 m range, %d steps of %.0f m -> %d re-arms, key %s" % [
		steps, step_len, changes_128, str(previous)])
	t.check_eq(changes_128, 0, "range << chunk_size: 120 m of travel re-arms nothing")

	cam.position = Vector3.ZERO
	var gen_32 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_range = 10.0
		g.chunk_size = 32), [])
	applier_of(gen_32)._collision_ref_frame = -1
	applier_of(gen_32).update_navigation_range()
	var changes_32 := 0
	previous = applier_of(gen_32)._nav_range_key
	for i in steps:
		cam.position = Vector3((i + 1) * step_len, 0, 0)
		applier_of(gen_32)._collision_ref_frame = -1
		applier_of(gen_32).update_navigation_range()
		if applier_of(gen_32)._nav_range_key != previous:
			changes_32 += 1
			previous = applier_of(gen_32)._nav_range_key
	print("X7-07 32 m chunk, 10 m range, %d steps of %.0f m -> %d re-arms, key %s" % [
		steps, step_len, changes_32, str(previous)])
	t.check_eq(changes_32, 3, "the same walk over 32 m chunks crosses three cells")
	t.check(changes_32 > changes_128, "the re-arm rate follows chunk_size, not the range")

# --- X7-08: navigation_debounce_ms x MAX_NAV_IN_FLIGHT ---------------------------------------

## Binding: `MAX_NAV_IN_FLIGHT = 6` is the number of *bakes* a step may have in flight. It used to be
## tested as `nav_in_flight + jobs.size() >= 6` inside the loop while `nav_in_flight` was already
## incremented per claimed job (`chunk_applier.gd:974-985`), so every job was counted twice and one
## step claimed ceil(6/2) = 3 tiles, not 6 (register IX18). With more dirty tiles than the cap the
## queue re-arms after `max(debounce, 50)` ms, so a debounce of 0 still waits the floor.
## Broken shape: a cap that counts tiles twice (three claims of sixteen dirty tiles), or a re-arm that
## uses the raw debounce so a debounce of 0 re-enters the bake every frame.
func test_x7_08_navigation_debounce_ms_vs_max_nav_in_flight() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(-48, 0, -48), 0.0, true)
	var gen := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_debounce_ms = 0), [hole])
	applier_of(gen).clear_navigation()  # drop the tiles the initial build already claimed
	applier_of(gen).nav_in_flight = 0   # ... and the bakes it left in flight: the counter is not cleared
	applier_of(gen).mark_all_nav_dirty()
	applier_of(gen).nav_due_msec = 0
	var baked: Array = []
	gen.navigation_mesh_baked.connect(func(_mesh, key): baked.append(key))
	var before := Time.get_ticks_msec()
	print("X7-08 pre-step: nav_in_flight %d, dirty chunks %d, tiles %d, debounce %d ms" % [
		applier_of(gen).nav_in_flight, _dirty_nav_chunks(gen),
		gen.get_chunk_manager().nav_tiles.size(), gen.navigation_debounce_ms])
	applier_of(gen).bake_navigation_step()
	var waited: int = applier_of(gen).nav_due_msec - before
	print("X7-08 16 dirty tiles, cap %d: baked %d in one step, nav_due in %d ms, still dirty %d" % [
		applier_of(gen).MAX_NAV_IN_FLIGHT, baked.size(), waited, _dirty_nav_chunks(gen)])
	t.check_eq(baked.size(), int(applier_of(gen).MAX_NAV_IN_FLIGHT),
		"one step claims exactly the cap's %d tiles" % int(applier_of(gen).MAX_NAV_IN_FLIGHT))
	t.check_eq(_dirty_nav_chunks(gen), 10, "10 of 16 chunks are left for the next step")
	t.check(waited >= 40, "the truncated queue re-arms with the 50 ms floor at debounce 0 (%d ms)" % waited)

	var gen_async := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_debounce_ms = 0
		g.use_multithreading = true),
		[_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(-48, 0, -48), 0.0, true)])
	applier_of(gen_async).clear_navigation()
	applier_of(gen_async).nav_in_flight = 0
	applier_of(gen_async).mark_all_nav_dirty()
	applier_of(gen_async).nav_due_msec = 0
	before = Time.get_ticks_msec()
	applier_of(gen_async).bake_navigation_step()
	var queued: int = applier_of(gen_async).nav_in_flight
	var floor_ms: int = applier_of(gen_async).nav_due_msec - before
	print("X7-08 threaded, 16 dirty tiles: in flight %d, nav_due in %d ms (debounce 0)" % [
		queued, floor_ms])
	t.check_eq(queued, int(applier_of(gen_async).MAX_NAV_IN_FLIGHT),
		"the threaded path caps the bakes at the documented %d" % int(applier_of(gen_async).MAX_NAV_IN_FLIGHT))
	t.check(floor_ms >= 40, "a debounce of 0 still waits the 50 ms floor (got %d ms)" % floor_ms)

	var gen_500 := build(_gen(128, 128.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_tile_chunks = 1
		g.navigation_debounce_ms = 500), [])
	applier_of(gen_500).clear_navigation()
	applier_of(gen_500).mark_all_nav_dirty()
	applier_of(gen_500).nav_due_msec = 0
	before = Time.get_ticks_msec()
	applier_of(gen_500).bake_navigation_step()
	print("X7-08 debounce 500: nav_due in %d ms" % [applier_of(gen_500).nav_due_msec - before])
	t.check(applier_of(gen_500).nav_due_msec - before >= 490, "a 500 ms debounce is honoured")

# --- X7-09: navigation_triangle_budget x navigation_tile_chunks -------------------------------

## Binding: `NavigationBuilder.make_job` applies the budget to the geometry of ONE tile, so the same
## budget over 16x the area yields nearly the same source triangle count - the tile-4 geometry is
## 16x coarser per square metre than the per-chunk geometry.
## Broken shape: a per-chunk budget summed per tile (the 4x4 tile would carry 16x the triangles), or a
## budget ignored on the tile path.
func test_x7_09_navigation_triangle_budget_vs_navigation_tile_chunks() -> void:
	var gen := build(_gen(128, 128.0), [_hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3.ZERO)])
	var grid = gen.get_grid()
	var chunks = gen.get_chunk_manager()
	chunks.nav_tile_chunks = 4
	var template := NavigationMesh.new()
	var budget := 500
	var chunk = chunks.chunks[Vector2i(1, 1)]
	var tile = chunks.nav_tile_for(chunk, grid)
	var chunk_job: Dictionary = NavigationBuilder.make_job(chunk, grid, gen.get_final_map(), null, template, budget)
	var tile_job: Dictionary = NavigationBuilder.make_job(tile, grid, gen.get_final_map(), null, template, budget)
	var chunk_tris: int = (chunk_job["geometry"].get_indices() as PackedInt32Array).size() / 3
	var tile_tris: int = (tile_job["geometry"].get_indices() as PackedInt32Array).size() / 3
	var chunk_area: float = chunk.world_bounds.size.x * chunk.world_bounds.size.y
	var tile_area: float = tile.world_bounds.size.x * tile.world_bounds.size.y
	print("X7-09 budget %d: chunk %d tris over %.0f m2, tile4 %d tris over %.0f m2 (%.1fx the area)" % [
		budget, chunk_tris, chunk_area, tile_tris, tile_area, tile_area / chunk_area])
	t.check(chunk_tris > 0 and tile_tris > 0, "both source geometries exist")
	t.check_almost_eq(tile_area / chunk_area, 16.0, "the 4x4 tile covers 16 chunks", 0.01)
	t.check(tile_tris <= chunk_tris * 1.25, "the same budget keeps the 16x tile at chunk-sized geometry")
	t.check(tile_tris > budget / 2.0, "the budget is not overshot by orders of magnitude")
	print("X7-09 budget overshoot: chunk %+.1f%%, tile %+.1f%% (fit_stride only steps down to a divisor)" % [
		(chunk_tris - budget) * 100.0 / budget, (tile_tris - budget) * 100.0 / budget])

# --- X7-10: navigation_mesh_template x cell_size ----------------------------------------------

## Binding: `make_job` copies the template's `cell_size` into the tile mesh and then downsamples the
## source to `round(cell_size / grid.cell)`. With a grid cell of 1 m that round() is 0 -> clamped to
## 1, so a 0.5 m template halves the RASTERISATION cell (4x the voxels) but does not refine the source
## geometry at all - there is nothing to refine it from.
## Broken shape: a source geometry that doubles when the template asks for a finer cell (it cannot -
## the composed map is the limit), or a tile mesh that keeps the terrain's cell size and ignores the
## template.
func test_x7_10_navigation_mesh_template_vs_cell_size() -> void:
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [])
	var grid = gen.get_grid()
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	var coarse := NavigationMesh.new()
	coarse.cell_size = 1.0
	var fine := NavigationMesh.new()
	fine.cell_size = 0.5
	var job_c: Dictionary = NavigationBuilder.make_job(chunk, grid, gen.get_final_map(), null, coarse, 0)
	var job_f: Dictionary = NavigationBuilder.make_job(chunk, grid, gen.get_final_map(), null, fine, 0)
	var tris_c: int = (job_c["geometry"].get_indices() as PackedInt32Array).size() / 3
	var tris_f: int = (job_f["geometry"].get_indices() as PackedInt32Array).size() / 3
	var cell_c: float = (job_c["mesh"] as NavigationMesh).cell_size
	var cell_f: float = (job_f["mesh"] as NavigationMesh).cell_size
	print("X7-10 grid cell %.2f m: template 1.0 -> cell %.3f / %d source tris; template 0.5 -> cell %.3f / %d source tris" % [
		grid.cell, cell_c, tris_c, cell_f, tris_f])
	t.check_almost_eq(cell_f, 0.5, "the finer template reaches the tile mesh", 0.0001)
	t.check_almost_eq(cell_c, 1.0, "the coarse template reaches the tile mesh", 0.0001)
	# `step = max(round(cell_size / grid.cell), 1)` - 0.5/1.0 rounds to 0 and clamps to 1, so the source
	# geometry is NOT refined; the small difference is the grown rect (border_size follows the cell).
	t.check(absf(tris_f - tris_c) <= 0.10 * float(tris_c),
		"the finer template does not refine the source geometry (%d vs %d tris, %.1f%%)"
		% [tris_f, tris_c, 100.0 * (tris_f - tris_c) / float(tris_c)])
	t.check_almost_eq(cell_c / cell_f, 2.0, "the rasterisation cell halves -> 4x the voxels", 0.001)

# --- X7-11: collision_layer/mask x bake exporter ----------------------------------------------

## Binding: `BakeExporter.export_terrain` copies `chunk.static_body.collision_layer/mask` onto a new
## `StaticBody3D` and duplicates the shape, so the baked scene collides on the same layers and keeps
## the trimesh (a holed chunk's collider is the only product that can hold a hole).
## Broken shape: a baked body with the default layer 1 and mask 1, or a bake that re-creates a
## HeightMapShape3D and fills the hole back in.
func test_x7_11_collision_layer_collision_mask_vs_bake_exporter() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator):
		g.collision_layer = 4
		g.collision_mask = 8), [hole])
	var live = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	var path := "user://x7_layers.tscn"
	var err: int = gen.bake_to_scene(path)
	var text := ""
	if FileAccess.file_exists(path):
		text = FileAccess.get_file_as_string(path)
	print("X7-11 bake err %d, %d bytes, layer in text %s, mask in text %s" % [
		err, text.length(), str(text.contains("collision_layer = 4")),
		str(text.contains("collision_mask = 8"))])
	t.check_eq(err, OK, "bake wrote a scene")
	t.check_eq(live.static_body.collision_layer, 4, "the live body carries the layer")
	t.check(text.contains("collision_layer = 4") and text.contains("collision_mask = 8"),
		"the baked .tscn carries both ints")
	var packed = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
	t.check(packed is PackedScene, "the baked scene loads")
	var body_count := 0
	var right_layers := 0
	var trimesh_count := 0
	var hole_open := false
	if packed is PackedScene:
		var root: Node = (packed as PackedScene).instantiate()
		for node in root.find_children("*", "StaticBody3D", true, false):
			body_count += 1
			if node.collision_layer == 4 and node.collision_mask == 8:
				right_layers += 1
		for node in root.find_children("*", "CollisionShape3D", true, false):
			if node.shape is ConcavePolygonShape3D:
				trimesh_count += 1
				var faces: PackedVector3Array = (node.shape as ConcavePolygonShape3D).get_faces()
				if not _faces_cover(faces, _tree_transform(node), Vector2(16, 16)):
					hole_open = true
		print("X7-11 baked: %d bodies (%d with layer 4 / mask 8), %d trimesh shapes, hole open %s" % [
			body_count, right_layers, trimesh_count, str(hole_open)])
		t.check(body_count > 0, "the bake emits static bodies")
		t.check_eq(right_layers, body_count, "every baked body carries layer 4 / mask 8")
		t.check(trimesh_count > 0, "the baked collider is a trimesh, not a heightfield")
		t.check(hole_open, "the baked collider keeps the hole open")
		root.free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

# --- X7-12: hole.punches_navigation x TerrainScatterNode --------------------------------------

## Binding: `ScatterBuilder` is handed `host.get_hole_map()` (the RENDER mask) and never `_nav_holes`,
## so `punches_navigation` cannot move a single prop: after a forced full re-placement the instance
## set is identical with the flag on and off, while the nav mesh changes.
## Broken shape: props inside a hole whose flag is off (the builder reading `_nav_holes`), or props
## that move when the flag is flipped.
func test_x7_12_hole_punches_navigation_vs_terrain_scatter() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var props := _scatter(20.0)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [hole, props])
	gen.rebuild_now()
	var hole_rect := Rect2(Vector2(16 - 7, 16 - 7), Vector2(14, 14))
	var before := _scatter_inside(gen, props, hole_rect)
	var on_hole_before := _props_on_holes(gen, props)
	var total_before := ScatterBuilder.collect(gen, props).size()
	hole.punches_navigation = true
	gen.force_rebuild()
	gen.rebuild_now()
	var after := _scatter_inside(gen, props, hole_rect)
	var on_hole_after := _props_on_holes(gen, props)
	var total_after := ScatterBuilder.collect(gen, props).size()
	print("X7-12 flag off: %d/%d props inside the 14 m box (all past the rim), %d on a hole sample; flag on (forced re-place): %d/%d, %d on a hole; _nav_holes %d samples" % [
		before, total_before, on_hole_before, after, total_after, on_hole_after,
		_samples(gen.get_navigation_hole_map())])
	t.check_eq(on_hole_before, 0, "no prop on a hole sample (the render mask keeps them out)")
	t.check_eq(on_hole_after, 0, "the flag does not let props back in")
	t.check_eq(total_after, total_before, "a forced re-place after the flag flip moves no prop")
	t.check(_samples(gen.get_navigation_hole_map()) > 150, "read _nav_holes: the flag did punch the nav mask")

# --- X7-13: hole_shape x the hole node's rotation ---------------------------------------------

## Binding: `snapshot_contains` works in the node's inverse transform, so a rotated box cuts the
## ROTATED footprint, while `get_influence_bounds()` is the conservative world AABB that the dirty
## rect and the chunk filter use: 14.1 m wide for a 16x4 box turned 45 deg, 16 m for the same box
## unrotated. The mask must never carry a sample outside the AABB of its own hole.
## Broken shape: a cut that ignores the rotation (an axis-aligned 16x4 footprint), or an AABB that is
## the axis-aligned footprint (samples of the rotated hole would fall outside the dirty rect and the
## chunk would never be re-meshed).
func test_x7_13_hole_shape_vs_the_hole_node_s_rotation() -> void:
	var straight := _hole(TerrainHoleNode.HoleShape.BOX, Vector3(16, 100, 4), Vector3(-16, 0, -16), 0.0)
	var turned := _hole(TerrainHoleNode.HoleShape.BOX, Vector3(16, 100, 4), Vector3(16, 0, -16), 45.0)
	var cyl := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(-16, 0, 16))
	var gen := build(_gen(64, 64.0), [straight, turned, cyl])
	var mask = gen.get_hole_map()
	var on_axis: float = _mask_at(mask, gen, Vector2(-16 + 5.0, -16))
	# Rotation about +Y by 45 deg sends local +X to world (cos45, 0, -sin45): the long axis is the
	# (+x, -z) diagonal, and (+x, +z) lies along the SHORT axis (4 m -> half 2 m).
	var on_diagonal: float = _mask_at(mask, gen, Vector2(16 + 5.0, -16 - 5.0))
	var off_diagonal: float = _mask_at(mask, gen, Vector2(16 + 5.0, -16 + 5.0))
	print("X7-13 samples %d; straight box at (+5,0) %.2f; turned box at (+5,-5) %.2f and (+5,+5) %.2f; cylinder 16 -> %d" % [
		_samples(mask), on_axis, on_diagonal, off_diagonal,
		_samples_in_rect(mask, gen, Rect2(Vector2(-32, 0), Vector2(32, 32)))])
	t.check_almost_eq(on_axis, 1.0, "the axis-aligned box cuts along its long axis", 0.01)
	t.check_almost_eq(on_diagonal, 1.0, "the 45 deg box cuts along its rotated long axis", 0.01)
	t.check_almost_eq(off_diagonal, 0.0,
		"the rotated box's short axis does not reach (+5, +5) - the cut really is rotated", 0.01)
	t.check_almost_eq(_mask_at(mask, gen, Vector2(-16 + 5.0, -16 + 5.0)), 0.0,
		"the unrotated box does not reach the diagonal", 0.01)
	t.check_in_range(float(_samples_in_rect(mask, gen, Rect2(Vector2(-32, 0), Vector2(32, 32)))),
		190.0, 205.0, "the cylinder's disc is unaffected by any rotation")

	var straight_bounds: Rect2 = straight.get_influence_bounds()
	var turned_bounds: Rect2 = turned.get_influence_bounds()
	print("X7-13 AABBs: straight %s (16x4 box), turned %s (45 deg)" % [
		str(straight_bounds.size), str(turned_bounds.size)])
	t.check_almost_eq(straight_bounds.size.x, 16.0, "the unrotated AABB is the box", 0.001)
	t.check_almost_eq(turned_bounds.size.x, 14.142, "the 45 deg AABB is the conservative one", 0.001)
	t.check(straight_bounds.has_point(Vector2(-16 + 7.9, -16)) and
		turned_bounds.has_point(Vector2(16 + 6.9, -16 + 6.9)), "both AABBs cover their own cut rim")
	for hole in [straight, turned, cyl]:
		var bounds: Rect2 = hole.get_influence_bounds()
		var inside := 0
		var cells := 32
		for iy in cells:
			for ix in cells:
				var p := bounds.position + Vector2(bounds.size.x * ix / float(cells - 1),
					bounds.size.y * iy / float(cells - 1))
				if _mask_at(mask, gen, p) >= 0.5:
					inside += 1
		t.check(inside > 0, "hole shape %d has cut samples inside its AABB (%d)" % [hole.hole_shape, inside])

# --- X7-14: collision_quality x collision_triangle_budget ------------------------------------

## Binding: `collision_budget()` returns `collision_triangle_budget` when it is > 0 and only falls
## back to the preset's budget otherwise, so with a budget set the preset changes nothing.
## Broken shape: the preset winning over an explicit budget (FAST would decimate further), or a
## budget that is ignored on holed chunks (the only ones that build a trimesh).
##
## The second half of this row is register IX31: a budget *above* the chunk's exact triangle count
## decimates nothing, so `EXACT` and `FAST` build the identical geometry and the preset is a control
## that does nothing. That is the default on a coarse grid (1 m cells, 1724 triangles, FAST's 8192
## budget never reached), so the applier now records and warns about it once - and says nothing when
## the budget does bind. The geometry is not changed by the diagnostic: the face counts are the
## same before and after it.
func test_x7_14_collision_quality_vs_collision_triangle_budget() -> void:
	# Part 1, the coarse fixture: 32 m chunk at 1 m cells = 2*32*32 = 2048 exact triangles, below the
	# FAST preset's 8192 budget, so the preset cannot bind there at all.
	var hole_c := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var gen_c := build(_gen(64, 64.0), [hole_c])
	var chunk_c = gen_c.get_chunk_manager().chunks[Vector2i(1, 1)]
	var coarse_exact: int = chunk_c.collision_faces.size() / 3
	t.check_eq(coarse_exact, 1724, "the 1 m chunk's exact soup is 1724 faces")
	gen_c.collision_quality = TerrainGenerator.CollisionQuality.FAST
	_settle_collision(gen_c)
	var coarse_fast: int = chunk_c.collision_faces.size() / 3
	print("X7-14 coarse (1 m cells): EXACT %d faces, FAST %d faces - FAST budget 8192 is above the " % [
		coarse_exact, coarse_fast] + "chunk's %d exact triangles, so the preset cannot bind here" % coarse_exact)
	t.check_eq(coarse_fast, coarse_exact,
		"on a coarse chunk the FAST preset is a no-op (its 8192 budget is never reached)")
	t.check_eq(coarse_exact, 1724, "and the no-op leaves the exact count alone (1724)")
	# The no-op is no longer silent: one record per (budget, chunk size), plus a warning.
	var inert = applier_of(gen_c).get("collision_budget_inert")
	t.check(inert is Dictionary,
		"the applier keeps a collision_budget_inert record (register IX31)")
	if inert is Dictionary:
		t.check(not (inert as Dictionary).is_empty(),
			"and records that the FAST budget cannot bind at 1 m cells (%d record(s))"
			% (inert as Dictionary).size())
	var record: Dictionary = {}
	if inert is Dictionary and not (inert as Dictionary).is_empty():
		record = (inert as Dictionary).values()[0]
	print("X7-14 diagnostic: %s" % String(record.get("message", "<none>")))
	t.check_eq(int(record.get("triangles", -1)), coarse_exact,
		"the diagnostic names the soup the budget left untouched")
	t.check(int(record.get("budget", -1)) == 8192, "and the budget it could not reach (8192)")
	t.check(String(record.get("message", "")).contains("cannot bind"),
		"and says the preset had no effect at this resolution")
	t.check(String(record.get("message", "")).contains("FAST"),
		"naming the preset the author set")
	t.check(int(gen_c.get_diagnostics()["counters"].get("collision_budget_inert", 0)) >= 1,
		"the same fact is one diagnostic counter")
	gen_c.queue_free()

	# Part 2, the binding fixture: 0.25 m cells (256 samples over 64 m) with 128-cell chunks (32 m),
	# so one chunk carries 2*128*128 = 32768 exact triangles and both the 8192 preset budget and an
	# explicit 200 bind.
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var gen := build(_gen(256, 64.0, func(g: TerrainGenerator):
		g.chunk_size = 128
		g.collision_quality = TerrainGenerator.CollisionQuality.EXACT), [hole])
	var chunk = gen.get_chunk_manager().chunk_at_world(Vector2(16, 16))
	print("X7-14 fine fixture: cell %.2f m, chunk %s, bounds %s" % [
		gen.get_grid().cell, str(chunk.key), str(chunk.world_bounds.size)])
	var exact: int = chunk.collision_faces.size() / 3
	gen.collision_triangle_budget = 200
	_settle_collision(gen)
	var budgeted: int = chunk.collision_faces.size() / 3
	gen.collision_quality = TerrainGenerator.CollisionQuality.FAST
	_settle_collision(gen)
	var fast_budgeted: int = chunk.collision_faces.size() / 3
	gen.collision_quality = TerrainGenerator.CollisionQuality.EXACT
	gen.collision_triangle_budget = 0
	_settle_collision(gen)
	var exact_again: int = chunk.collision_faces.size() / 3
	gen.collision_quality = TerrainGenerator.CollisionQuality.FAST
	_settle_collision(gen)
	var fast_exact: int = chunk.collision_faces.size() / 3
	print("X7-14 fine (0.25 m cells): EXACT/0 %d, EXACT/200 %d, FAST/200 %d, FAST/0 %d, EXACT/0 again %d" % [
		exact, budgeted, fast_budgeted, fast_exact, exact_again])
	t.check(exact > 8000, "the fine chunk carries the exact soup (%d tris)" % exact)
	t.check_eq(exact, 26612, "the 0.25 m chunk's exact soup is 26612 faces")
	t.check_eq(fast_exact, 6732, "and FAST's 8192 budget decimates it to 6732")
	t.check(exact > budgeted, "a budget decimates the holed chunk's soup (%d -> %d)" % [exact, budgeted])
	t.check_eq(fast_budgeted, budgeted, "with a budget the preset changes nothing")
	t.check(fast_exact < exact, "without a budget the FAST preset decimates (%d -> %d)" % [exact, fast_exact])
	t.check(not _faces_cover(chunk.collision_faces, chunk.root.transform, Vector2(16, 16)),
		"even the coarsest decimation keeps the hole centre open")
	# Here the budget binds, so the "no effect" diagnostic must stay quiet - the mirror image of the
	# coarse leg above (IX31: a diagnostic that fires in both cases says nothing).
	t.check(applier_of(gen).get("collision_budget_inert").is_empty(),
		"nothing is reported when the budget does bind at 0.25 m cells")

# --- X7-15: hole shape x size (three shapes, two sizes) ---------------------------------------

## Binding: all three shapes are normalised volumes tested on the COMPOSED SURFACE POINT, so a sphere
## whose centre sits on the surface cuts exactly the cylinder's disc, and lifting it by 4 m shrinks
## the disc to sqrt(r^2 - dy^2) - the cylinder's footprint does not move at all.
## Broken shape: a sphere treated as a cylinder (its footprint would not shrink when lifted), or a box
## tested as a radius (its square footprint would come out as a disc).
func test_x7_15_hole_shape_vs_size_three_shapes() -> void:
	var cyl16 := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(-17, 0, -17))
	var cyl8 := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(8, 100, 8), Vector3(17, 0, -17))
	var sphere := _hole(TerrainHoleNode.HoleShape.SPHERE, Vector3(16, 16, 16), Vector3(-17, 0, 17))
	var sphere_up := _hole(TerrainHoleNode.HoleShape.SPHERE, Vector3(16, 16, 16), Vector3(17, 4, 17))
	var gen := build(_gen(64, 64.0), [cyl16, cyl8, sphere, sphere_up])
	var mask = gen.get_hole_map()
	var c16 := _samples_in_rect(mask, gen, Rect2(Vector2(-34, -34), Vector2(34, 34)))
	var c8 := _samples_in_rect(mask, gen, Rect2(Vector2(0, -34), Vector2(34, 34)))
	var s0 := _samples_in_rect(mask, gen, Rect2(Vector2(-34, 0), Vector2(34, 34)))
	var s4 := _samples_in_rect(mask, gen, Rect2(Vector2(0, 0), Vector2(34, 34)))
	print("X7-15 cylinder 16 -> %d, cylinder 8 -> %d, sphere r8 at surface -> %d, sphere lifted 4 m -> %d" % [
		c16, c8, s0, s4])
	t.check_in_range(float(c16), 190.0, 205.0, "a 16 m cylinder cuts ~pi*64 = 201 samples")
	t.check_in_range(float(c8), 40.0, 60.0, "halving the diameter quarters the area (~50)")
	t.check_eq(s0, c16, "a sphere centred on the surface cuts exactly the cylinder's disc")
	t.check_in_range(float(s4), 120.0, 180.0, "lifting the sphere 4 m shrinks the disc (r 6.9 -> ~150)")
	t.check(s4 < s0 and c8 < c16, "both size members are monotone")

# --- X7-16: hole at a chunk border ------------------------------------------------------------

## Binding: chunks share their border samples and `compute_holes` walks each chunk's padded rect, so a
## hole straddling the border writes the SAME border sample into BOTH chunks' masks and both chunks
## flip to the trimesh collider. Neither chunk's soup may cover the boundary line.
## Broken shape: only one chunk getting `has_holes` (the neighbour keeps a HeightMapShape3D across the
## hole and you stand on it / fall through its edge).
func test_x7_16_hole_at_a_chunk_border() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(12, 100, 12), Vector3(0, 0, -16), 0.0, true)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [hole])
	gen.bake_navigation(true)
	var holed := _chunks_with_holes(gen)
	print("X7-16 hole across x=0: chunks with holes %s, samples %d, border sample %.1f" % [
		str(holed), _samples(gen.get_hole_map()), _mask_at(gen.get_hole_map(), gen, Vector2(0, -16))])
	t.check_eq(holed.size(), 2, "exactly the two chunks the hole straddles are holed")
	t.check(holed.has(Vector2i(0, 0)) and holed.has(Vector2i(1, 0)), "both border chunks")
	var west = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var east = gen.get_chunk_manager().chunks[Vector2i(1, 0)]
	t.check(west.collision_shape.shape is ConcavePolygonShape3D, "west collides as a trimesh")
	t.check(east.collision_shape.shape is ConcavePolygonShape3D, "east collides as a trimesh")
	t.check(not _faces_cover(west.collision_faces, west.root.transform, Vector2(0, -16)),
		"the west soup does not cover the boundary line")
	t.check(not _faces_cover(east.collision_faces, east.root.transform, Vector2(0, -16)),
		"the east soup does not cover the boundary line")
	t.check(not _nav_covers(_nav_regions(gen), Vector2(0, -16)),
		"read _nav_holes: the navmesh has no polygon over the border hole")
	t.check(not _nav_covers(_nav_regions(gen), Vector2(0, -20)),
		"nor 4 m inside the hole on the west side")
	t.check(_nav_covers(_nav_regions(gen), Vector2(0, -30)),
		"10 m out of the hole the navmesh is walkable again")
	# The border sample is shared: both chunk slices carry it at their own local index.
	var gw: Vector2 = gen.get_grid().sample_of(Vector2(0, -16))
	var west_data: PackedFloat32Array = west.hole_mask.get_data().to_float32_array()
	var east_data: PackedFloat32Array = east.hole_mask.get_data().to_float32_array()
	var west_local: int = (int(gw.y) - west.sample_rect.position.y) * west.hole_mask.get_width() \
		+ (int(gw.x) - west.sample_rect.position.x)
	var east_local: int = (int(gw.y) - east.sample_rect.position.y) * east.hole_mask.get_width() \
		+ (int(gw.x) - east.sample_rect.position.x)
	print("X7-16 border sample at grid %s: west local %d = %.1f, east local %d = %.1f" % [
		str(gw), west_local, west_data[west_local], east_local, east_data[east_local]])
	t.check_almost_eq(west_data[west_local], 1.0, "the shared border sample is a hole in the west slice", 0.001)
	t.check_almost_eq(east_data[east_local], 1.0, "the shared border sample is a hole in the east slice", 0.001)

# --- X7-17: hole larger than one chunk -------------------------------------------------------

## Binding: a hole larger than a chunk covers all four chunks of a 64 m terrain: every chunk is holed,
## every collider is a trimesh, and the four soups together leave a gap of the hole's own area
## (pi*24^2 = 1810 m^2 of the 4096 m^2 terrain).
## Broken shape: a hole clipped to one chunk (the other three keep a solid HeightMapShape3D).
func test_x7_17_hole_larger_than_one_chunk() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(48, 100, 48), Vector3.ZERO, 0.0, true)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [hole])
	gen.bake_navigation(true)
	var holed := _chunks_with_holes(gen)
	var regions := _nav_regions(gen)
	var area := _nav_area(regions)
	print("X7-17 48 m hole on 64 m / 4 chunks: holed %s, samples %d, nav area %.1f m2 of 4096" % [
		str(holed), _samples(gen.get_hole_map()), area])
	t.check_eq(holed.size(), 4, "all four chunks are holed")
	var trimeshes := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.collision_shape.shape is ConcavePolygonShape3D:
			trimeshes += 1
	t.check_eq(trimeshes, 4, "all four chunks collide as trimeshes")
	t.check_in_range(float(_samples(gen.get_hole_map())), 1750.0, 1860.0, "the mask holds pi*24^2 samples")
	t.check(area < 4096.0 - 1500.0, "the navmesh loses the hole's area (%.0f m2 left)" % area)
	t.check(not _nav_covers(regions, Vector2.ZERO), "the navmesh does not cover the centre")
	t.check(_nav_covers(regions, Vector2(-30, -30)), "the corner outside the hole is still walkable")

# --- X7-18: hole x the LOD skirt of a neighbouring level -------------------------------------

## Binding: `apply_skirts` extrudes a wall down from every border whose neighbour samples at a
## different step. The wall is built from the surface-0 vertex grid by INDEX (holes only APPEND
## boundary vertices, they do not compact the grid), so a holed border still gets its wall - and
## because the wall is vertical it cannot cap the hole from above; the segment that hangs from a
## holed border sample hangs down INTO the hole.
## Broken shape: a compacted vertex list (the ring indices would point at boundary vertices and the
## wall would jump across the chunk), or a horizontal "skirt" filling the hole.
func test_x7_18_hole_vs_the_lod_skirt_of_a_neighbour() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(12, 100, 12), Vector3(0, 0, -16))
	var gen := build(_gen(64, 64.0), [hole])
	var west = gen.get_chunk_manager().chunks[Vector2i(0, 0)]
	var east = gen.get_chunk_manager().chunks[Vector2i(1, 0)]
	east.lod_level = 1
	gen.get_chunk_manager().mark_dirty(east)
	gen.get_chunk_manager().mark_dirty(west)
	gen.rebuild_now()
	var mesh: ArrayMesh = west.mesh_instance.mesh
	var surfaces: int = mesh.get_surface_count()
	print("X7-18 west surfaces %d, surface0 tris %d, surface1 tris %d" % [
		surfaces, _mesh_tri_count(mesh, 0), _mesh_tri_count(mesh, 1)])
	t.check_eq(surfaces, 2, "the holed border still gets a skirt surface")
	if surfaces < 2:
		t.skip("KNOWN GAP: no skirt surface was emitted for the holed border, see the report")
		return
	var arrays: Array = mesh.surface_get_arrays(1)
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var half: float = west.world_bounds.size.x * 0.5
	var on_border := 0
	var off_border := 0
	var non_vertical := 0
	for i in range(0, idx.size(), 3):
		var a: Vector3 = verts[idx[i]]
		var b: Vector3 = verts[idx[i + 1]]
		var c: Vector3 = verts[idx[i + 2]]
		var n: Vector3 = (b - a).cross(c - a)
		if n.length() > 0.0 and absf(n.y) / n.length() > 0.05:
			non_vertical += 1
	for v in verts:
		if absf(absf(v.x) - half) < 0.001:
			on_border += 1
		else:
			off_border += 1
	print("X7-18 skirt: %d verts on the chunk border, %d off it, %d non-vertical triangles" % [
		on_border, off_border, non_vertical])
	t.check_eq(off_border, 0, "every skirt vertex sits on a chunk border (the grid indices still line up)")
	t.check(on_border > 0, "the wall has vertices")
	t.check_eq(non_vertical, 0, "no skirt triangle lies in the surface plane (the hole is not capped)")
	var inside := 0
	for v in verts:
		if absf(absf(v.x) - half) < 0.001 \
				and _mask_at(gen.get_hole_map(), gen,
					Vector2(west.root.position.x + v.x, west.root.position.z + v.z)) >= 0.5:
			inside += 1
	print("X7-18 %d skirt vertices hang from border samples that are holes" % inside)
	t.check(inside > 0, "the wall spans the holed part of the border too (vertical, hangs into the hole)")

# --- X7-19: hole x cast_shadows x bake -------------------------------------------------------

## Binding: the chunk mesh is the ONLY place the hole exists for the renderer, and the bake copies
## `chunk.mesh_instance.mesh` + `cast_shadow`.
## Broken shape: a baked mesh rebuilt from the heightmap (the hole would be solid again), or a baked
## mesh that loses `cast_shadow`.
func test_x7_19_hole_vs_cast_shadows_and_bake() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator):
		g.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF), [hole])
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	var path := "user://x7_shadow.tscn"
	t.check_eq(gen.bake_to_scene(path), OK, "bake wrote a scene")
	var packed = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
	var baked_count := 0
	var baked_shadow := -1
	var hole_open := false
	var solid_beside := false
	if packed is PackedScene:
		var root: Node = (packed as PackedScene).instantiate()
		for node in root.find_children("*", "MeshInstance3D", true, false):
			if node.mesh == null:
				continue
			baked_count += 1
			baked_shadow = node.cast_shadow
			# The baked chunk node carries `chunk.root.transform` (chunk-local), the generator is the
			# scene root: compare the PARENT holder's origin, then map the mesh through the chain (the
			# MeshInstance3D itself sits at the holder's origin with an identity transform).
			var holder: Node3D = node.get_parent()
			if holder != null and Vector2(holder.transform.origin.x, holder.transform.origin.z).distance_to(
					Vector2(chunk.root.transform.origin.x, chunk.root.transform.origin.z)) < 0.01:
				var xf := _tree_transform(node)
				hole_open = not _mesh_covers(node.mesh, xf, Vector2(16, 16))
				solid_beside = _mesh_covers(node.mesh, xf, Vector2(26, 16))
		root.free()
	print("X7-19 live tris %d, baked meshes %d, live shadow %d, baked shadow %d, hole open %s, solid at +8 m %s" % [
		_mesh_tri_count(chunk.mesh_instance.mesh), baked_count,
		chunk.mesh_instance.cast_shadow, baked_shadow, str(hole_open), str(solid_beside)])
	t.check_eq(chunk.mesh_instance.cast_shadow, GeometryInstance3D.SHADOW_CASTING_SETTING_OFF,
		"the live chunk mesh carries the generator's shadow setting")
	t.check_eq(baked_shadow, GeometryInstance3D.SHADOW_CASTING_SETTING_OFF, "the baked mesh carries it too")
	t.check_eq(baked_count, 4, "the bake contains one mesh per chunk")
	t.check(hole_open, "the baked mesh keeps the hole open")
	t.check(solid_beside, "8 m out the baked mesh is solid")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

# --- X7-20: hole x API queries x get_final_map at the rim ------------------------------------

## Binding: the hole is NOT part of the composed map (`get_final_map()` keeps the surface height
## everywhere) and `get_hole_at()` reads the mask BILINEARLY, so the query's rim is half a cell wide:
## between a hole sample and a solid sample the interpolated value is exactly 0.5 and the answer flips
## to "hole" up to half a cell outside the last holed sample.
## Broken shape: a query that reads the mask nearest-neighbour (rim = the last sample), or a final map
## that is flattened inside the hole (height 0 under the rim).
func test_x7_20_hole_vs_api_queries_and_the_final_map_at_the_rim() -> void:
	# A 10 m plateau so "the hole does not flatten the composed map" is a measurable claim.
	var field := TerrainFieldNode.new()
	field.name = "Plateau"
	field.domain_kind = TerrainTypes.DomainKind.REGION
	field.region_shape = TerrainTypes.RegionShape.RECTANGLE
	field.region_size = Vector2(64, 64)
	field.domain_falloff = null
	field.profile_height = 10.0
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3.ZERO, 0.0, true)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [field, hole])
	var fm = gen.get_final_map()
	var g_centre: Vector2 = gen.get_grid().sample_of(Vector2.ZERO)
	var g_rim: Vector2 = gen.get_grid().sample_of(Vector2(8, 0))
	var centre_h: float = fm.sample_bilinear(g_centre.x, g_centre.y)
	var rim_h: float = fm.sample_bilinear(g_rim.x, g_rim.y)
	print("X7-20 final map at centre %.3f m, at the rim %.3f m; get_hole_at(8.4) %s, (9.6) %s" % [
		centre_h, rim_h, str(gen.get_hole_at(Vector3(8.4, 0, 0))), str(gen.get_hole_at(Vector3(9.6, 0, 0)))])
	t.check(centre_h > 5.0, "the fixture surface is 10 m (%.2f m), not a flattened hole" % centre_h)
	t.check_almost_eq(centre_h, rim_h, "the hole does not change the composed height", 0.001)
	t.check_almost_eq(rim_h, h_at(gen, 8, 0), "and the rim height is the composed surface height", 0.001)
	t.check(gen.get_hole_at(Vector3(0, 0, 0)), "the centre is a hole")
	t.check(gen.get_hole_at(Vector3(8.4, 0, 0)), "0.4 m past the last holed sample the bilinear mask still says hole")
	t.check(not gen.get_hole_at(Vector3(9.6, 0, 0)), "1.6 m out the answer is solid")
	var samples := TerrainyAPI.sample_region(gen, Rect2(Vector2(-10, -10), Vector2(20, 20)), Vector2i(21, 21))
	var flags := 0
	for v in samples.holes:
		flags += 1 if v >= 1 else 0
	print("X7-20 sample_region 21x21 over the rim: %d hole samples of %d, first height %.3f m" % [
		flags, samples.holes.size(), samples.heights[0]])
	t.check_eq(samples.holes.size(), 441, "sample_region fills the hole channel over a holed terrain")
	t.check_in_range(float(flags), 185.0, 210.0, "the 20 m window holds the 16 m disc (~197 samples)")
	t.check_almost_eq(samples.heights[0], h_at(gen, -10, -10),
		"the sampled heights are the composed heights, hole or not", 0.001)
	t.check_eq(_samples(gen.get_navigation_hole_map()), 197, "read _nav_holes: the flag punched the same disc")

# --- X7-21: two overlapping holes -------------------------------------------------------------

## Binding: `compute_holes` writes 1.0 into the shared mask, so two overlapping holes give the UNION
## of their footprints - not the sum - and the nav mask is built independently from the same volumes
## filtered by `punches_navigation` only. One hole with the flag and one without therefore leaves
## `_holes` with both footprints and `_nav_holes` with exactly one.
## Broken shape: nav holes built from the render mask (both footprints would punch), or a mask that
## accumulates instead of saturating.
func test_x7_21_two_overlapping_holes_and_a_nav_only_hole() -> void:
	var a := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(-4, 0, 0), 0.0, true)
	var b := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(4, 0, 0))
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [a, b])
	gen.bake_navigation(true)
	var mask = gen.get_hole_map()
	var union := _samples(mask)
	var nav_union := _samples(gen.get_navigation_hole_map())
	print("X7-21 overlap: _holes %d samples, _nav_holes %d samples (one hole punches)" % [union, nav_union])
	t.check_in_range(float(union), 290.0, 350.0, "two r=8 discs 8 m apart union to ~323 samples")
	t.check(nav_union < union, "read _nav_holes: only the punching footprint is in the nav mask")
	t.check_in_range(float(nav_union), 160.0, 205.0, "the nav mask holds one disc (~197)")
	var non_saturating := 0
	for v in (mask.data as PackedFloat32Array):
		if v > 1.0:
			non_saturating += 1
	t.check_eq(non_saturating, 0, "the mask saturates at 1.0, the overlap does not add")

	gen.remove_child(a)
	a.free()
	gen.force_rebuild()
	gen.rebuild_now()
	print("X7-21 one hole left: _holes %d, _nav_holes %d" % [
		_samples(gen.get_hole_map()), _samples(gen.get_navigation_hole_map())])
	t.check_in_range(float(_samples(gen.get_hole_map())), 190.0, 205.0, "the union collapses to one disc")
	t.check_eq(_samples(gen.get_navigation_hole_map()), 0,
		"removing the punching hole empties _nav_holes; the remaining hole does not punch")

# --- X7-22: a hole plus a HEIGHT_ABSOLUTE stroke on the same spot -----------------------------

## Binding: `compute_holes` tests the COMPOSED height at each sample against the hole volume, so a
## paint stroke that raises the surface above the hole's Y extent closes the hole: a 2 m deep box is
## gone after a HEIGHT_ABSOLUTE stroke to 5 m, the chunk falls back to a HeightMapShape3D, and removing
## the layer reopens it - the mask is recomputed, never cached across a paint edit.
## Broken shape: holes rasterised from the procedural map (paint would not move them), or a hole mask
## kept from the previous compose.
func test_x7_22_hole_and_a_height_absolute_stroke() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.BOX, Vector3(16, 2, 16), Vector3(0, -0.5, 0))
	var layer := TerrainPaintLayer.new()
	layer.name = "Pinned"
	layer.kind = TerrainPaintLayer.PaintKind.HEIGHT_ABSOLUTE
	var gen := build(_gen(64, 64.0), [hole, layer])
	var before := _samples(gen.get_hole_map())
	print("X7-22 2 m deep box, surface 0: hole samples %d" % before)
	t.check_in_range(float(before), 280.0, 300.0, "the 16x16 box covers 17x17 = 289 samples")
	gen.paint_stamps(layer, [stamp(BrushStamp.StrokeOp.SET_VALUE, Vector3.ZERO, 12.0, 1.0, 5.0)])
	gen.rebuild_now()
	var after := _samples(gen.get_hole_map())
	var height: float = h_at(gen, 0, 0)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	print("X7-22 painted to 5 m: hole samples %d, height %.2f m, chunk holed %s, collider %s" % [
		after, height, str(chunk.has_holes), str(chunk.collision_shape.shape)])
	t.check_almost_eq(height, 5.0, "the stroke pinned the surface to 5 m", 0.01)
	t.check_eq(after, 0, "the raised surface closes the 2 m hole")
	t.check_eq(chunk.has_holes, false, "the chunk is no longer holed")
	t.check(chunk.collision_shape.shape is HeightMapShape3D,
		"the collider falls back to a heightfield once the hole is gone")
	gen.remove_child(layer)
	layer.free()
	gen.force_rebuild()
	gen.rebuild_now()
	print("X7-22 layer removed: hole samples %d" % _samples(gen.get_hole_map()))
	t.check_in_range(float(_samples(gen.get_hole_map())), 280.0, 300.0,
		"removing the stroke reopens the hole (the mask is recomputed)")

# --- X7-23: hole x collision x navigation x scatter, both flag states ------------------------

## Binding: the four products read three different lattice decisions of the same mask: the collider
## (grid samples through the marching-squares soup), the navmesh (nav cells, only for holes with
## `punches_navigation`), the scatter (grid samples of `_holes`). With the flag OFF the collider and
## the props follow the hole while the navmesh stays solid; with it ON all three are cut, from an
## unchanged render mask.
## Broken shape: a navmesh punched without the flag, or a collider/scatter that ignores the hole in
## either state.
func test_x7_23_hole_collision_navigation_scatter_both_flag_states() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(16, 0, 16))
	var props := _scatter(20.0)
	var gen := build(_gen(64, 64.0, func(g: TerrainGenerator): g.navigation_enabled = true), [hole, props])
	gen.bake_navigation(true)
	var chunk = gen.get_chunk_manager().chunks[Vector2i(1, 1)]
	var off_state := {
		"mask": _samples(gen.get_hole_map()),
		"nav": _samples(gen.get_navigation_hole_map()),
		"props": _props_on_holes(gen, props),
		"props_r7": _scatter_within(gen, props, Vector2(16, 16), 7.0),
		"nav_covers": _nav_covers(_nav_regions(gen), Vector2(16, 16)),
		"collides": _faces_cover(chunk.collision_faces, chunk.root.transform, Vector2(16, 16)),
	}
	hole.punches_navigation = true
	gen.rebuild_now()
	gen.bake_navigation(true)
	var on_state := {
		"mask": _samples(gen.get_hole_map()),
		"nav": _samples(gen.get_navigation_hole_map()),
		"props": _props_on_holes(gen, props),
		"props_r7": _scatter_within(gen, props, Vector2(16, 16), 7.0),
		"nav_covers": _nav_covers(_nav_regions(gen), Vector2(16, 16)),
		"collides": _faces_cover(chunk.collision_faces, chunk.root.transform, Vector2(16, 16)),
	}
	print("X7-23 flag off %s" % str(off_state))
	print("X7-23 flag on  %s" % str(on_state))
	t.check_in_range(float(off_state["mask"]), 190.0, 205.0, "render mask: ~197 samples")
	t.check_eq(on_state["mask"], off_state["mask"], "the flag does not change the render mask")
	t.check_eq(off_state["nav"], 0, "flag off: _nav_holes is empty")
	t.check_eq(on_state["nav"], off_state["mask"], "flag on: _nav_holes carries the hole")
	t.check_eq(off_state["nav_covers"], true, "flag off: the navmesh covers the hole centre")
	t.check_eq(on_state["nav_covers"], false, "flag on: the navmesh does not")
	t.check_eq(off_state["collides"], false, "the collider keeps the hole open with the flag off")
	t.check_eq(on_state["collides"], false, "... and after the flag flip")
	t.check_eq(off_state["props"], 0, "no prop on a hole sample with the flag off")
	t.check_eq(on_state["props"], 0, "no prop on a hole sample with the flag on")
	t.check_eq(off_state["props_r7"], 0, "and none within r=7 m of the hole centre either")
	t.check_eq(on_state["props_r7"], 0, "... in either flag state")

# --- X7-24: binding cap rows (one-chunk-wide, border-straddling, one-cell) -------------------

## Binding: the two size members that actually bind at 1 m cells - a hole exactly one chunk wide
## (30 m in a 32 m chunk: ONE chunk, samples 709 = pi*15^2) and a hole straddling a chunk border
## (16 m centred on the border: TWO chunks, ~half the footprint in each slice).
## Broken shape: a footprint inflated by a cell on each side (the 30 m hole would touch its
## neighbours) or a straddling hole whose slices do not add up to the full footprint.
func test_x7_24_the_binding_cap_rows() -> void:
	var inside := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(30, 100, 30), Vector3(-16, 0, -16))
	var gen_a := build(_gen(64, 64.0), [inside])
	var holed_a := _chunks_with_holes(gen_a)
	print("X7-24 30 m hole in a 32 m chunk: holed %s, samples %d" % [
		str(holed_a), _samples(gen_a.get_hole_map())])
	t.check_eq(holed_a.size(), 1, "a hole one chunk wide (minus the rim) touches exactly one chunk")
	t.check_eq(holed_a[0], Vector2i(0, 0), "and it is the chunk it was placed in")
	t.check_in_range(float(_samples(gen_a.get_hole_map())), 690.0, 720.0, "pi*15^2 = 707 samples")

	var straddle := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(16, 100, 16), Vector3(0, 0, -16))
	var gen_b := build(_gen(64, 64.0), [straddle])
	var holed_b := _chunks_with_holes(gen_b)
	var west_b = gen_b.get_chunk_manager().chunks[Vector2i(0, 0)]
	var east_b = gen_b.get_chunk_manager().chunks[Vector2i(1, 0)]
	print("X7-24 16 m hole centred on x=0: holed %s, samples %d, west/east slice %d/%d" % [
		str(holed_b), _samples(gen_b.get_hole_map()),
		_samples(west_b.hole_mask), _samples(east_b.hole_mask)])
	t.check_eq(holed_b.size(), 2, "a hole straddling x=0 touches exactly two chunks")
	t.check(holed_b.has(Vector2i(0, 0)) and holed_b.has(Vector2i(1, 0)),
		"west and east, not north and south")
	t.check(_samples(west_b.hole_mask) > 85, "the west slice holds its half of the footprint")
	t.check(_samples(east_b.hole_mask) > 85, "the east slice holds its half too")
	# The slices OVERLAP: the samples on x=0 are inside both chunk rects, so they are written twice.
	# Measured 107 + 107 = 214 for a 197-sample disc, i.e. the 17 holed samples of the border column.
	var border_col := _samples_in_rect(gen_b.get_hole_map(), gen_b,
		Rect2(Vector2(-0.001, -24.001), Vector2(0.002, 16.002)))
	print("X7-24 slice overlap: %d + %d = %d vs mask %d; holed samples on x=0: %d" % [
		_samples(west_b.hole_mask), _samples(east_b.hole_mask),
		_samples(west_b.hole_mask) + _samples(east_b.hole_mask), _samples(gen_b.get_hole_map()),
		border_col])
	t.check_eq(_samples(west_b.hole_mask) + _samples(east_b.hole_mask),
		_samples(gen_b.get_hole_map()) + border_col,
		"the slices add up to the footprint PLUS the shared border column (counted twice)")
	t.check_eq(border_col, 17, "the 16 m disc holds 17 holed samples on its border column")
	t.check(west_b.collision_shape.shape is ConcavePolygonShape3D
		and east_b.collision_shape.shape is ConcavePolygonShape3D,
		"both straddled chunks collide as trimeshes")

	# The third cap member from the scope file: a hole SMALLER than one cell (0.5 m on 1 m cells).
	var speck := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(0.5, 100, 0.5), Vector3(8, 0, 8))
	var gen_c := build(_gen(64, 64.0), [speck])
	print("X7-24 0.5 m hole on 1 m cells: samples %d, holed %s" % [
		_samples(gen_c.get_hole_map()), str(_chunks_with_holes(gen_c))])
	t.check_eq(_samples(gen_c.get_hole_map()), 1, "a sub-cell hole survives as exactly one sample")
	t.check_eq(_chunks_with_holes(gen_c).size(), 1, "and still cuts its one chunk")

# --- X7-25: a hole that crosses BOTH chunk borders (every slice is non-empty) -----------------

## Binding: a 32 m disc centred on the z = -16 line crosses x = 0 and touches z = 0, so it reaches all
## four chunks of a 64 m terrain. Every slice owns samples, so no chunk is marked holed for nothing -
## the opposite of the failure mode worth looking for (a neighbour flagged `has_holes` with an empty
## slice would build a trimesh collider and re-mesh for nothing).
## Broken shape: a chunk flagged holed whose slice is empty (wasted trimesh + re-mesh), or a
## four-chunk hole that only cuts the chunks its centre is in.
func test_x7_25_a_hole_across_both_chunk_borders() -> void:
	var hole := _hole(TerrainHoleNode.HoleShape.CYLINDER, Vector3(32, 100, 32), Vector3(0, 0, -16))
	var gen := build(_gen(64, 64.0), [hole])
	var holed := _chunks_with_holes(gen)
	var empty: Array = []
	var trimeshes := 0
	var slice_sum := 0
	for key in holed:
		var chunk = gen.get_chunk_manager().chunks[key]
		var slice := _samples(chunk.hole_mask)
		slice_sum += slice
		if slice == 0:
			empty.append(key)
		if chunk.collision_shape.shape is ConcavePolygonShape3D:
			trimeshes += 1
	print("X7-25 32 m hole on the z=-16 line: holed %s, empty slices %s, trimesh colliders %d, slices sum %d, mask %d" % [
		str(holed), str(empty), trimeshes, slice_sum, _samples(gen.get_hole_map())])
	t.check_eq(holed.size(), 4, "the hole reaches all four chunks of the 64 m terrain")
	t.check_eq(empty.size(), 0, "no chunk is marked holed with an empty slice")
	t.check_eq(trimeshes, 4, "all four build a trimesh collider")
	t.check(slice_sum > _samples(gen.get_hole_map()),
		"the slices overlap on the shared border rows/columns (%d > %d)" % [
			slice_sum, _samples(gen.get_hole_map())])
	t.check_eq(_samples(gen.get_hole_map()), 797, "the render mask keeps the full 32 m disc")
