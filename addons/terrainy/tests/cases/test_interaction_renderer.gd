extends "res://addons/terrainy/tests/framework/test_case.gd"

## Interaction sweep, area **X8**: chunk meshes, LOD skirts, materials and the size settings behind
## them (`chunk_size`, `chunk_resolution`, `texture_array_size`, `seam_skirt_depth`).
##
## Headless runs the dummy renderer: nothing is drawn, so every claim is about the mesh, node and
## uniform state that feeds the renderer.

const LodController = preload("res://addons/terrainy/gen/build/lod_controller.gd")
const ChunkJobs = preload("res://addons/terrainy/gen/build/chunk_jobs.gd")
const MaterialBuilder = preload("res://addons/terrainy/gen/build/material_builder.gd")
const SHADER_PATH := "res://addons/terrainy/shaders/terrain2_material.gdshader"

var _root_size_before: Vector2i = Vector2i.ZERO

func after_all() -> void:
	if _root_size_before != Vector2i.ZERO:
		tree.root.size = _root_size_before
		_root_size_before = Vector2i.ZERO
	super.after_all()

# --- fixtures -----------------------------------------------------------------------------------

## A generator that settles deterministically: no worker threads, no nav debounce, LOD off.
func _gen(resolution: int = 64, size: float = 64.0, configure: Callable = Callable()) -> TerrainGenerator:
	return make_generator(resolution, size, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false
		g.navigation_debounce_ms = 0
		g.enable_lod = false
		if configure.is_valid():
			configure.call(g))

## A camera with a realistic viewport: the derived LOD distances read the viewport height, and the
## applier only re-evaluates LOD for a camera that is inside the tree.
func _camera(position: Vector3) -> Camera3D:
	if _root_size_before == Vector2i.ZERO:
		_root_size_before = tree.root.size
	tree.root.size = Vector2i(1280, 720)
	var camera := Camera3D.new()
	camera.name = "X8Camera"
	camera.fov = 70.0
	spawn(camera)
	camera.global_position = position
	if Vector2(position.x, position.z).length() > 0.001:
		camera.look_at(Vector3.ZERO)
	camera.current = true
	return camera

func _mesh_verts(mesh_instance: MeshInstance3D, surface: int = 0) -> PackedVector3Array:
	if mesh_instance == null or mesh_instance.mesh == null:
		return PackedVector3Array()
	if surface >= mesh_instance.mesh.get_surface_count():
		return PackedVector3Array()
	return mesh_instance.mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX]

func _min_y(verts: PackedVector3Array) -> float:
	var out := INF
	for v in verts:
		out = minf(out, v.y)
	return out

func _max_y(verts: PackedVector3Array) -> float:
	var out := -INF
	for v in verts:
		out = maxf(out, v.y)
	return out

## Chunk count whose `MeshInstance3D` actually carries a mesh.
func _mesh_count(gen: TerrainGenerator) -> int:
	var n := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.mesh != null:
			n += 1
	return n

## Force one chunk to a coarse level and rebuild, the state a distance LOD switch produces. No
## `settle()` afterwards on purpose: settle pumps `_process()`, which runs the LOD pass and would
## re-derive the level from whatever camera is current.
func _force_level(gen: TerrainGenerator, key: Vector2i, level: int) -> void:
	var chunk = gen.get_chunk_manager().chunks[key]
	chunk.lod_level = level
	gen.get_chunk_manager().mark_dirty(chunk)
	gen.rebuild_now()

## World-XZ keyed heights of every chunk's surface 0, generator-local (chunk roots are local).
func _heights_by_world(gen: TerrainGenerator) -> Dictionary:
	var out := {}
	for chunk in gen.get_chunk_manager().chunks.values():
		var verts := _mesh_verts(chunk.mesh_instance, 0)
		if verts.is_empty():
			continue
		var origin: Vector3 = chunk.root.position
		for v in verts:
			var p: Vector3 = origin + v
			var key := Vector2i(roundi(p.x * 1000.0), roundi(p.z * 1000.0))
			if not out.has(key):
				out[key] = []
			out[key].append(p.y)
	return out

