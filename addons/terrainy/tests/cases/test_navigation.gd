extends "res://addons/terrainy/tests/framework/test_case.gd"

## Navigation regions: tiled by default, one tile per `navigation_tile_chunks` square of chunks.
## A region per chunk is still reachable with `navigation_tile_chunks = 1` and is covered here too -
## it is what the per-chunk bookkeeping was written for.

func _nav_gen(tile_chunks: int = 4) -> TerrainGenerator:
	return make_generator(64, 64.0, func(g: TerrainGenerator):
		g.navigation_enabled = true
		g.navigation_debounce_ms = 0
		g.use_multithreading = false
		g.navigation_tile_chunks = tile_chunks)

func test_manual_bake_creates_one_region_per_tile() -> void:
	var gen := build(_nav_gen())
	var baked: Array = []
	gen.navigation_mesh_baked.connect(func(mesh, key): baked.append(key))
	gen.bake_navigation(true)
	# 64 m over 32 m chunks is 2x2 chunks: one tile at the default 4 chunks per side.
	t.check_eq(baked.size(), 1, "one bake per tile")
	var meshes := gen.get_navigation_meshes()
	t.check_eq(meshes.size(), 1, "one region installed")
	var polys := 0
	for m in meshes.values():
		polys += m.get_polygon_count()
	t.check(polys > 0, "navmesh has polygons")

## The per-chunk path has to keep working: scenes that tune `navigation_tile_chunks = 1` get exactly
## the old one-region-per-chunk behaviour, seams and keys included.
func test_one_region_per_chunk_when_tiling_is_off() -> void:
	var gen := build(_nav_gen(1))
	var baked: Array = []
	gen.navigation_mesh_baked.connect(func(mesh, key): baked.append(key))
	gen.bake_navigation(true)
	t.check_eq(baked.size(), 4, "one bake per chunk")
	t.check_eq(gen.get_navigation_meshes().size(), 4, "four regions installed")

## The tile has to cover its members, or the regions would leave the terrain between them unwalkable.
func test_a_tile_region_spans_its_chunks() -> void:
	var gen := build(_nav_gen(2))
	gen.bake_navigation(true)
	var tiles = gen.get_chunk_manager().nav_tiles
	t.check_eq(tiles.size(), 1, "2x2 chunks are one tile")
	var tile = tiles.values()[0]
	var whole: Rect2i = gen.get_grid().full_rect()
	t.check_eq(tile.sample_rect, whole, "the tile covers every sample of the grid")
	t.check(tile.region != null, "region node exists")
	if tile.region != null:
		var mesh: NavigationMesh = tile.region.navigation_mesh
		t.check(mesh != null and mesh.get_polygon_count() > 0, "the tile baked polygons")
		# The region sits on the tile centre in generator-local space, so its mesh lines up with the
		# chunk roots around it.
		t.check_almost_eq(float(tile.region.position.x), 0.0, "region centred on the grid")

func test_auto_rebake_after_edit_only_touches_dirty_chunks() -> void:
	var gen := build(_nav_gen())
	gen.bake_navigation(true)
	var baked: Array = []
	gen.navigation_mesh_baked.connect(func(mesh, key): baked.append(key))
	gen.add_child(make_field(2.0, Vector2(8, 8), Vector3(-16, 0, -16)))
	gen.rebuild_now()
	settle(gen)
	step(gen)
	t.check_eq(baked.size(), 1, "only the edited chunk re-baked")

func test_punching_hole_removes_navigable_area() -> void:
	var gen := build(_nav_gen())
	gen.bake_navigation(true)
	var area_before := _nav_area(gen)
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(16, 100, 16)
	hole.punches_navigation = true
	hole.position = Vector3(-16, 0, -16)
	gen.add_child(hole)
	gen.rebuild_now()
	gen.bake_navigation(true)
	t.check(_nav_area(gen) < area_before - 50.0, "navmesh area shrinks by the hole (%.0f -> %.0f)" % [area_before, _nav_area(gen)])

func _nav_area(gen: TerrainGenerator) -> float:
	var area := 0.0
	for mesh in gen.get_navigation_meshes().values():
		var v: PackedVector3Array = mesh.get_vertices()
		for i in mesh.get_polygon_count():
			var p: PackedInt32Array = mesh.get_polygon(i)
			for k in range(1, p.size() - 1):
				area += 0.5 * absf((v[p[k]] - v[p[0]]).cross(v[p[k + 1]] - v[p[0]]).y)
	return area

func test_disabling_navigation_clears_regions() -> void:
	var gen := build(_nav_gen())
	gen.bake_navigation(true)
	gen.navigation_enabled = false
	t.check_eq(gen.get_navigation_meshes().size(), 0, "regions removed")
