@tool
extends RefCounted

## Builds the per-chunk MultiMeshInstance3D of every TerrainScatterNode (main thread).

const MAX_CANDIDATES_PER_CHUNK := 400000
const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")
const TerrainTypes = preload("res://addons/terrainy/gen/eval/terrain_types.gd")
const OwnerShapeMask = preload("res://addons/terrainy/gen/masks/mask_owner_shape.gd")

## Cumulative candidate count for the diagnostics report (see [method place]).
static var debug_candidates: int = 0
static var debug_mask_us: int = 0
static var debug_sample_us: int = 0
## Notes of the placement passes: what had to be thinned and what could not be placed at all, keyed by
## scatter instance id. `push_warning` cannot be captured in-process, and a chunk that is empty on
## purpose is indistinguishable from a placement bug unless the note says which one it was.
static var debug_notes: Dictionary = {}
## Chunks thinned since the last diagnostics report, and the sum of the factors applied.
static var debug_thinned_chunks: int = 0
static var debug_thinning_factor: int = 0

## The note the last placement of [param scatter] left, or an empty dictionary.
static func notes_for(scatter) -> Dictionary:
	var note = debug_notes.get(scatter.get_instance_id())
	return note if note is Dictionary else {}

## Deterministic placement of [param scatter] inside [param chunk]: chunk-local transforms.
static func place(generator: Node, scatter: Node, chunk, grid, final_map, holes) -> Array[Transform3D]:
	var out: Array[Transform3D] = []
	if scatter.density <= 0.0 or final_map == null:
		return out
	var spacing: float = scatter.spacing()
	var b: Rect2 = chunk.world_bounds
	# The chunk has to fit the candidate ceiling: scaling the spacing is a placement decision the author
	# can live with, an empty chunk is not - and the old branch emptied the chunk while its warning said
	# "clamped" (register IX15).
	var factor := fit_factor(b, spacing)
	if factor > 1:
		_note_thinned(scatter, b, spacing, factor)
		spacing *= float(factor)
	if candidate_count(b, spacing) > MAX_CANDIDATES_PER_CHUNK:
		_note_empty(scatter, b, spacing, factor)
		return out
	var cx0 := int(floor(b.position.x / spacing))
	var cz0 := int(floor(b.position.y / spacing))
	var cx1 := int(ceil(b.end.x / spacing))
	var cz1 := int(ceil(b.end.y / spacing))
	var mask_snaps: Array = []
	var ctx := {"grid": grid, "generator": generator, "generator_xform": generator.global_transform,
		"owner_xform": scatter.global_transform, "owner_node": scatter}
	for m in scatter.masks:
		if m:
			mask_snaps.append(m.make_snapshot(ctx))
	# `space` decides what the node reads against, and for a scatter node the only sensible reading is
	# spatial: LOCAL = the feature that owns it, GROUP = the enclosing group's footprint, GLOBAL = the
	# whole terrain. It used to be inert here - `PlanBuilder` drops SCATTER units before reading it -
	# so a scatter node parented to a shape placed everywhere, whatever its `space` said.
	var scope = _space_scope(scatter, generator)
	if scope != null:
		mask_snaps.append(scope)
	var gy: float = generator.global_position.y
	var center := b.get_center()
	var seed_base := int(hash([generator.noise_seed, scatter.noise_seed]))
	var rng := RandomNumberGenerator.new()
	var inv2c: float = 1.0 / (2.0 * grid.cell)
	var far: Vector2 = grid.origin + Vector2(grid.size, grid.size)
	var last_x := b.end.x >= far.x - 0.0001
	var last_z := b.end.y >= far.y - 0.0001
	for cz in range(cz0, cz1):
		for cx in range(cx0, cx1):
			debug_candidates += 1
			rng.seed = hash([seed_base, cx, cz])
			var wx := (cx + rng.randf()) * spacing
			var wz := (cz + rng.randf()) * spacing
			var keep_roll := rng.randf()
			var yaw := rng.randf() * TAU
			var scale := lerpf(scatter.scale_min, scatter.scale_max, rng.randf())
			# Half-open ownership so neighbouring chunks never place the same candidate twice
			# (the last chunk row/column also owns the terrain's far edge).
			if wx < b.position.x or wz < b.position.y:
				continue
			if wx >= b.end.x and not (last_x and wx <= b.end.x):
				continue
			if wz >= b.end.y and not (last_z and wz <= b.end.y):
				continue
			var g: Vector2 = grid.sample_of(Vector2(wx, wz))
			if g.x < 0.0 or g.y < 0.0 or g.x > grid.samples - 1 or g.y > grid.samples - 1:
				continue
			if holes != null and holes.sample_bilinear(g.x, g.y) >= 0.5:
				continue
			var t_s := Time.get_ticks_usec()
			var h: float = final_map.sample_bilinear(g.x, g.y)
			var world_h := h + gy
			if world_h < scatter.elevation_min or world_h > scatter.elevation_max:
				continue
			var dx: float = (final_map.sample_bilinear(g.x + 1.0, g.y) - final_map.sample_bilinear(g.x - 1.0, g.y)) * inv2c
			var dz: float = (final_map.sample_bilinear(g.x, g.y + 1.0) - final_map.sample_bilinear(g.x, g.y - 1.0)) * inv2c
			debug_sample_us += Time.get_ticks_usec() - t_s
			var slope := rad_to_deg(atan(sqrt(dx * dx + dz * dz)))
			if slope < scatter.slope_min or slope > scatter.slope_max:
				continue
			var keep := 1.0
			var t_m := Time.get_ticks_usec()
			for snap in mask_snaps:
				keep *= snap.value_at(wx, wz, h, slope)
				if keep <= 0.0:
					break
			debug_mask_us += Time.get_ticks_usec() - t_m
			if keep_roll >= keep:
				continue
			var basis := Basis(Vector3.UP, yaw if scatter.random_yaw else 0.0)
			if scatter.align_to_normal > 0.0:
				var n := Vector3(-dx, 1.0, -dz).normalized()
				var tilt := Quaternion(Vector3.UP, Vector3.UP.slerp(n, scatter.align_to_normal).normalized())
				basis = Basis(tilt) * basis
			basis = basis.scaled(Vector3.ONE * scale)
			out.append(Transform3D(basis, Vector3(wx - center.x, h + scatter.height_offset, wz - center.y)))
			if out.size() >= scatter.max_instances_per_chunk:
				return out
	return out