func _layer(layer_name: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = layer_name
	return l

func _set_layers(gen: TerrainGenerator, layers: Array) -> void:
	var typed: Array[TerrainyTextureLayer] = []
	for l in layers:
		typed.append(l)
	gen.texture_layers = typed

func _contrib(layer: TerrainyTextureLayer) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = TerrainySurfaceContribution.Mode.REPLACE
	c.strength = 1.0
	return c

## A TEXTURE paint layer added before the generator enters the tree.
func _paint_layer(gen: TerrainGenerator, index: int = 0) -> TerrainPaintLayer:
	var l := TerrainPaintLayer.new()
	l.name = "Paint"
	l.kind = TerrainPaintLayer.PaintKind.TEXTURE
	l.texture_layer_index = index
	gen.add_child(l)
	return l

func _stroke(gen: TerrainGenerator, layer: TerrainPaintLayer, x: float, z: float, radius: float = 8.0) -> void:
	var s := BrushStamp.new(BrushStamp.StrokeOp.TEXTURE, Vector3(x, 0, z), radius, 1.0)
	s.value = 1.0
	s.falloff_lut = PackedFloat32Array([1.0, 1.0])
	gen.paint_stamps(layer, [s])

## Depth of every skirt quad: the builder emits four vertices per quad, top a, top b, bottom a,
## bottom b (seam_builder.gd:146-176), so the wall depth is the exact y difference of the first and
## third vertex.
func _skirt_depths(chunk) -> PackedFloat32Array:
	var verts := _mesh_verts(chunk.mesh_instance, 1)
	var out := PackedFloat32Array()
	var i := 0
	while i + 3 < verts.size():
		out.append(verts[i].y - verts[i + 2].y)
		i += 4
	return out

## A relief field, so a seam or a texture comparison is not comparing two constants.
func _relief_field(height: float, size: Vector2) -> TerrainFieldNode:
	var f := make_field(height, size)
	var relief := TerrainReliefSource.new()
	relief.weight = 6.0
	relief.noise.frequency = 0.12
	relief.noise_seed = 7
	f.relief_layers = [relief] as Array[TerrainReliefSource]
	return f

# =================================================================================================
# X8-06 - seam_skirt_depth x cell_size x LOD step
# =================================================================================================

## X8-06 - `seam_skirt_depth` x `cell_size` x the LOD `step`.
##
## Binding: the derived wall depth is `clamp(2 * cell * step, 1, 6)`; at 1 m cells and step 2 it is
## 4 m. Any value > 0 *replaces* the derivation, so 0.1 m leaves a 0.1 m wall over a 2 m step - a
## crack that is 40x wider than the wall is deep.
## Broken shape: the explicit depth is added to (or clamped into) the derivation instead of replacing
## it, or `cast_shadows` re-meshes the chunk and drops the skirt surface while doing so.
func test_x8_06_seam_skirt_depth_vs_cell_size_and_lod_step() -> void:
	var gen := _gen(64, 64.0, func(g: TerrainGenerator) -> void:
		g.seam_skirts = true
		g.lod_auto = false)
	build(gen, [_relief_field(10.0, Vector2(64, 64))])
	t.check(settle(gen), "settled")
	var chunks = gen.get_chunk_manager()
	_force_level(gen, Vector2i(1, 0), 1)
	var coarse = chunks.chunks[Vector2i(1, 0)]
	var step: int = applier_of(gen).mesh_step(coarse)
	t.check_eq(step, 2, "a 32-cell chunk at level 1 builds at step 2")
	var derived: float = clampf(gen.get_grid().cell * float(step) * 2.0, 1.0, 6.0)
	t.check_almost_eq(derived, 4.0, "2 x cell x step = 4 m at 1 m cells")
	t.check_almost_eq(applier_of(gen).lod.skirt_depth(step), derived, "the derivation reaches the renderer", 0.001)
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2,
		"the coarse chunk carries its surface and the seam wall")
	var depths := _skirt_depths(coarse)
	t.check(depths.size() > 0, "the wall has quads (%d)" % depths.size())
	var worst := 0.0
	for d in depths:
		worst = maxf(worst, absf(d - derived))
	t.check(worst < 0.01, "every wall quad is exactly the derived %.2f m deep (worst %.3f m)" % [derived, worst])

	# cast_shadows re-meshes the chunk; the seam seal is not a shadow product.
	gen.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	gen.rebuild_now()
	t.check(settle(gen), "settled after the shadow change")
	t.check_eq(int(coarse.mesh_instance.cast_shadow), int(GeometryInstance3D.SHADOW_CASTING_SETTING_OFF),
		"the shadow setting reached the re-meshed chunk")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2,
		"and the re-mesh kept the seam wall")
	depths = _skirt_depths(coarse)
	worst = 0.0
	for d in depths:
		worst = maxf(worst, absf(d - derived))
	t.check(worst < 0.01, "still the derived depth (worst %.3f m)" % worst)

	# The explicit depth replaces the derivation.
	gen.seam_skirt_depth = 0.1
	gen.rebuild_now()
	t.check(settle(gen), "settled after the skirt depth change")
	t.check_almost_eq(applier_of(gen).lod.skirt_depth(step), 0.1, "0.1 replaces the 4 m derivation", 0.001)
	depths = _skirt_depths(coarse)
	t.check(depths.size() > 0, "the wall is still there")
	worst = 0.0
	for d in depths:
		worst = maxf(worst, absf(d - 0.1))
	t.check(worst < 0.001, "every quad is now 0.1 m deep (worst %.3f m)" % worst)
	t.check(derived > 0.1 * 20.0, "i.e. 40x shallower than the 4 m derivation")

# =================================================================================================
# X8-07 - custom_material x texture_layers / the plane contract
# =================================================================================================

## X8-07 - `custom_material` x `texture_layers` / the weight-plane contract.
##
## Binding: the documented plane uniforms are written only when the material is a `ShaderMaterial`
## (material_builder.gd:125-128); any other `Material` replaces the surface *and silently receives
## nothing*, so a `StandardMaterial3D` terrain has no claims/modulation at all.
## Broken shape: the auto material keeps being updated behind the custom one, or the uniforms stay
## unbound because the planes dictionary carries no revision (the documented `-1` trap).
func test_x8_07_custom_material_vs_texture_layers_and_the_plane_contract() -> void:
	var grass := _layer("grass")
	var gen := _gen(64, 64.0)
	_set_layers(gen, [grass])
	var custom := ShaderMaterial.new()
	custom.shader = load(SHADER_PATH)
	gen.custom_material = custom
	var field := make_field(6.0, Vector2(32, 32))
	var contribs: Array[TerrainySurfaceContribution] = [_contrib(_layer("rock"))]
	field.surface_contributions = contribs
	build(gen, [field])
	t.check(settle(gen), "settled")
	t.check(gen.current_material() == custom, "the custom material is the terrain material")
	var palette: Array = gen.get_palette()
	t.check(palette.size() >= 2, "the palette holds the declared layer and the contribution's (%d)" % palette.size())
	t.check_eq(int(custom.get_shader_parameter("terrainy_layer_count")), palette.size(),
		"terrainy_layer_count follows the palette")
	var planes: Dictionary = gen.get_weight_planes()
	t.check(planes.get("has_claims", false), "the contribution wrote a claim")
	t.check(int(planes.get("size", 0)) > 0, "there is a plane")
	var arr = custom.get_shader_parameter("terrainy_weight_planes")
	t.check(arr is Texture2DArray, "the weight planes reached the custom ShaderMaterial")
	if arr is Texture2DArray:
		t.check_eq((arr as Texture2DArray).get_layers(), palette.size(), "one slice per palette layer")
		t.check_eq((arr as Texture2DArray).get_width(), int(planes.get("size", 0)),
			"the array is the plane size")
	t.check(custom.get_shader_parameter("terrainy_modulation_planes") is Texture2DArray,
		"the modulation array is bound too (a constant when empty)")
	t.check_almost_eq(Vector2(custom.get_shader_parameter("terrainy_terrain_size")).x,
		gen.get_terrain_world_rect().size.x, "the plane rect is the terrain rect", 0.0001)

	# A non-ShaderMaterial replaces the surface and gets none of it - by contract, silently.
	var plain := StandardMaterial3D.new()
	gen.custom_material = plain
	gen.rebuild_now()
	t.check(settle(gen), "settled with the plain material")
	t.check(gen.current_material() == plain, "it is the terrain material now")
	var overrides := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if chunk.mesh_instance.material_override == plain:
			overrides += 1
	t.check_eq(overrides, gen.get_chunk_manager().chunks.size(),
		"every chunk draws with it")
	t.check(gen.current_material().get_class() == "StandardMaterial3D",
		"and the plane contract does not apply to it: the claims are computed but never fed (documented)")