## Placement scope implied by the node's `placement_scope`, or null for "no scope".
##
## [code]LOCAL[/code] is the nearest field/group ancestor's *domain footprint* - the same rule modifiers
## use for their owner unit, so "child of a field, local space" means the same thing for every domain
## kind: a region, the band around a corridor's route, the terrain rect for a whole-terrain field.
## [code]GROUP[/code] falls back to the enclosing group's influence rectangle.
##
## A node that asks for a scope it cannot get is told once instead of being placed over everything:
## with no owner, the terrain is the only domain left (a useless scope, but a scope); an owner with no
## footprint to give - a corridor without a route, a group of only scatter nodes - places nothing. Null
## is returned for [code]GLOBAL[/code] only, which is "the whole terrain, on purpose" (register IX04).
static func _space_scope(scatter, generator = null):
	var space: int = int(scatter.get("placement_scope"))
	# Legacy scenes wrote the inherited `space` (which used to be inert here). An explicit
	# `space = GLOBAL` meant "no scope", so keep honouring it instead of silently confining a scene
	# that asked for the whole terrain.
	if space == TerrainTypes.Space.LOCAL and int(scatter.get("space")) == TerrainTypes.Space.GLOBAL:
		space = TerrainTypes.Space.GLOBAL
	if space == TerrainTypes.Space.GLOBAL:
		return null
	var context := {
		"grid": generator.get_grid() if generator != null else null,
		"generator_xform": generator.global_transform if generator != null else Transform3D.IDENTITY,
		"generator": generator,
	}
	var owner: Node = _space_owner(scatter, space)
	if owner == null:
		_warn_scope(scatter, space, "no field or group owns it, so the whole terrain is the only domain left")
		return OwnerShapeMask.terrain_snapshot(context)
	var snap
	if space == TerrainTypes.Space.LOCAL:
		# Hard edge on purpose: `space` is a scope, not a density gradient. A shape's own falloff curve
		# is a field parameter (it shapes the height, and reusing it here made the demo's dunes place
		# nothing at all). The corridor's own *width* defines its band; its curve reaches placement
		# through `TerrainMaskOwnerShape`, which is where a density gradient belongs.
		snap = OwnerShapeMask.footprint_snapshot(owner, context, false)
	else:
		snap = _group_scope(owner)
	if snap == null:
		_warn_scope(scatter, space, ("'%s' has no footprint to give (a corridor without a Path3D route,"
			+ " or a group with nothing but scatter nodes in it), so nothing is placed") % owner.name)
		return _empty_scope()
	return snap