# =================================================================================================
# X8-17 - skirts x cast_shadows x a neighbour's LOD level change
# =================================================================================================

## X8-17 (card bullet 3) - `seam_skirts` / `seam_skirt_depth` x `cast_shadows` x a real LOD switch.
##
## Binding: a level change on one chunk moves the *neighbour's* skirt mask too (LodController pass 2,
## lod_controller.gd:142-156), so the fine side is re-meshed even though its own level did not change;
## `cast_shadows` is applied on the same commit, so a re-mesh for a seam must keep the shadow setting
## and a shadow change must keep the seam seal.
## Broken shape: only the coarse chunk gets a wall (the crack is sealed from one side, the fine
## chunk's border still shows it), or the shadow-driven re-mesh drops the wall surface.
func test_x8_17_skirts_vs_cast_shadows_under_a_neighbour_level_change() -> void:
	var gen := _gen(256, 256.0, func(g: TerrainGenerator) -> void:
		g.enable_lod = true
		g.lod_auto = false
		g.lod_distances = PackedFloat32Array([100.0, 200.0, 300.0])
		g.lod_hysteresis = 0.1
		g.lod_cooldown_ms = 0
		g.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	build(gen, [make_field(10.0, Vector2(256, 256))])
	t.check(settle(gen), "settled")
	var chunks = gen.get_chunk_manager()
	t.check(chunks.chunks.size() >= 64, "8x8 chunk fixture (%d)" % chunks.chunks.size())
	var fine = chunks.chunks[Vector2i(5, 2)]
	var coarse = chunks.chunks[Vector2i(6, 2)]
	# A camera 60 m away: chunk (6,2) coarsens, its neighbour (5,2) stays fine. Re-arming the LOD
	# clock is the documented way to evaluate a parked camera.
	_camera(Vector3(-60.0, 50.0, -60.0))
	applier_of(gen).lod.invalidate()
	var revision_before: int = fine.edit_revision
	applier_of(gen).update_lod(1000)
	t.check_eq(int(fine.lod_level), 0, "the near chunk stays at level 0")
	t.check(int(coarse.lod_level) > 0, "the farther neighbour coarsened (level %d)" % coarse.lod_level)
	t.check_eq(fine.skirt_edges & LodController.Edge.EAST, LodController.Edge.EAST,
		"the fine chunk's east skirt mask moved with the neighbour")
	t.check(fine.edit_revision > revision_before, "and it was re-meshed for the mask (%d > %d)" % [
		fine.edit_revision, revision_before])
	t.check_eq(fine.mesh_instance.mesh.get_surface_count(), 2, "the fine side carries a wall")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2, "and so does the coarse side")
	var fine_skirt := _mesh_verts(fine.mesh_instance, 1)
	var coarse_skirt := _mesh_verts(coarse.mesh_instance, 1)
	t.check(fine_skirt.size() > 0 and coarse_skirt.size() > 0, "both walls have vertices")
	var fine_depth: float = applier_of(gen).lod.skirt_depth(applier_of(gen).lod.step_for(fine))
	var coarse_depth: float = applier_of(gen).lod.skirt_depth(applier_of(gen).lod.step_for(coarse))
	t.check(_max_y(fine_skirt) - _min_y(fine_skirt) >= fine_depth - 0.01,
		"the fine wall is as deep as its own step derives (%.2f m)" % fine_depth)
	t.check(_max_y(coarse_skirt) - _min_y(coarse_skirt) >= coarse_depth - 0.01,
		"the coarse wall too (%.2f m)" % coarse_depth)
	t.check_eq(int(fine.mesh_instance.cast_shadow), int(GeometryInstance3D.SHADOW_CASTING_SETTING_OFF),
		"the re-mesh kept the shadow setting")
	# A shadow change re-meshes every chunk; the walls are not a cast_shadows product.
	gen.cast_shadows = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	gen.rebuild_now()
	t.check(settle(gen), "settled after the shadow change")
	t.check_eq(fine.mesh_instance.mesh.get_surface_count(), 2, "the fine wall survived the re-mesh")
	t.check_eq(coarse.mesh_instance.mesh.get_surface_count(), 2, "so did the coarse one")
	t.check_eq(int(fine.mesh_instance.cast_shadow), int(GeometryInstance3D.SHADOW_CASTING_SETTING_ON),
		"and the shadow setting is applied")

# =================================================================================================
# X8-18 - chunk_size x terrain_resolution with a remainder chunk
# =================================================================================================

## X8-18 (card bullet 4) - `chunk_size` x `terrain_resolution` when the resolution is NOT a multiple
## of the chunk size (70 cells / 32 = 2 full chunks + a 6-cell remainder) x seam matching.
##
## Binding: chunk (i,j) covers samples `[i*32, min((i+1)*32, 70)]` inclusive, so neighbours share their
## border samples, the last chunk is a partial one, and its mesh/collider must cover only its own rect.
## Broken shape: a rounded-up chunk count leaves an empty chunk, the remainder chunk's mesh uses the
## full chunk size (vertices past the terrain edge, a border that does not line up with its
## neighbour), or the shared border samples disagree in height.
func test_x8_18_chunk_size_vs_a_remainder_chunk_and_seam_matching() -> void:
	var gen := _gen(70, 70.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32)
	build(gen, [_relief_field(8.0, Vector2(70, 70))])
	t.check(settle(gen), "settled")
	var chunks = gen.get_chunk_manager()
	t.check_eq(chunks.chunks.size(), 9, "3x3 chunks for 70 cells at 32 per chunk")
	t.check_eq(chunks.chunk_cells, 32, "the chunk size is honoured")
	var rem = chunks.chunks[Vector2i(2, 2)]
	t.check_eq(rem.sample_rect, Rect2i(64, 64, 7, 7), "the remainder chunk covers 6 cells (7 samples)")
	var rem_verts := _mesh_verts(rem.mesh_instance, 0)
	t.check_eq(rem_verts.size(), 7 * 7, "and its mesh has exactly those samples")
	var full = chunks.chunks[Vector2i(0, 0)]
	t.check_eq(_mesh_verts(full.mesh_instance, 0).size(), 33 * 33, "a full chunk has 33 samples per side")
	# No vertex outside the terrain rect.
	var worst_out := 0.0
	for v in rem_verts:
		var p: Vector3 = rem.root.position + v
		worst_out = maxf(worst_out, maxf(absf(p.x), absf(p.z)) - 35.0)
	t.check(worst_out <= 0.001, "the remainder mesh stays inside the 70 m terrain (%.3f m)" % worst_out)

	# Shared border samples: neighbours agree exactly (both read the same composed map).
	var by_world := _heights_by_world(gen)
	var shared := 0
	var worst := 0.0
	for key in by_world:
		var values: Array = by_world[key]
		if values.size() < 2:
			continue
		shared += 1
		for i in range(1, values.size()):
			worst = maxf(worst, absf(float(values[0]) - float(values[i])))
	t.check(shared > 0, "chunks share border samples (%d positions)" % shared)
	t.check(worst < 0.0001, "and agree on their height (max %.6f m)" % worst)
	# The remainder's collider covers its own rect at the composed resolution.
	var shape = rem.collision_shape.shape
	t.check(shape is HeightMapShape3D, "the remainder chunk has a heightfield collider")
	if shape is HeightMapShape3D:
		t.check_eq((shape as HeightMapShape3D).map_width, 7, "7 samples wide")
		t.check_eq((shape as HeightMapShape3D).map_depth, 7, "7 samples deep")
		t.check_almost_eq(rem.collision_shape.scale.x, rem.world_bounds.size.x / 6.0,
			"scaled to its own 6 m extent", 0.0001)

# =================================================================================================
# X8-19 - remainder chunk x the LOD step fit x the shared-border skirt
# =================================================================================================