## The enclosing group's influence rectangle: a group has no domain kind, its footprint is the union of
## what its children composed.
static func _group_scope(owner):
	var rect: Rect2 = owner.get_influence_bounds()
	if rect.size.x <= 0.0 or rect.size.y <= 0.0:
		return null
	var snap := MaskSnapshot.new()
	snap.kind = MaskSnapshot.Kind.REGION
	snap.shape = TerrainTypes.RegionShape.RECTANGLE
	snap.half = rect.size * 0.5
	snap.bounds = rect
	snap.falloff_lut = PackedFloat32Array()
	# `value_at` works in world XZ around the shape's own transform, so the snapshot is expressed as a
	# rectangle centred on the group's footprint rather than through a node transform.
	var c: Vector2 = rect.get_center()
	snap.inv_xform = Transform3D(Basis.IDENTITY, Vector3(-c.x, 0.0, -c.y))
	return snap

## A scope that keeps nothing. Used when the node asked for a footprint its owner cannot give: placing
## nothing is the honest answer, and it is announced once (see [method _warn_scope]).
static func _empty_scope():
	var snap := MaskSnapshot.new()
	snap.kind = MaskSnapshot.Kind.REGION
	snap.shape = TerrainTypes.RegionShape.RECTANGLE
	snap.half = Vector2.ZERO
	snap.bounds = Rect2()
	snap.falloff_lut = PackedFloat32Array()
	snap.strength = 0.0
	return snap

## One warning per (node, reason). [method place] runs once per chunk, and the same unresolvable scope
## would otherwise print the same line for every chunk of the rebuild.
static var _scope_warned: Dictionary = {}

static func _warn_scope(scatter, space: int, reason: String) -> void:
	var key := "%d:%s" % [scatter.get_instance_id(), reason]
	if _scope_warned.has(key):
		return
	_scope_warned[key] = true
	var scope_name := "LOCAL" if space == TerrainTypes.Space.LOCAL else "GROUP"
	push_warning("[terrainy] '%s': placement_scope %s, but %s. Set placement_scope = GLOBAL to place over the whole terrain." % [
		scatter.name, scope_name, reason])

## Candidate cells the placement pass would visit in [param b] at [param spacing] - the number the
## ceiling is about, computed from the same floor/ceil bounds the loop uses.
static func candidate_count(b: Rect2, spacing: float) -> int:
	if spacing <= 0.0:
		return 0
	var cx0 := int(floor(b.position.x / spacing))
	var cz0 := int(floor(b.position.y / spacing))
	var cx1 := int(ceil(b.end.x / spacing))
	var cz1 := int(ceil(b.end.y / spacing))
	return maxi(cx1 - cx0, 0) * maxi(cz1 - cz0, 0)

## Largest spacing factor the builder applies to fit one chunk under the candidate ceiling. Beyond it
## the density is not a placement request but a data error (4 096x the ceiling), and the chunk is left
## empty with a note that says so instead of a spacing nobody asked for.
const MAX_THINNING_FACTOR := 64

## Smallest integer factor that brings [param b] at [param spacing] under the candidate ceiling, or 1
## when it already fits. Integer on purpose: the placement lattice stays world-aligned and the result
## is a function of (seed, factor) alone, so a chunk that has to be thinned is still reproduced exactly.
static func fit_factor(b: Rect2, spacing: float) -> int:
	var candidates := candidate_count(b, spacing)
	if candidates <= MAX_CANDIDATES_PER_CHUNK or spacing <= 0.0:
		return 1
	var factor := maxi(int(ceil(sqrt(float(candidates) / float(MAX_CANDIDATES_PER_CHUNK)))), 2)
	# The ceil on both ends of the rect adds a row and a column, so the estimate can still land over the
	# ceiling; grow until it fits, and stop at the cap - the caller then reports "nothing placed".
	while factor < MAX_THINNING_FACTOR and candidate_count(b, spacing * float(factor)) > MAX_CANDIDATES_PER_CHUNK:
		factor += 1
	return mini(factor, MAX_THINNING_FACTOR)

## Record (and announce once per applied factor) that a chunk's spacing had to be scaled to fit.
static func _note_thinned(scatter, b: Rect2, spacing: float, factor: int) -> void:
	var thinned := spacing * float(factor)
	var requested := candidate_count(b, spacing)
	var kept := candidate_count(b, thinned)
	var message := ("[terrainy] '%s': %d candidates for one chunk are above the ceiling of %d; the spacing"
		+ " was scaled by %d (%.2f m -> %.2f m), so %d candidates are placed") % [
			scatter.name, requested, MAX_CANDIDATES_PER_CHUNK, factor, spacing, thinned, kept]
	debug_thinned_chunks += 1
	debug_thinning_factor += factor
	_record_note(scatter, {
		"kind": "thinned", "factor": factor, "requested": requested, "candidates": kept,
		"spacing": thinned, "message": message,
	})