## X8-19 (card bullet 4, the seam) - a remainder chunk at a coarser LOD level x the step fit.
##
## Binding: `step_for()` halves the step per level and then *fits it down until it divides the chunk's
## cell count* (lod_controller.gd:298-311). A 6-cell remainder cannot take step 4, so level 2 fits to
## 3 while the 32-cell neighbour takes 4 - two different sample counts on the shared border, which is
## exactly what the skirt has to hide.
## Broken shape: the remainder keeps step 4 (its mesh drifts off the fine grid, the border vertices no
## longer sit on the neighbour's samples and no wall lines up), or a level change skips the
## remainder chunk because its cell count is not a power of two.
func test_x8_19_remainder_chunk_mesh_step_and_shared_border_skirt() -> void:
	var gen := _gen(70, 70.0, func(g: TerrainGenerator) -> void:
		g.chunk_size = 32
		g.seam_skirts = true)
	build(gen, [_relief_field(8.0, Vector2(70, 70))])
	t.check(settle(gen), "settled")
	var chunks = gen.get_chunk_manager()
	var rem = chunks.chunks[Vector2i(2, 2)]
	var neighbour = chunks.chunks[Vector2i(1, 2)]
	# The step fit: 6 cells cannot take 4, but can take 3; 32 cells take 4.
	t.check_eq(applier_of(gen).mesh_step(rem, 0), 1, "the 6-cell remainder at level 0 uses step 1")
	t.check_eq(applier_of(gen).mesh_step(rem, 1), 2, "level 1: step 2 divides 6")
	t.check_eq(applier_of(gen).mesh_step(rem, 2), 3, "level 2: step 4 does not divide 6, fitted down to 3")
	# The neighbour (1,2) is only 32x6 cells: it is a remainder chunk in z, so the step has to divide
	# BOTH axes and level 2 fits down to 2 instead of 4.
	t.check_eq(rem.sample_rect, Rect2i(64, 64, 7, 7), "the corner chunk is a 6x6-cell remainder")
	t.check_eq(neighbour.sample_rect, Rect2i(32, 64, 33, 7), "so is its south neighbour in z")
	t.check_eq(applier_of(gen).mesh_step(neighbour, 2), 2, "32 x 6 cells: step 4 does not divide 6, fitted to 2")
	t.check_eq(applier_of(gen).mesh_dims(rem, 3), Vector2i(3, 3), "the fitted remainder mesh is 3x3 samples")
	t.check_eq(applier_of(gen).mesh_dims(neighbour, 2), Vector2i(17, 4), "the neighbour's is 17x4")

	# Force both to level 2 and rebuild: two different sample counts on the shared border.
	rem.lod_level = 2
	neighbour.lod_level = 2
	chunks.mark_dirty(rem)
	chunks.mark_dirty(neighbour)
	gen.rebuild_now()
	t.check(settle(gen), "settled after forcing level 2 on both")
	var rem_verts := _mesh_verts(rem.mesh_instance, 0)
	var nb_verts := _mesh_verts(neighbour.mesh_instance, 0)
	t.check_eq(rem_verts.size(), 3 * 3, "the remainder built at its fitted 3x3 grid")
	t.check_eq(nb_verts.size(), 17 * 4, "the neighbour built at its fitted 17x4 grid")
	t.check_eq(rem.mesh_instance.mesh.get_surface_count(), 2, "the remainder carries a seam wall")
	t.check_eq(neighbour.mesh_instance.mesh.get_surface_count(), 2, "the neighbour carries one too")
	var rem_skirt := _mesh_verts(rem.mesh_instance, 1)
	var nb_skirt := _mesh_verts(neighbour.mesh_instance, 1)
	t.check(rem_skirt.size() > 0 and nb_skirt.size() > 0, "both walls have vertices")
	# The shared border is generator-local x = -35 + 64 = 29; both walls must touch it.
	var rem_touch := 0
	for v in rem_skirt:
		if absf((rem.root.position + v).x - 29.0) < 0.001:
			rem_touch += 1
	var nb_touch := 0
	for v in nb_skirt:
		if absf((neighbour.root.position + v).x - 29.0) < 0.001:
			nb_touch += 1
	t.check(rem_touch > 0, "the remainder's wall sits on the shared border (%d vertices)" % rem_touch)
	t.check(nb_touch > 0, "and so does the neighbour's (%d vertices)" % nb_touch)
	# The border is sampled at 3 vs 17 points along x (and 3 vs 4 along z) - the crack the two walls
	# hide - and each wall is as deep as its own step derives (both clamp to 6 m / 4 m at 1 m cells).
	var rem_depth: float = applier_of(gen).lod.skirt_depth(3)
	var nb_depth: float = applier_of(gen).lod.skirt_depth(2)
	t.check_almost_eq(rem_depth, 6.0, "2 x 1 m x step 3 clamps to 6 m", 0.001)
	t.check_almost_eq(nb_depth, 4.0, "2 x 1 m x step 2 is 4 m", 0.001)
	var rem_depths := _skirt_depths(rem)
	var nb_depths := _skirt_depths(neighbour)
	var rem_worst := 0.0
	for d in rem_depths:
		rem_worst = maxf(rem_worst, absf(d - rem_depth))
	var nb_worst := 0.0
	for d in nb_depths:
		nb_worst = maxf(nb_worst, absf(d - nb_depth))
	t.check(rem_worst < 0.01, "every remainder quad is 6 m deep (worst %.3f m)" % rem_worst)
	t.check(nb_worst < 0.01, "every neighbour quad is 4 m deep (worst %.3f m)" % nb_worst)