## Record that the chunk could not be placed at all, and say why.
static func _note_empty(scatter, b: Rect2, spacing: float, factor: int) -> void:
	var requested := candidate_count(b, spacing)
	var message := ("[terrainy] '%s': nothing placed - %d candidates for one chunk stay above the ceiling"
		+ " of %d with the spacing scaled by %d (%.2f m). Lower the density or raise the chunk size.") % [
			scatter.name, requested, MAX_CANDIDATES_PER_CHUNK, factor, spacing]
	_record_note(scatter, {
		"kind": "empty", "factor": factor, "requested": requested, "candidates": 0,
		"spacing": spacing, "message": message,
	})

static func _record_note(scatter, note: Dictionary) -> void:
	var key: int = scatter.get_instance_id()
	var last = debug_notes.get(key)
	debug_notes[key] = note
	# One warning per (node, outcome): `place` runs per chunk, and the message is about the node's
	# density, not about the chunk it happened to be measured on.
	if last is Dictionary and String(last.get("kind", "")) == String(note["kind"]) \
			and int(last.get("factor", 0)) == int(note["factor"]):
		return
	push_warning(String(note["message"]))

## Forget every note - tests and tools that read them per step start from a known state.
static func clear_notes() -> void:
	debug_notes.clear()
	debug_thinned_chunks = 0
	debug_thinning_factor = 0


static func _space_owner(scatter, space: int):
	if space == TerrainTypes.Space.GROUP:
		# GROUP means the enclosing group's footprint, so a group above a field has to win: the old
		# single walk returned the first TerrainFieldNode it met, which confined a scatter inside a
		# field of a group to that field (0 instances reached its sibling) although the docs promise
		# the group.
		var walk: Node = scatter.get_parent()
		while walk != null and not (walk is TerrainGenerator):
			if walk is TerrainFieldGroup:
				return walk
			walk = walk.get_parent()
	var node: Node = scatter.get_parent()
	while node != null and not (node is TerrainGenerator):
		if node is TerrainFieldNode or node is TerrainFieldGroup:
			return node
		node = node.get_parent()
	return null

## Refresh the scatter instances of one chunk. [param only_id] >= 0 refreshes that scatter
## node only (removing its instances when it is not in [param scatters] any more).
static func refresh_chunk(generator: Node, chunk, scatters: Array, grid, final_map, holes, only_id: int = -1) -> void:
	var wanted := {}
	for s in scatters:
		wanted[s.get_instance_id()] = s
	for id in chunk.scatter.keys():
		if (only_id < 0 and not wanted.has(id)) or (only_id >= 0 and id == only_id and not wanted.has(id)):
			var old: Node = chunk.scatter[id]
			if is_instance_valid(old):
				old.queue_free()
			chunk.scatter.erase(id)
			chunk.scatter_transforms.erase(id)
	for id in wanted:
		if only_id >= 0 and id != only_id:
			continue
		var scatter = wanted[id]
		var t_place := Time.get_ticks_usec()
		var transforms := place(generator, scatter, chunk, grid, final_map, holes)
		var place_us := Time.get_ticks_usec() - t_place
		var mmi: MultiMeshInstance3D = chunk.scatter.get(id)
		if transforms.is_empty() or scatter.mesh == null:
			if mmi and is_instance_valid(mmi):
				mmi.queue_free()
			chunk.scatter.erase(id)
			chunk.scatter_transforms.erase(id)
			continue
		chunk.scatter_transforms[id] = transforms
		var mmi_was_null: bool = mmi == null or not is_instance_valid(mmi)
		if mmi == null or not is_instance_valid(mmi):
			mmi = MultiMeshInstance3D.new()
			mmi.name = "Scatter_%d" % id
			chunk.root.add_child(mmi, false, Node.INTERNAL_MODE_BACK)
			chunk.scatter[id] = mmi
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = scatter.mesh
		mm.instance_count = transforms.size()
		for i in transforms.size():
			mm.set_instance_transform(i, transforms[i])
		var t_apply := Time.get_ticks_usec()
		mmi.multimesh = mm
		mmi.material_override = scatter.material_override
		mmi.cast_shadow = scatter.cast_shadows
		if generator.has_method("note_scatter_cost"):
			generator.note_scatter_cost(place_us, Time.get_ticks_usec() - t_apply, transforms.size(),
				mmi_was_null)

## Every instance transform of a scatter node in generator-local space (tests, bake).
static func collect(generator: Node, scatter: Node) -> Array[Transform3D]:
	var out: Array[Transform3D] = []
	var chunks = generator.get_chunk_manager()
	if chunks == null:
		return out
	for chunk in chunks.chunks.values():
		for xf in chunk.scatter_transforms.get(scatter.get_instance_id(), []):
			out.append(chunk.root.transform * xf)
	return out