# =================================================================================================
# X8-24 - binding caps: every size member binds on a <= 256 cell terrain
# =================================================================================================

## X8-24 (binding cap) - the cap row: each size member made to BIND on one 256-cell terrain.
##
## Binding (one fixture, every cap at once): 256 cells / 256 m at `chunk_size = 24` (256 = 10 x 24 + 16:
## the resolution does not divide the terrain), `texture_array_size = 256` (below the 257 samples) and
## `seam_skirt_depth = 0.1` against a derived 2-6 m wall.
## Broken shape: any of these values silently equals the other side of its pair (the cap does not
## bind), or the remainder chunk and the skirt depth are the only two that bind - the classic
## "every property passed on its own, the pair was never exercised" of this sweep.
func test_x8_24_binding_caps_sizes_bind_on_a_small_terrain() -> void:
	var grass := _layer("grass")
	var gen := make_generator(256, 256.0, func(g: TerrainGenerator) -> void:
		g.use_multithreading = false
		g.navigation_enabled = false
		g.enable_lod = false
		g.chunk_size = 24
		g.texture_array_size = 256
		g.paint_layer_grid = 128
		g.seam_skirt_depth = 0.1)
	_set_layers(gen, [grass])
	var paint := _paint_layer(gen, 0)
	build(gen, [_field_for_caps()])
	t.check(settle(gen), "settled")
	var chunks = gen.get_chunk_manager()
	# 1. chunk_size 24 does not divide 256 cells.
	t.check_eq(chunks.chunks.size(), 121, "11x11 chunks for 256 cells at 24 per chunk")
	t.check_eq(chunks.chunk_cells, 24, "chunk_size 24 is honoured")
	var remainder = chunks.chunks[Vector2i(10, 0)]
	t.check_eq(remainder.sample_rect, Rect2i(240, 0, 17, 25),
		"the last chunk column is the 16-cell remainder (17 samples)")
	# 2. The claim plane is capped by the array size, one pixel below the map.
	_stroke(gen, paint, 0.0, 0.0, 16.0)
	gen.rebuild_now()
	t.check(settle(gen), "settled after the stroke")
	t.check_eq(int(gen.get_weight_planes().get("size", -1)), 256, "planes at min(256, 257) = 256")
	# 3. The explicit skirt depth beats the derived one (2 x 1 m x step, clamped to >= 1 m).
	var derived: float = clampf(gen.get_grid().cell * 2.0, 1.0, 6.0)
	t.check_almost_eq(derived, 2.0, "the derivation at step 1 would be 2 m")
	t.check_almost_eq(applier_of(gen).lod.skirt_depth(1), 0.1, "the explicit 0.1 replaces it", 0.001)
	t.check_eq(_mesh_count(gen), chunks.chunks.size(), "every chunk has a mesh now")
	# Force the neighbour of the remainder chunk to a coarser level and rebuild.
	var nb = chunks.chunks[Vector2i(9, 0)]
	nb.lod_level = 1
	chunks.mark_dirty(nb)
	chunks.mark_dirty(remainder)
	gen.rebuild_now()
	t.check(settle(gen), "settled after the LOD change")
	t.check_eq(remainder.mesh_instance.mesh.get_surface_count(), 2,
		"the 16-cell remainder chunk carries the seam wall against its coarser neighbour")
	var depths := _skirt_depths(remainder)
	t.check(depths.size() > 0, "with quads")
	var worst := 0.0
	for d in depths:
		worst = maxf(worst, absf(d - 0.1))
	t.check(worst < 0.001, "every quad is the explicit 0.1 m deep (worst %.3f m)" % worst)
	t.check(derived > 0.1 * 10.0, "far shallower than the 2 m derivation")

## A field that covers the whole 256 m cap fixture, with a little relief so the skirt has something
## to hang from.
func _field_for_caps() -> TerrainFieldNode:
	return _relief_field(8.0, Vector2(256, 256))
