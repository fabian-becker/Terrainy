extends "res://addons/terrainy/tests/framework/test_case.gd"

## X2 — interaction sweep: groups x children (spaces, nesting, double-blend).
##
## Scope: D:/Repos/Terrainy-audit/interactions/scope/x2.md (rows X2-01..X2-14) plus the rows the card
## body names on top of it (three spaces in one group, nesting depth 2/3 and the nearest-feature
## rule, group blend x child blend, child mask x group strength, holes/scatter-only groups,
## re-parenting mid-session, modifier child of a group vs of a field, and the cap members).
##
## Every case puts BOTH members in the same scene and asserts an OBSERVABLE effect: a composed
## height read from the final map at a grid SAMPLE (`get_final_map().get_at()`, never
## `get_height_at()`, which is bilinear and would smear a one-sample footprint over three), the
## `Rect2i` a group actually composed into (`Composer.unit_weights`), the weight the composer
## blended a unit with, the plan's unit count / structure, or a stage-6 claim texel. None of these
## pairs fails loudly, so assign-and-read-back assertions would pin nothing.
##
## The fixture is always `make_generator()` (64 cells over 64 m = 1 m cells, origin -32,-32) unless
## a case says otherwise, i.e. 65 samples per side and never more than 256 cells. Child positions
## are transform-relative: every nested node here sits at LOCAL zero unless the case moves it, and
## every probe point is given in generator-local world XZ.
##
## The group's composition rule this file pins (composer.gd:255-276 and :154-157):
##   gmap      = children blended in tree order into a composite that starts at 0
##   coverage  = max(coverage, min(child_weight, 1))  -- a MAX, never a sum
##   target   +=/-= gmap * coverage * group.strength  (delta groups) or is REPLACEd by it

const PlanBuilder = preload("res://addons/terrainy/gen/eval/plan_builder.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")

# --- fixtures ------------------------------------------------------------------------------------

## RECTANGLE region field with a HARD domain edge (`domain_falloff = null`): its weight is exactly
## `strength` inside the footprint and 0 outside, so nothing below depends on the shape of the
## default 0.3-edge curve. Normalized domain coordinate: e = 1 - max(|x|, |z|) / (size / 2).
func _hard_field(height: float, size: float, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.REGION
	f.region_shape = TerrainTypes.RegionShape.RECTANGLE
	f.region_size = Vector2(size, size)
	f.domain_falloff = null
	f.profile_height = height
	f.position = pos
	return f

## Linear falloff, 0 at the domain edge -> 1 at the centre: the weight is `e` exactly, so a
## composed height can be written down as a function of the distance from the centre.
func _linear_falloff() -> Curve:
	var c := Curve.new()
	c.add_point(Vector2(0.0, 0.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	c.add_point(Vector2(1.0, 1.0), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	return c

## Same box as `_hard_field`, but with the linear falloff above (weight = e).
func _soft_field(height: float, size: float, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := _hard_field(height, size, pos)
	f.domain_falloff = _linear_falloff()
	return f

func _whole(height: float, mode: int = TerrainTypes.BlendMode.ADD) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	f.blend_mode = mode
	return f

## Hard-edged RECTANGLE mask (no falloff), centred on [param offset] in the owner's frame.
func _rect_mask(size: Vector2, offset: Vector2 = Vector2.ZERO) -> TerrainMaskRegion:
	var m := TerrainMaskRegion.new()
	m.shape = TerrainTypes.RegionShape.RECTANGLE
	m.size = size
	m.offset = offset
	m.falloff = null
	return m

func _clamp_mod(maximum: float) -> TerrainClampModifier:
	var c := TerrainClampModifier.new()
	c.use_min = false
	c.use_max = true
	c.max_height = maximum
	return c

## Absolute-height flatten: pulls the map to [param height] inside a hard-edged footprint.
func _flatten_mod(height: float, size: Vector2 = Vector2(20, 20)) -> TerrainFlattenModifier:
	var f := TerrainFlattenModifier.new()
	f.target_mode = TerrainFlattenModifier.TargetMode.ABSOLUTE
	f.target_height = height
	f.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	f.footprint_size = size
	f.falloff = null
	f.position = Vector3(0, height, 0)
	return f

# --- observation ---------------------------------------------------------------------------------

func _sample_of(gen: TerrainGenerator, x: float, z: float) -> Vector2i:
	var grid = gen.get_grid()
	return Vector2i(int(round((x - grid.origin.x) / grid.cell)), int(round((z - grid.origin.y) / grid.cell)))

## Composed (generator-local) height at the grid sample nearest a world XZ.
func _h(gen: TerrainGenerator, x: float, z: float) -> float:
	var p := _sample_of(gen, x, z)
	return gen.get_final_map().get_at(p.x, p.y)

## Plan + composer for the generator's CURRENT subtree: the plan is what a compose would use, the
## composer records the weight and the rect every unit was applied with. Deterministic.
func _recompose(gen: TerrainGenerator) -> Dictionary:
	var grid = gen.get_grid()
	var plan = PlanBuilder.build(gen, gen.composition_context(grid, [], []))
	var composer = Composer.new()
	composer.worker_threads = 1
	var out = composer.compose(plan, grid, gen.base_height)
	return {"plan": plan, "composer": composer, "map": out, "grid": grid}

## Plan unit of [param node], or null when the node is not a composition unit.
func _unit(r: Dictionary, node: Node):
	return r["plan"].find_unit(node.get_instance_id())

## Weight the composer blended [param node] with at a world XZ, or -1 when it recorded none. A unit
## that allocated no work (an empty / hole-only group) records an EMPTY map: nothing was blended
## anywhere in it, so every sample reads 0.
func _w(r: Dictionary, node: Node, x: float, z: float) -> float:
	var wmap = r["composer"].unit_weights.get(node.get_instance_id())
	if wmap == null:
		return -1.0
	if wmap.rect.size.x <= 0 or wmap.rect.size.y <= 0:
		return 0.0
	var grid = r["grid"]
	var p := Vector2i(int(round((x - grid.origin.x) / grid.cell)), int(round((z - grid.origin.y) / grid.cell)))
	return wmap.get_at(p.x, p.y, -1.0)

## Sample rect a unit was composed into.
func _rect_of(r: Dictionary, node: Node) -> Rect2i:
	var wmap = r["composer"].unit_weights.get(node.get_instance_id())
	return Rect2i() if wmap == null else wmap.rect

## The rect a world XZ rectangle must resolve to on this grid, derived by hand (rect_for_world's
## rule: floor/ceil of the sample coordinates, one sample of padding, clamped to the grid).
func _expected_rect(gen: TerrainGenerator, world: Rect2) -> Rect2i:
	var grid = gen.get_grid()
	var x0 := int(floor((world.position.x - grid.origin.x) / grid.cell)) - 1
	var y0 := int(floor((world.position.y - grid.origin.y) / grid.cell)) - 1
	var x1 := int(ceil((world.end.x - grid.origin.x) / grid.cell)) + 1
	var y1 := int(ceil((world.end.y - grid.origin.y) / grid.cell)) + 1
	return Rect2i(clampi(x0, 0, grid.samples - 1), clampi(y0, 0, grid.samples - 1),
		clampi(x1, 0, grid.samples - 1) - clampi(x0, 0, grid.samples - 1) + 1,
		clampi(y1, 0, grid.samples - 1) - clampi(y0, 0, grid.samples - 1) + 1)

## True when [param notes] holds an entry that contains [param needle]. The plan's `notes` carry the
## text of every `push_warning` the scan pushed, so a test can pin the diagnostic without a log.
func _noted(notes: PackedStringArray, needle: String) -> bool:
	for note in notes:
		if note.contains(needle):
			return true
	return false

## Stage-6 claim of palette layer [param index] at a grid sample. These fixtures build no TEXTURE
## paint layer, so the plane is `grid.samples` and plane pixel == grid sample.
func _claim(gen: TerrainGenerator, index: int, gx: int, gy: int) -> float:
	var planes := gen.get_weight_planes()
	var images: Array = planes.get("claims", [])
	if index >= images.size():
		return -1.0
	var img: Image = images[index]
	return img.get_pixel(clampi(gx, 0, img.get_width() - 1), clampi(gy, 0, img.get_height() - 1)).r

func _layer(label: String) -> TerrainyTextureLayer:
	var l := TerrainyTextureLayer.new()
	l.layer_name = label
	return l

func _contrib(layer: TerrainyTextureLayer) -> TerrainySurfaceContribution:
	var c := TerrainySurfaceContribution.new()
	c.texture_layer = layer
	c.mode = TerrainySurfaceContribution.Mode.REPLACE
	c.strength = 1.0
	return c

# =================================================================================================
# X2-01 .. X2-14 — the scope checklist
# =================================================================================================

## X2-01 — `TerrainFieldGroup.scope = INDEPENDENT` x the group's child `enabled`.
##
## Binding: `PlanBuilder._make_unit` returns null for an INDEPENDENT group BEFORE recursing
## (plan_builder.gd:68), so the whole subtree leaves the plan and the composite instead of the
## children's `enabled` flag ever being consulted — the flag and the tree are untouched.
## Broken shape: the group leaves the plan but its children are still visited and composed (the
## heights show up while `unit_count` says the card is excluded), or exclusion is implemented by
## disabling the children (they come back off), or the height is not the base height.
func test_x2_01_independent_group_leaves_the_plan_but_keeps_its_children() -> void:
	var group := TerrainFieldGroup.new()
	group.scope = TerrainTypes.Scope.INDEPENDENT
	var child := _hard_field(4.0, 20.0)
	group.add_child(child)
	var other := _hard_field(2.0, 10.0, Vector3(20, 0, 20))
	var gen := build(make_generator(), [group, other])
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "the excluded group composes nothing: the probe is at the base height")
	t.check_almost_eq(_h(gen, 20, 20), 2.0, "the CONTRIBUTE sibling still composes")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 1, "only the sibling is a unit — the group and its child are not")
	t.check_eq(r["plan"].structure.size(), 1, "and the structure signature lists only the sibling")
	t.check(child.enabled, "the child's own enabled flag was never touched")
	t.check(child.is_inside_tree(), "and the child is still in the tree (exclusion is a plan decision)")
	t.check_eq(r["composer"].unit_weights.size(), 1, "no weight was recorded for the excluded subtree")
	# Isolation is the documented exception: the group is then composed as a root-level unit.
	gen.preview_isolate_node = group
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "isolating the group composes it after all")
	var r2 := _recompose(gen)
	t.check_eq(r2["plan"].unit_count, 2, "isolated: group + child")
	gen.preview_isolate_node = null
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "clearing the isolate excludes it again")

## X2-02 — `scope = INDEPENDENT` x `preview_isolate_node` pointing at a DESCENDANT.
##
## Binding: isolation needs `isolate is TerrainComposableNode` and the generator to be its ancestor
## (plan_builder.gd:22). An isolate unit is forced to `space = GROUP` and only ITS OWN subtree is
## walked, so isolating a grandchild composes that grandchild alone — not the group it lives in.
## Broken shape: isolating a descendant falls back to the whole generator tree (every sibling of the
## isolate shows up in the heights), or it composes the ancestor group's composite instead of the
## descendant's own output.
func test_x2_02_isolating_a_descendant_composes_only_its_own_subtree() -> void:
	var group := TerrainFieldGroup.new()
	group.scope = TerrainTypes.Scope.INDEPENDENT
	var mid := TerrainFieldGroup.new()
	group.add_child(mid)
	var leaf := _hard_field(4.0, 20.0)
	mid.add_child(leaf)
	var sibling := _hard_field(6.0, 20.0)
	mid.add_child(sibling)
	var gen := build(make_generator(), [group])
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "off: the INDEPENDENT subtree is out of the composite")
	t.check_eq(_recompose(gen)["plan"].unit_count, 0, "off: no units at all")
	gen.preview_isolate_node = group
	gen.rebuild_now()
	var r_group := _recompose(gen)
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "isolate the group: its whole composite (4 + 6)")
	t.check_eq(r_group["plan"].unit_count, 4, "isolate the group: group, mid, leaf, sibling")
	gen.preview_isolate_node = mid
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "isolate the middle group: leaf + sibling, the same 10")
	t.check_eq(_recompose(gen)["plan"].unit_count, 3, "isolate the middle group: mid, leaf, sibling")
	gen.preview_isolate_node = leaf
	gen.rebuild_now()
	var r_leaf := _recompose(gen)
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "isolate the grandchild: only its own 4 m, its sibling is gone")
	t.check_eq(r_leaf["plan"].unit_count, 1, "isolate the grandchild: exactly one unit")
	t.check_eq(r_leaf["plan"].root.children[0].node_id, leaf.get_instance_id(), "and that unit is the leaf")
	t.check_eq(r_leaf["plan"].root.children[0].space, TerrainTypes.Space.GROUP,
		"the isolate unit is forced into the group space")

## X2-03 — `TerrainFieldGroup.strength` x child `TerrainFieldNode.strength`, with a soft falloff.
##
## Binding: a group composes its children ONE at a time, each with its own weight, so grouping a
## field changes neither its shape nor its volume: `profile * w * group_strength`, bit-identical to
## the same field outside a group. The group composite already carries the child's weight, so the
## blend into the terrain only asks WHERE the composite holds a value — its coverage is a presence
## mask (1 where a child acts, 0 elsewhere), never the weight a second time.
## Broken shape: the group blends ONE pre-weighted composite and weights it again by the children's
## coverage (`10 * w * min(w, 1) * group`), so a soft field loses half its height at the half-weight
## point and its volume shrinks inside any group.
func test_x2_03_group_strength_multiplies_a_coverage_that_saturates_at_one() -> void:
	# 40 m box at the origin: e = 1 - |x| / 20, so x = 0 / 10 / 15 are e = 1 / 0.5 / 0.25.
	for cfg in [[1.0, 1.0], [2.0, 1.0], [1.0, 2.0], [2.0, 2.0]]:
		var child := _soft_field(10.0, 40.0)
		child.strength = cfg[0]
		var group := TerrainFieldGroup.new()
		group.strength = cfg[1]
		group.add_child(child)
		var gen := build(make_generator(), [group])
		for probe in [Vector2(0, 0), Vector2(10, 0), Vector2(15, 0)]:
			var w: float = cfg[0] * (1.0 - absf(probe.x) / 20.0)  # the child's blend weight there
			var expected: float = 10.0 * w * float(cfg[1])
			t.check_almost_eq(_h(gen, probe.x, probe.y), expected,
				"child strength %.1f, group strength %.1f at x=%d: 10 * w %.3f * group (the weight lands once)" % [
					cfg[0], cfg[1], int(probe.x), w])
		var r := _recompose(gen)
		t.check_almost_eq(_w(r, group, 10, 0), 1.0,
			"child strength %.1f: the group's coverage is a PRESENCE mask (1 where a child acts), not the weight twice" % cfg[0])
	# Grouping is shape-neutral: the same field alone and in a group composes the same numbers.
	var solo := _soft_field(10.0, 40.0)
	var alone := build(make_generator(), [solo])
	t.check_almost_eq(_h(alone, 10, 0), 5.0, "outside a group the linear falloff is applied ONCE (10 * 0.5)")
	t.check_almost_eq(_h(alone, 15, 0), 2.5, "...and 10 * 0.25 at x = 15")
	var grouped := _soft_field(10.0, 40.0)
	var g2 := TerrainFieldGroup.new()
	g2.add_child(grouped)
	var in_group := build(make_generator(), [g2])
	t.check_almost_eq(_h(in_group, 0, 0), 10.0, "in a group the centre is unchanged (weight and coverage both 1)")
	t.check_almost_eq(_h(in_group, 10, 0), 5.0,
		"and x = 10 is the same 5 m as outside a group — no w^2 (got %.3f)" % _h(in_group, 10, 0))
	t.check_almost_eq(_h(in_group, 15, 0), 2.5,
		"and x = 15 is the same 2.5 m (got %.3f)" % _h(in_group, 15, 0))
	t.check(_h(in_group, 10, 0) == _h(alone, 10, 0) and _h(in_group, 15, 0) == _h(alone, 15, 0),
		"grouped and solo are BIT-identical at x = 10 and x = 15 (got %.6f / %.6f vs %.6f / %.6f)" % [
			_h(in_group, 10, 0), _h(in_group, 15, 0), _h(alone, 10, 0), _h(alone, 15, 0)])

## X2-04 — group `blend_mode = REPLACE` x child `blend_mode = ADD`.
##
## Binding: a REPLACE group is NOT a delta group (`TerrainTypes.is_delta_blend`), so its composite
## holds absolute levels: the child's ADD lands on an all-zero gmap and the group REPLACEs the
## terrain with `child_delta * coverage` wherever a child covered it — outside the coverage the
## incoming height survives untouched. An ADD child under a REPLACE group therefore stops being an
## addition to the terrain: on a 20 m base a 10 m child composes 10, not 30.
## Broken shape: the group blends its (zero-filled) composite everywhere in its rect, so a REPLACE
## group zeroes the whole footprint it can reach instead of only the children's coverage.
func test_x2_04_replace_group_turns_a_child_delta_into_an_absolute_level() -> void:
	var base := _whole(20.0)
	var group := TerrainFieldGroup.new()
	group.blend_mode = TerrainTypes.BlendMode.REPLACE
	var child := _hard_field(10.0, 20.0)
	group.add_child(child)
	var gen := build(make_generator(), [base, group])
	t.check_almost_eq(_h(gen, 0, 0), 10.0, "inside the child: REPLACE lands the child's 10 as an ABSOLUTE level (not 20 + 10)")
	t.check_almost_eq(_h(gen, 15, 0), 20.0, "just outside the child's coverage the incoming 20 m is kept")
	t.check_almost_eq(_h(gen, 25, 0), 20.0, "and the group's own rect (23 px) reaches further than the coverage")
	var r := _recompose(gen)
	t.check_eq(_rect_of(r, group), _expected_rect(gen, Rect2(-10, -10, 20, 20)),
		"the group only composed the child's rect, so it could not have zeroed the rest")
	# Two children that do not overlap: the gap between them keeps the incoming terrain.
	var pair := TerrainFieldGroup.new()
	pair.blend_mode = TerrainTypes.BlendMode.REPLACE
	pair.add_child(_hard_field(10.0, 10.0, Vector3(-20, 0, 0)))
	pair.add_child(_hard_field(10.0, 10.0, Vector3(20, 0, 0)))
	var gen2 := build(make_generator(), [_whole(20.0), pair])
	t.check_almost_eq(_h(gen2, -20, 0), 10.0, "at the first child: replaced")
	t.check_almost_eq(_h(gen2, 0, 0), 20.0, "in the gap inside the group's rect: kept (coverage 0)")
	t.check_almost_eq(_h(gen2, 20, 0), 10.0, "at the second child: replaced")

## X2-05 — `space = LOCAL` x parent kind (group vs field).
##
## Binding: only a FIELD hands its space-0 children their own map (`target = h`); for a group
## `_compose_children(children, gmap, gmap, ...)` passes own == group, so LOCAL and GROUP are the
## same target under a group. A LOCAL child of a group is therefore a group-space child.
## Broken shape: LOCAL keeps meaning "the direct parent's own output" under a group, so the child is
## clipped to the group composite (or to the sibling field) instead of reaching the whole composite.
func test_x2_05_a_local_child_of_a_group_is_a_group_child() -> void:
	# Under a FIELD: the LOCAL child exists only inside the parent's own map.
	var parent := _hard_field(10.0, 20.0)
	var under_field := _hard_field(5.0, 60.0)
	under_field.space = TerrainTypes.Space.LOCAL
	parent.add_child(under_field)
	var gen_a := build(make_generator(), [parent])
	t.check_almost_eq(_h(gen_a, 0, 0), 15.0, "field-local child: it shapes the parent's own map (10 + 5)")
	t.check_almost_eq(_h(gen_a, 25, 0), 0.0, "...so it cannot act outside the parent's 20 m domain")
	# Under a GROUP: own == group, so the same child acts on the whole group composite.
	var group := TerrainFieldGroup.new()
	var gp := _hard_field(10.0, 20.0)
	var under_group := _hard_field(5.0, 60.0)
	under_group.space = TerrainTypes.Space.LOCAL
	group.add_child(gp)
	group.add_child(under_group)
	var gen_b := build(make_generator(), [group])
	t.check_almost_eq(_h(gen_b, 0, 0), 15.0, "group-local child: the same 10 + 5 at the centre")
	t.check_almost_eq(_h(gen_b, 25, 0), 5.0, "but it reaches x = 25 too — under a group LOCAL == GROUP")
	var r := _recompose(gen_b)
	t.check_eq(_rect_of(r, group), _expected_rect(gen_b, Rect2(-30, -30, 60, 60)),
		"the group's rect covers the 60 m child's own rect, so nothing was clipped away")
	under_group.space = TerrainTypes.Space.GROUP
	gen_b.rebuild_now()
	t.check_almost_eq(_h(gen_b, 25, 0), 5.0, "switching the child to GROUP changes nothing under a group")

## X2-06 — `space = GLOBAL` on a node nested inside a field x the parent field's blend.
##
## Binding: `_make_unit` appends a GLOBAL unit to `plan.post` BEFORE recursing (plan_builder.gd:101)
## and the post pass runs after the whole tree, so a global unit nested under a field sees the
## FINISHED terrain, not its parent's map. The datum it rebases against is the same composite.
## Broken shape: the nested global unit is composed inside the parent's own map (its clamp acts on
## the field, not on the terrain), which is invisible until another sibling raises the ground.
func test_x2_06_a_global_unit_nested_in_a_field_runs_in_the_post_pass() -> void:
	var parent := _hard_field(5.0, 30.0)
	var nested := _clamp_mod(2.0)
	nested.space = TerrainTypes.Space.GLOBAL
	parent.add_child(nested)
	var sibling := _hard_field(8.0, 30.0)
	var gen := build(make_generator(), [parent, sibling])
	t.check_almost_eq(_h(gen, 0, 0), 2.0,
		"5 + 8 = 13 composed first, then the global clamp takes it to 2 — the clamp saw the final terrain")
	t.check_almost_eq(_h(gen, -25, 0), 0.0, "and away from every footprint the clamp invents no height")
	var r := _recompose(gen)
	t.check_eq(r["plan"].post.size(), 1, "the nested global unit is hoisted into the post pass")
	t.check_eq(_unit(r, parent).children.size(), 0, "and removed from its parent's children")
	t.check_eq(_unit(r, nested).kind, CompositionPlan.UnitKind.MODIFIER, "it is still a modifier unit")
	# The same clamp as a plain root child of the generator: identical heights.
	var parent2 := _hard_field(5.0, 30.0)
	var root_mod := _clamp_mod(2.0)
	root_mod.space = TerrainTypes.Space.GLOBAL
	var sibling2 := _hard_field(8.0, 30.0)
	var gen2 := build(make_generator(), [parent2, root_mod, sibling2])
	t.check_almost_eq(_h(gen2, 0, 0), 2.0, "as a root child the same clamp gives the same 2 m")
	t.check_almost_eq(_h(gen2, -25, 0), 0.0, "and the same height away from everything")

## X2-07 — AUTO influence rect: the union of the children x an empty group, a single child, and
## children that do not overlap, plus one unbounded third child.
##
## Binding: `Composer._group_span()` merges the footprint of every unit that writes into the group
## composite and falls back to the FULL grid as soon as one of them is unbounded — a WHOLE_TERRAIN
## child or a blur modifier (2 x 65^2 here, 2 x 134 MB at 4096 cells). A group with no work at all
## (no children, or only holes/scatter) allocates nothing; see X2-19.
## `TerrainFieldGroup.get_influence_bounds()` skips zero-sized children.
## Broken shape: the union is taken over the children's node positions (a point) or over the first
## child only, so a disjoint group composes into a rect that misses its second child.
func test_x2_07_group_rect_is_the_union_of_its_children_or_the_full_grid() -> void:
	# Empty group: no children to union -> NO composite at all (no work, see X2-19).
	var empty := TerrainFieldGroup.new()
	var gen_empty := build(make_generator(), [empty])
	var r_empty := _recompose(gen_empty)
	t.check_eq(empty.get_influence_bounds(), Rect2(), "an empty group reports no influence footprint")
	t.check_eq(_rect_of(r_empty, empty), Rect2i(),
		"and allocates no composite: with no child that can write, the span carries no work")
	t.check_eq(r_empty["plan"].unit_count, 1, "the empty group is still a unit")
	t.check_eq(_w(r_empty, empty, 0, 0), 0.0, "and it blends with coverage 0 everywhere")
	# A single 20 m child at the origin: exactly that child's rect.
	var single := TerrainFieldGroup.new()
	single.add_child(_hard_field(10.0, 20.0))
	var gen_single := build(make_generator(), [single])
	t.check_eq(single.get_influence_bounds(), Rect2(-10, -10, 20, 20), "single child: bounds are the child's footprint")
	t.check_eq(_rect_of(_recompose(gen_single), single), _expected_rect(gen_single, Rect2(-10, -10, 20, 20)),
		"single child: the group composes that child's rect and nothing more")
	# Two children 48 m apart: the union INCLUDES the gap between them.
	var pair := TerrainFieldGroup.new()
	pair.add_child(_hard_field(10.0, 16.0, Vector3(-16, 0, 0)))
	pair.add_child(_hard_field(10.0, 16.0, Vector3(16, 0, 0)))
	var gen_pair := build(make_generator(), [pair])
	t.check_eq(pair.get_influence_bounds(), Rect2(-24, -8, 48, 16), "disjoint children: bounds union spans the gap")
	t.check_eq(_rect_of(_recompose(gen_pair), pair), _expected_rect(gen_pair, Rect2(-24, -8, 48, 16)),
		"and the composite is one rect over the union, not two rects")
	# One unbounded third child: the whole rect is forfeited.
	var unbounded := TerrainFieldGroup.new()
	unbounded.add_child(_hard_field(10.0, 16.0, Vector3(-16, 0, 0)))
	unbounded.add_child(_whole(1.0))
	var gen_whole := build(make_generator(), [unbounded])
	t.check_eq(unbounded.get_influence_bounds(), Rect2(-32, -32, 64, 64),
		"with a whole-terrain child the bounds grow to the terrain")
	t.check_eq(_rect_of(_recompose(gen_whole), unbounded), gen_whole.get_grid().full_rect(),
		"and the group composite falls back to the full grid")
	# A blur reads a margin from the whole map, so it is unbounded as well.
	var blurred := TerrainFieldGroup.new()
	blurred.add_child(_hard_field(10.0, 16.0, Vector3(-16, 0, 0)))
	blurred.add_child(TerrainSmoothModifier.new())
	var gen_blur := build(make_generator(), [blurred])
	t.check_eq(_rect_of(_recompose(gen_blur), blurred), gen_blur.get_grid().full_rect(),
		"a SMOOTH modifier child reads neighbours, so the group rect is the full grid too")

## X2-08 — a group whose ONLY child is a modifier x `ModifierSnapshot` writing its own coverage.
##
## Binding: a modifier is not a blend, so it raises `cov_data` itself where it applied
## (modifier_snapshot.gd:117-133); a flatten masked to 0 therefore leaves coverage 0 and the group
## contributes NOTHING on the masked-out side, while the other side lands on the flatten's level.
## Broken shape: the group's coverage is assumed to come from a field's weight map, so a modifier-
## only group blends its composite (a delta of -20 here) everywhere in the rect and flattens the
## whole terrain instead of the masked half.
func test_x2_08_a_flatten_only_group_contributes_where_its_mask_passes() -> void:
	var group := TerrainFieldGroup.new()
	var flat := _flatten_mod(0.0, Vector2(40, 40))
	flat.space = TerrainTypes.Space.GROUP
	flat.mask = _rect_mask(Vector2(20, 40), Vector2(10, 0))  # x in [0, 20]
	group.add_child(flat)
	var gen := build(make_generator(), [_whole(20.0), group])
	t.check_almost_eq(_h(gen, 10, 0), 0.0, "inside the mask the flatten pulls the 20 m terrain to 0")
	t.check_almost_eq(_h(gen, -10, 0), 20.0, "outside the mask the group adds nothing: the incoming 20 m survives")
	t.check_almost_eq(_h(gen, 25, 0), 20.0, "and beyond the footprint nothing happened either")
	var r := _recompose(gen)
	t.check_almost_eq(_w(r, group, 10, 0), 1.0, "coverage inside the mask is 1 (the modifier raised it itself)")
	t.check_almost_eq(_w(r, group, -10, 0), 0.0, "coverage outside the mask is 0")
	t.check_eq(_unit(r, flat).children.size(), 0, "a modifier unit takes no children")
	# Control: without the mask the same flatten reaches the whole footprint.
	var group2 := TerrainFieldGroup.new()
	var flat2 := _flatten_mod(0.0, Vector2(40, 40))
	flat2.space = TerrainTypes.Space.GROUP
	group2.add_child(flat2)
	var gen2 := build(make_generator(), [_whole(20.0), group2])
	t.check_almost_eq(_h(gen2, -10, 0), 0.0, "unmasked: the whole footprint is flattened, both sides of x = 0")
	t.check_almost_eq(_h(gen2, 10, 0), 0.0, "...and the group's coverage is 1 on both")

## X2-09 — group `enabled = false` x child `enabled = true`.
##
## Binding: the group is dropped before recursion (plan_builder.gd:58), so the child's own flag
## never matters and the subtree also leaves `plan.structure` (the dirty-tracking signature).
## Broken shape: the group contributes nothing but its children are still scanned, so the structure
## signature keeps them and a later edit to a dead child still triggers a recompose.
func test_x2_09_disabling_a_group_drops_the_whole_subtree() -> void:
	var group := TerrainFieldGroup.new()
	var child := _hard_field(4.0, 20.0)
	group.add_child(child)
	var gen := build(make_generator(), [group])
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "enabled: the group composes its child")
	var before := _recompose(gen)
	t.check_eq(before["plan"].unit_count, 2, "enabled: group + child")
	group.enabled = false
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "disabled: the height is gone")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 0, "and no unit is left — not even the group")
	t.check_eq(r["plan"].structure.size(), 0, "the structure signature is empty (the subtree is not dirty-tracked)")
	t.check(child.enabled, "the child's own enabled flag is untouched")
	t.check_not_eq(r["plan"].signature, before["plan"].signature, "the plan signature changed")
	group.enabled = true
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "re-enabled: the subtree is back")

## X2-10 — a plain `Node3D` container's `visible = false` x child `enabled = true`.
##
## Binding: containers are transparent only while `child.visible` (plan_builder.gd:53) — hiding the
## organisational node drops its whole subtree exactly like `enabled = false`, even though the
## children are enabled and visible themselves. That is kept (an invisible node and everything below
## it is not drawn; visibility is the only mute a folder has) but it is no longer silent: the scan
## names the folder and the composable children it dropped, and counts them.
## Broken shape: visibility of a plain Node3D is cosmetic (the subtree composes anyway), so the
## "hide the folder" gesture stops nothing — or it stops everything and the author is never told.
func test_x2_10_hiding_a_plain_container_drops_its_subtree_from_the_plan() -> void:
	var folder := Node3D.new()
	folder.name = "Folder"
	var child := _hard_field(4.0, 20.0)
	child.name = "Hill"
	folder.add_child(child)
	var gen := build(make_generator(), [folder])
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "visible container: the field inside is composed")
	t.check_eq(_recompose(gen)["plan"].unit_count, 1, "one unit")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_hidden_container", 0)), 0,
		"a visible container is transparent and records no diagnostic")
	folder.visible = false
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "hidden container: the height is gone")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_hidden_container", 0)), 1,
		"and the scan counts the dropped subtree once per build (IX21)")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 0, "and the subtree is out of the plan")
	t.check(child.enabled, "although the child is still enabled")
	t.check(child.is_visible_in_tree() == false, "the child is invisible only *through* the container")
	t.check(_noted(r["plan"].notes, "'Folder'"),
		"the drop is named on the folder that caused it, not left silent (IX21): %s" % str(r["plan"].notes))
	t.check(_noted(r["plan"].notes, "'Hill'"),
		"and it names the composable child that was dropped with it")
	# Showing the container again clears the diagnostic: it describes this scan, not the session.
	folder.visible = true
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "showing the container brings the subtree back")
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_hidden_container", 0)), 0,
		"and a visible container records nothing again")

## X2-11 — `space = GLOBAL` on a GROUP x a child's `space = LOCAL`.
##
## Binding: the whole group goes to `plan.post` and inside it own == group == gmap, so a LOCAL child
## cannot be local to anything: it composes the group composite, and the composite lands on the
## terrain AFTER the tree. Heigths are identical to a CONTRIBUTE group only while nothing else is
## order-sensitive; the pass is what differs.
## Broken shape: the group stays in the tree (`plan.post` empty) so a later REPLACE sibling wins over
## it, or its LOCAL child is applied to the enclosing composite instead of the group's.
func test_x2_11_a_global_group_runs_after_the_tree_but_composes_the_same_heights() -> void:
	# Harmless order: an additive tail, so the heights agree either way.
	var g1 := TerrainFieldGroup.new()
	var inner1 := _hard_field(10.0, 20.0)
	inner1.space = TerrainTypes.Space.LOCAL
	g1.add_child(inner1)
	var gen_a := build(make_generator(), [g1, _whole(1.0)])
	t.check_almost_eq(_h(gen_a, 0, 0), 11.0, "CONTRIBUTE group with an additive tail: 10 + 1")
	var g2 := TerrainFieldGroup.new()
	g2.space = TerrainTypes.Space.GLOBAL
	var inner2 := _hard_field(10.0, 20.0)
	inner2.space = TerrainTypes.Space.LOCAL
	g2.add_child(inner2)
	var gen_b := build(make_generator(), [g2, _whole(1.0)])
	t.check_almost_eq(_h(gen_b, 0, 0), 11.0, "GLOBAL group with the same tail: the same 11 m")
	t.check_eq(_recompose(gen_b)["plan"].post.size(), 1, "but the group is the single post-pass unit")
	t.check_eq(_recompose(gen_a)["plan"].post.size(), 0, "while the contributing group is not")
	# Order-sensitive tail: a REPLACE sibling decides the height, so the pass becomes observable.
	var g3 := TerrainFieldGroup.new()
	var inner3 := _hard_field(10.0, 20.0)
	inner3.space = TerrainTypes.Space.LOCAL
	g3.add_child(inner3)
	var gen_c := build(make_generator(), [g3, _whole(100.0, TerrainTypes.BlendMode.REPLACE)])
	t.check_almost_eq(_h(gen_c, 0, 0), 100.0, "CONTRIBUTE: the group's 10 is composed first, the REPLACE 100 wins")
	var g4 := TerrainFieldGroup.new()
	g4.space = TerrainTypes.Space.GLOBAL
	var inner4 := _hard_field(10.0, 20.0)
	inner4.space = TerrainTypes.Space.LOCAL
	g4.add_child(inner4)
	var gen_d := build(make_generator(), [g4, _whole(100.0, TerrainTypes.BlendMode.REPLACE)])
	t.check_almost_eq(_h(gen_d, 0, 0), 110.0, "GLOBAL: the group is applied AFTER the REPLACE 100, so it adds its 10 to it")

## X2-12 — group `blend_mode = AVERAGE` x the number of overlapping children.
##
## Binding: a target-mode group composes each child into its own level from the group's zero plane
## and then combines those LEVELS by the group's own rule — AVERAGE is their weighted mean
## (`Σ(w·v)/Σ(w)`), MAX/MIN take the extreme level. The child count is therefore never a divisor of
## a sum: three identical children compose the level of one, and the group's coverage stays 1.
## Broken shape: the composite SUMS the children and only the enclosing blend mode sees the sum, so
## three identical AVERAGE children compose 3x the level of one and a MAX group raises to 30.
func test_x2_12_average_group_scales_with_the_number_of_overlapping_children() -> void:
	var one := TerrainFieldGroup.new()
	one.blend_mode = TerrainTypes.BlendMode.AVERAGE
	one.add_child(_hard_field(10.0, 20.0))
	var gen_one := build(make_generator(), [one])
	t.check_almost_eq(_h(gen_one, 0, 0), 5.0, "one child: AVERAGE(0, 10) = 5")
	t.check_almost_eq(_w(_recompose(gen_one), one, 0, 0), 1.0, "coverage 1 with a single child")
	var three := TerrainFieldGroup.new()
	three.blend_mode = TerrainTypes.BlendMode.AVERAGE
	for i in 3:
		three.add_child(_hard_field(10.0, 20.0))
	var gen_three := build(make_generator(), [three])
	t.check_almost_eq(_h(gen_three, 0, 0), 5.0,
		"three children: the mean level is still 10, so AVERAGE(0, 10) = 5 — the child count is not a divisor")
	t.check_almost_eq(_w(_recompose(gen_three), three, 0, 0), 1.0,
		"the coverage is still 1 — a presence mask, never a sum of three")
	# MAX takes the extreme LEVEL of the children, not their sum.
	var maxed := TerrainFieldGroup.new()
	maxed.blend_mode = TerrainTypes.BlendMode.MAX
	for i in 3:
		maxed.add_child(_hard_field(10.0, 20.0))
	var gen_max := build(make_generator(), [maxed])
	t.check_almost_eq(_h(gen_max, 0, 0), 10.0,
		"three 10 m children under a MAX group: 10, because MAX keeps its absolute meaning")
	# ...and a taller sibling really wins: the level, not the count, moves it.
	var mixed := TerrainFieldGroup.new()
	mixed.blend_mode = TerrainTypes.BlendMode.MAX
	mixed.add_child(_hard_field(10.0, 20.0))
	mixed.add_child(_hard_field(4.0, 20.0))
	var gen_mixed := build(make_generator(), [mixed])
	t.check_almost_eq(_h(gen_mixed, 0, 0), 10.0, "MAX of 10 and 4 is 10, whatever the order")
	var mixed_avg := TerrainFieldGroup.new()
	mixed_avg.blend_mode = TerrainTypes.BlendMode.AVERAGE
	mixed_avg.add_child(_hard_field(10.0, 30.0))
	mixed_avg.add_child(_hard_field(20.0, 30.0))
	var gen_avg := build(make_generator(), [mixed_avg])
	t.check_almost_eq(_h(gen_avg, 0, 0), 7.5,
		"AVERAGE of the levels 10 and 20 is 15, averaged with the 0 base: 7.5")

## X2-13 — `TerrainFieldGroup.strength = 0` x a child field's `surface_contributions`.
##
## Binding: the group blends its composite at `strength`, AFTER `_apply_field` wrote
## `unit_weights[child]` with the child's OWN weight — which the group's strength never touches — and
## stage 6 used to read that map alone (control_maps.gd:88). So the claim was 1 where the height
## contributed 0, and the surface textured ground nothing had raised. The composer now publishes the
## weight it blended with (the unit's own weight times every ancestor group's factor), and the claim
## follows that: 0 at strength 0, half at 0.5, a quarter under two groups at 0.5.
## Broken shape: the claim is 1 where the group contributed nothing, or the group's strength
## rewrites the child's recorded weight (it must not — the pair of numbers, not one, is the truth).
func test_x2_13_group_strength_zero_leaves_the_child_claim_at_one() -> void:
	var layer := _layer("x2claim")
	var child := _hard_field(10.0, 20.0)
	child.surface_contributions = [_contrib(layer)]
	var group := TerrainFieldGroup.new()
	group.add_child(child)
	var gen := build(make_generator(), [group])
	var g := _sample_of(gen, 0, 0)
	t.check(gen.get_weight_planes().get("has_claims", false), "the contribution produced a claim plane")
	for strength in [1.0, 0.5, 0.0]:
		group.strength = strength
		gen.rebuild_now()
		var r := _recompose(gen)
		t.check_almost_eq(_h(gen, 0, 0), 10.0 * float(strength),
			"group strength %.1f: the height is scaled by exactly that factor" % strength)
		t.check_almost_eq(_w(r, child, 0, 0), 1.0,
			"group strength %.1f: the child's OWN weight map is still its own (1.0)" % strength)
		t.check_almost_eq(_w(r, group, 0, 0), 1.0,
			"group strength %.1f: and the group's recorded COVERAGE is still the presence 1" % strength)
		# Measured: the claim has to be the weight the height pass spent = composed height / profile.
		t.check_almost_eq(_claim(gen, 0, g.x, g.y), minf(_h(gen, 0, 0) / 10.0, 1.0),
			"group strength %.1f: the claim carries the weight the height pass used (%.2f m over a 10 m profile)" % [strength, _h(gen, 0, 0)], 0.01)
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "at strength 0 the group contributed no height at all")
	t.check_almost_eq(_claim(gen, 0, g.x, g.y), 0.0,
		"and the claim is 0 there: the surface must not texture ground the group never raised")
	# Depth 2: the factors multiply per ancestor group (0.5 * 0.5), it is not the nearest one alone.
	var inner := TerrainFieldGroup.new()
	inner.strength = 0.5
	var deep_child := _hard_field(10.0, 20.0)
	deep_child.surface_contributions = [_contrib(layer)]
	inner.add_child(deep_child)
	var outer := TerrainFieldGroup.new()
	outer.strength = 0.5
	outer.add_child(inner)
	var gen2 := build(make_generator(), [outer])
	var g2 := _sample_of(gen2, 0, 0)
	t.check_almost_eq(_h(gen2, 0, 0), 2.5, "nested at 0.5 x 0.5: the composite carries a quarter of the 10 m")
	t.check_almost_eq(_claim(gen2, 0, g2.x, g2.y), minf(_h(gen2, 0, 0) / 10.0, 1.0),
		"and the claim is that quarter (0.25), every ancestor group's strength applied", 0.01)
	# A target-mode group spends `min(strength, 1)` (its weight is a lerp factor): MAX at 0.5 lerps
	# the 10 m level halfway, so the weight the height pass spent is 0.5 and the claim has to say so.
	var max_group := TerrainFieldGroup.new()
	max_group.blend_mode = TerrainTypes.BlendMode.MAX
	max_group.strength = 0.5
	var max_child := _hard_field(10.0, 20.0)
	max_child.surface_contributions = [_contrib(layer)]
	max_group.add_child(max_child)
	var gen3 := build(make_generator(), [max_group])
	var g3 := _sample_of(gen3, 0, 0)
	t.check_almost_eq(_h(gen3, 0, 0), 5.0, "MAX group at 0.5: the composite is lerped to half the 10 m level")
	t.check_almost_eq(_claim(gen3, 0, g3.x, g3.y), minf(_h(gen3, 0, 0) / 10.0, 1.0),
		"and the claim is the 0.5 that mode could spend", 0.01)
	max_group.strength = 2.0
	gen3.rebuild_now()
	t.check_almost_eq(_h(gen3, 0, 0), 10.0, "MAX at 2 composes like 1: the lerp factor saturates")
	t.check_almost_eq(_claim(gen3, 0, g3.x, g3.y), 1.0,
		"so the claim is the 1.0 the height pass spent, not the 2.0 the strength asked for", 0.01)
	# A target-mode group inside a delta group: both factors are in the weight (0.5 * 0.5).
	var outer_delta := TerrainFieldGroup.new()
	outer_delta.strength = 0.5
	var inner_max := TerrainFieldGroup.new()
	inner_max.blend_mode = TerrainTypes.BlendMode.MAX
	inner_max.strength = 0.5
	var deep := _hard_field(10.0, 20.0)
	deep.surface_contributions = [_contrib(layer)]
	inner_max.add_child(deep)
	outer_delta.add_child(inner_max)
	var gen4 := build(make_generator(), [outer_delta])
	var g4 := _sample_of(gen4, 0, 0)
	t.check_almost_eq(_h(gen4, 0, 0), 2.5, "MAX 0.5 inside ADD 0.5: 10 * 0.5 * 0.5")
	t.check_almost_eq(_claim(gen4, 0, g4.x, g4.y), minf(_h(gen4, 0, 0) / 10.0, 1.0),
		"and the claim carries both factors, the target-mode group's included", 0.01)

## X2-14 — two fields with the same signature under different groups x `Composer.unit_weights`.
##
## Binding: the evaluation cache is keyed by the SNAPSHOT signature (`evaluate_field`), while the
## weight map is keyed by NODE id and rewritten on every apply. Two identical twins therefore
## evaluate once and replay once, but both get their own weight entry and both are applied.
## Broken shape: the second twin is skipped as "already cached" (the compose under-counts one field
## and the height is 4 instead of 8), or one weight map is shared between two node ids.
func test_x2_14_identical_twin_fields_share_one_evaluation_but_both_weights() -> void:
	var a := _hard_field(4.0, 20.0, Vector3(-14, 0, 0))
	var b := _hard_field(4.0, 20.0, Vector3(-14, 0, 0))
	var ga := TerrainFieldGroup.new()
	ga.add_child(a)
	var gb := TerrainFieldGroup.new()
	gb.add_child(b)
	var gen := build(make_generator(), [ga, gb])
	t.check_almost_eq(_h(gen, -14, 0), 8.0, "both twins are applied: 4 + 4")
	var r := _recompose(gen)
	t.check_eq(_unit(r, a).snap.signature, _unit(r, b).snap.signature, "the two snapshots have the same signature")
	t.check_not_eq(_unit(r, a).signature, _unit(r, b).signature, "but the plan units differ (the unit signature carries the node id)")
	t.check_eq(r["composer"].evaluated, 1, "exactly one field evaluation")
	t.check_eq(r["composer"].reused, 1, "and one replay from the cache")
	t.check(r["composer"].unit_weights.has(a.get_instance_id()), "the first twin has a weight entry")
	t.check(r["composer"].unit_weights.has(b.get_instance_id()), "the second twin has its own — no aliasing")
	t.check_almost_eq(_w(r, b, -14, 0), 1.0, "and the second twin's weight was recorded, not left at the first one's")

# =================================================================================================
# Rows the card body adds on top of the scope checklist
# =================================================================================================

## X2-15 (card body) — one group holding a LOCAL, a GROUP and a GLOBAL child.
##
## Binding: `_compose_children(gmap, gmap, ...)` makes LOCAL and GROUP the same target inside a
## group, while GLOBAL is hoisted out of the group into the post pass — so two of the three spaces
## compose into the group composite and one lands on the finished terrain. The group's rect is the
## union of its DIRECT children's own rects (all three of them).
## Broken shape: the GLOBAL child is composed inside the group (its 7 m would be scaled by the
## group's strength and blended with the children's coverage), or the LOCAL child is clipped to a
## sibling field's footprint instead of the group composite.
func test_x2_15_three_spaces_in_one_group() -> void:
	var group := TerrainFieldGroup.new()
	var local_f := _hard_field(10.0, 20.0)
	local_f.space = TerrainTypes.Space.LOCAL
	var group_f := _hard_field(5.0, 60.0)
	group_f.space = TerrainTypes.Space.GROUP
	var global_f := _hard_field(7.0, 20.0)
	global_f.space = TerrainTypes.Space.GLOBAL
	group.add_child(local_f)
	group.add_child(group_f)
	group.add_child(global_f)
	var gen := build(make_generator(), [group])
	t.check_almost_eq(_h(gen, 0, 0), 22.0, "centre: 10 + 5 in the group composite, then the GLOBAL 7 in the post pass")
	t.check_almost_eq(_h(gen, 25, 0), 5.0, "x = 25: only the 60 m GROUP child reaches, and the GLOBAL child does not")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 4, "four units: group, LOCAL child, GROUP child, GLOBAL child")
	t.check_eq(r["plan"].post.size(), 1, "the GLOBAL child is a post-pass unit")
	t.check_eq(_unit(r, group).children.size(), 2, "the other two stayed in the group")
	t.check_eq(_rect_of(r, group), _expected_rect(gen, Rect2(-30, -30, 60, 60)),
		"the group rect is the union of all three DIRECT children's rects (the widest is 60 m)")
	group.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 14.5, "group strength 0.5 halves the composite (7.5) but not the GLOBAL 7: 7.5 + 7")

## X2-16 (card body) — nesting depth 2 and 3 x the child-scope rule.
##
## Binding: a group inside a group is composed into the inner composite and that composite is
## blended into the outer one, weighted by the inner coverage and scaled by the inner strength, so
## depths 2 and 3 accumulate. The nearest FEATURE ancestor decides where a child goes: a LOCAL child
## of a field shapes only that field's own map; a GROUP-space child of the same field skips the field
## and writes into the nearest group composite (here: the generator's running composite).
## Broken shape: nested groups flatten into one composite (the inner strengths are ignored), or a
## GROUP-space child of a field inside a group is treated as local to the field.
func test_x2_16_nesting_depth_two_and_three_and_the_nearest_feature_rule() -> void:
	# Depth 2.
	var inner := TerrainFieldGroup.new()
	inner.add_child(_hard_field(4.0, 20.0))
	var outer := TerrainFieldGroup.new()
	outer.add_child(inner)
	outer.add_child(_hard_field(2.0, 20.0))
	var gen := build(make_generator(), [outer])
	t.check_almost_eq(_h(gen, 0, 0), 6.0, "depth 2: inner 4 + the outer's own 2")
	var r := _recompose(gen)
	t.check_eq(r["plan"].unit_count, 4, "depth 2: outer, inner, its field, the outer's field")
	t.check_eq(_rect_of(r, outer), _rect_of(r, inner), "both composites cover the same 20 m union")
	# Depth 3.
	var deep := TerrainFieldGroup.new()
	deep.add_child(_hard_field(3.0, 20.0))
	var mid := TerrainFieldGroup.new()
	mid.add_child(deep)
	var top := TerrainFieldGroup.new()
	top.add_child(mid)
	var gen2 := build(make_generator(), [top])
	t.check_almost_eq(_h(gen2, 0, 0), 3.0, "depth 3: the innermost 3 m reaches the terrain")
	t.check_eq(_recompose(gen2)["plan"].unit_count, 4, "depth 3: top, mid, deep, field")
	# The nearest-feature rule, with all three features present. The parent has a linear falloff, so
	# its own weight at x = 10 is 0.5: a LOCAL child is INSIDE the parent's map (it is scaled by the
	# parent's weight), a GROUP-space child skips the field and lands on the group composite at its
	# own weight.
	var group := TerrainFieldGroup.new()
	var parent := _soft_field(10.0, 40.0)
	var local_child := _hard_field(5.0, 40.0)
	local_child.space = TerrainTypes.Space.LOCAL
	parent.add_child(local_child)
	var group_child := _hard_field(2.0, 40.0)
	group_child.space = TerrainTypes.Space.GROUP
	parent.add_child(group_child)
	group.add_child(parent)
	var gen3 := build(make_generator(), [group])
	t.check_almost_eq(_h(gen3, 0, 0), 17.0, "centre: the parent's 10 + the LOCAL child's 5 + the GROUP child's 2")
	t.check_almost_eq(_h(gen3, 10, 0), 9.5,
		"at x = 10 the parent's weight is 0.5: (10 + 5) * 0.5 = 7.5 for the LOCAL child's side, + 2 unscaled")
	t.check_almost_eq(_h(gen3, 25, 0), 0.0, "the LOCAL child cannot leave the parent's own map (the group rect is the field's)")
	var r3 := _recompose(gen3)
	t.check_eq(r3["plan"].unit_count, 4, "group, field, LOCAL child, GROUP child — all four are units")
	t.check_eq(_rect_of(r3, group), _expected_rect(gen3, Rect2(-20, -20, 40, 40)),
		"the group composite is the parent field's 40 m rect")

## X2-17 (card body) — group `blend_mode` x child `blend_mode`: the composed height.
##
## Binding: a delta group (ADD/SUBTRACT) holds deltas over the enclosing composite, and its children
## blend into a composite that starts at the terrain's ZERO, not at the terrain's level. A target-mode
## child (MAX/MIN/AVERAGE/REPLACE) therefore contributes its level there as a DELTA:
## `grouped = base + blend_value(0, h, w, mode)` (the child's own mode applied once, over the group's
## zero plane, added once), while the same child as a plain sibling gives
## `blend_value(base, h, w, mode)`. A REPLACE group is not a delta group, so there the child's level
## IS absolute and grouping it changes nothing.
## Broken shape: the child's weight lands twice — the composite is blended with the coverage the
## children already carry — so the composed level moves with the child count and with any falloff;
## or a target child's mode is applied to the base AND inside the composite ("compounded"), which
## makes "replace with 10" raise a 20 m terrain instead of setting it.
func test_x2_17_target_blend_children_of_a_delta_group_become_deltas() -> void:
	var base := 20.0
	var height := 10.0
	var pairs := [
		[TerrainTypes.BlendMode.ADD, TerrainTypes.BlendMode.ADD],
		[TerrainTypes.BlendMode.REPLACE, TerrainTypes.BlendMode.ADD],
		[TerrainTypes.BlendMode.MAX, TerrainTypes.BlendMode.ADD],
		[TerrainTypes.BlendMode.SUBTRACT, TerrainTypes.BlendMode.ADD],
		[TerrainTypes.BlendMode.ADD, TerrainTypes.BlendMode.REPLACE],
		[TerrainTypes.BlendMode.REPLACE, TerrainTypes.BlendMode.REPLACE],
		[TerrainTypes.BlendMode.MAX, TerrainTypes.BlendMode.REPLACE],
	]
	var grouped_readings: Array = []
	for pair in pairs:
		var child_mode: int = pair[0]
		var group_mode: int = pair[1]
		# The child alone, next to the same base field: the reference the pair must match.
		var solo_child := _hard_field(height, 20.0)
		solo_child.blend_mode = child_mode
		var gen_solo := build(make_generator(), [_whole(base), solo_child])
		var solo: float = _h(gen_solo, 0, 0)
		t.check_almost_eq(solo, Composer.blend_value(base, height, 1.0, child_mode),
			"child mode %d alone: blend_value(%.0f, %.0f, 1, %d)" % [child_mode, base, height, child_mode])
		# The same child inside a group.
		var group := TerrainFieldGroup.new()
		group.blend_mode = group_mode
		var child := _hard_field(height, 20.0)
		child.blend_mode = child_mode
		group.add_child(child)
		var gen := build(make_generator(), [_whole(base), group])
		var grouped: float = _h(gen, 0, 0)
		var gmap: float = Composer.blend_value(0.0, height, 1.0, child_mode)  # the child blended into a 0-filled composite
		var expected: float = base + gmap if TerrainTypes.is_delta_blend(group_mode) else gmap
		t.check_almost_eq(grouped, expected,
			"child mode %d in group mode %d: %.0f (delta group: %.0f + blend_value(0, ...))" % [
				child_mode, group_mode, expected, base if TerrainTypes.is_delta_blend(group_mode) else 0.0])
		grouped_readings.append(grouped)
		if TerrainTypes.is_delta_blend(group_mode) and not TerrainTypes.is_delta_blend(child_mode):
			t.check(not is_equal_approx(grouped, solo),
				"child mode %d is NOT absolute inside a delta group: grouped %.1f vs solo %.1f" % [
					child_mode, grouped, solo])
	# The delta-group contract, spelled out: the level is measured over the group's zero plane and
	# added once, so a MAX/REPLACE child reaches base + its own level — never base + mode(base, ...).
	t.check_almost_eq(grouped_readings[2], base + height,
		"MAX 10 in an ADD group composes 30 on a 20 m base: its level (10) is the group's delta")
	t.check_almost_eq(grouped_readings[1], base + height,
		"REPLACE 10 in an ADD group composes 30 too — a delta group adds deltas, whatever the child's mode")

## X2-18 (card body) — group "mask" x child mask x group strength (0 / 0.5 / 1).
##
## Binding: `TerrainFieldGroup.mask` is the same mask gate a field carries (the same mask resource
## types with `invert` and `strength`, evaluated against the map the group is about to modify), and it
## multiplies the GROUP's coverage, so it gates the whole composite whatever the children do. A
## child's own mask still decides the child's coverage and height; the group's strength then scales
## the composed height while the recorded coverage stays what the mask let through.
## Broken shape: the group has no mask at all (the member is missing), the group's strength is folded
## into the coverage (so a strength-0.5 group records a weight of 0.5), or a group mask gates the
## child's weight instead of the composite's.
func test_x2_18_child_mask_times_group_strength_and_the_missing_group_mask() -> void:
	var group := TerrainFieldGroup.new()
	group.name = "Group"
	t.check("mask" in group, "TerrainFieldGroup carries its own mask (IX23)")
	var child := _hard_field(10.0, 40.0)
	child.mask = _rect_mask(Vector2(20, 40), Vector2(10, 0))  # x in [0, 20]
	group.add_child(child)
	var gen := build(make_generator(), [group])
	for strength in [1.0, 0.5, 0.0]:
		group.strength = strength
		gen.rebuild_now()
		var r := _recompose(gen)
		t.check_almost_eq(_h(gen, 10, 0), 10.0 * float(strength),
			"strength %.1f: the masked-in half composes 10 m scaled by the group" % strength)
		t.check_almost_eq(_h(gen, -10, 0), 0.0,
			"strength %.1f: the masked-out half composes nothing" % strength)
		t.check_almost_eq(_w(r, child, 10, 0), 1.0, "strength %.1f: child weight inside the mask is 1" % strength)
		t.check_almost_eq(_w(r, child, -10, 0), 0.0, "strength %.1f: child weight outside the mask is 0" % strength)
		t.check_almost_eq(_w(r, group, 10, 0), 1.0,
			"strength %.1f: the group's coverage is the MAX of the children's weights, not scaled" % strength)
	# A mask that blocks the child entirely: the group contributes nothing and records coverage 0.
	child.mask = _rect_mask(Vector2(4, 4), Vector2(24, 24))
	group.strength = 1.0
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "a mask that misses the probe blocks the whole group")
	t.check_almost_eq(_w(_recompose(gen), group, 0, 0), 0.0, "and the group's coverage is 0 there")
	# The group's OWN mask, with the child unmasked: it multiplies the composite's coverage.
	child.mask = null
	group.mask = _rect_mask(Vector2(40, 40))  # centred on the group, covers the whole child
	group.mask.strength = 0.5
	gen.rebuild_now()
	var r2 := _recompose(gen)
	t.check_almost_eq(_h(gen, 10, 0), 5.0, "a strength-0.5 group mask halves the grouped field's height")
	t.check_almost_eq(_h(gen, -10, 0), 5.0, "on both sides: the gate is the group's, not the child's")
	t.check_almost_eq(_w(r2, group, 10, 0), 0.5, "the group's recorded coverage is the mask value")
	t.check_almost_eq(_w(r2, child, 10, 0), 1.0, "while the child's own weight is untouched")
	group.mask = _rect_mask(Vector2(4, 4), Vector2(24, 24))
	gen.rebuild_now()
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "a group mask that misses the group blocks it entirely")
	t.check_almost_eq(_w(_recompose(gen), group, 0, 0), 0.0,
		"coverage 0 — although the child is unmasked and would compose on its own")

## X2-19 (card body) — a group whose only children are holes / scatter nodes.
##
## Binding: holes and scatter are not composition units (`_make_unit` appends the hole snapshot to
## `plan.holes` and returns null; a scatter returns null), so the group's child list is EMPTY while
## the group itself stays a unit. A group with nothing that can write a sample has NO WORK: it
## allocates no composite, no coverage map and blends nothing (the `"work"` flag of the group span).
## The hole still punches (it is registered globally, not under the group).
## Broken shape: the empty rect of "no bounded child" is read as "use the full grid", so a hole-only
## or scatter-only group allocates 2 full-grid maps of zeroes (2 x 134 MB at 4096 cells) and blends a
## coverage of 0 into the terrain; or the group's bounds are derived from the dropped children.
func test_x2_19_a_group_of_holes_and_scatter_contributes_nothing() -> void:
	var hole_group := TerrainFieldGroup.new()
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(8, 8, 8)
	hole_group.add_child(hole)
	var gen := build(make_generator(), [hole_group])
	var r := _recompose(gen)
	t.check_almost_eq(_h(gen, 0, 0), 0.0, "a hole-only group changes no height")
	t.check_eq(r["plan"].unit_count, 1, "the group is still a unit")
	t.check_eq(r["plan"].holes.size(), 1, "and the hole still punches — its path into the plan is global")
	t.check_eq(_unit(r, hole_group).children.size(), 0, "the group has no child units")
	t.check_eq(hole_group.get_influence_bounds(), Rect2(-4, -4, 8, 8), "its influence bounds are the hole's")
	t.check_eq(_rect_of(r, hole_group), Rect2i(),
		"and it allocates NO composite: no child can write a sample, so the span carries no work")
	t.check(r["composer"].unit_weights[hole_group.get_instance_id()].data.is_empty(),
		"the recorded weight map is empty as well — not a full-grid map of zeroes")
	t.check_almost_eq(_w(r, hole_group, 0, 0), 0.0, "coverage is 0 everywhere: the group contributes nothing")
	# Scatter only: an empty bounds AND an empty child list.
	var scatter_group := TerrainFieldGroup.new()
	scatter_group.add_child(TerrainScatterNode.new())
	var gen2 := build(make_generator(), [scatter_group])
	var r2 := _recompose(gen2)
	t.check_eq(scatter_group.get_influence_bounds(), Rect2(), "a scatter-only group has no influence bounds")
	t.check_eq(_rect_of(r2, scatter_group), Rect2i(), "and no composite either")
	t.check_almost_eq(_h(gen2, 0, 0), 0.0, "composing nothing")
	# A mixed group: only the field is a child unit, and the rect is the field's.
	var mixed := TerrainFieldGroup.new()
	mixed.add_child(_hard_field(4.0, 20.0))
	var h2 := TerrainHoleNode.new()
	h2.size = Vector3(4, 4, 4)
	mixed.add_child(h2)
	mixed.add_child(TerrainScatterNode.new())
	var gen3 := build(make_generator(), [mixed])
	var r3 := _recompose(gen3)
	t.check_almost_eq(_h(gen3, 0, 0), 4.0, "mixed group: the field composes its 4 m")
	t.check_eq(r3["plan"].unit_count, 2, "mixed group: the group and the field")
	t.check_eq(r3["plan"].holes.size(), 1, "the hole is registered once")
	t.check_eq(_unit(r3, mixed).children.size(), 1, "the group has exactly one child unit")
	t.check_eq(_rect_of(r3, mixed), _expected_rect(gen3, Rect2(-10, -10, 20, 20)),
		"and the rect comes from the field, not from the hole or the scatter node")

## X2-20 (card body) — group re-parented / child removed mid-session x plan signature and the
## survivors' `unit_weights`.
##
## Binding: the plan is rebuilt from the tree on every compose, so a re-parent changes the group a
## child belongs to (and with it the group's strength that scales it) and the plan signature; the
## weight map is rebuilt per compose, so a removed node's entry disappears while an emptied group
## keeps its own (full-grid) entry.
## Broken shape: the compose signature does not notice the move (the cached composite is replayed and
## the child keeps the old group's strength), or the removed child's weight stays behind and its
## claim keeps painting a surface that no longer exists.
func test_x2_20_reparenting_and_removing_children_mid_session() -> void:
	var a := _hard_field(10.0, 20.0, Vector3(-12, 0, 0))
	var b := _hard_field(6.0, 20.0, Vector3(12, 0, 0))
	var g1 := TerrainFieldGroup.new()
	g1.strength = 0.5
	g1.add_child(a)
	var g2 := TerrainFieldGroup.new()
	g2.add_child(b)
	var gen := build(make_generator(), [g1, g2])
	var r := _recompose(gen)
	var signature_before: String = r["plan"].signature
	t.check_almost_eq(_h(gen, -12, 0), 5.0, "before: g1's strength 0.5 halves a's 10")
	t.check_almost_eq(_h(gen, 12, 0), 6.0, "before: b composes its full 6 in g2")
	t.check_eq(r["plan"].unit_count, 4, "before: two groups and two children")
	# Re-parent b into g1: it must now be scaled by g1's strength.
	b.reparent(g1, false)
	gen.rebuild_now()
	var r2 := _recompose(gen)
	t.check_almost_eq(_h(gen, -12, 0), 5.0, "after the move: a is unchanged")
	t.check_almost_eq(_h(gen, 12, 0), 3.0, "after the move: b is scaled by ITS NEW group's 0.5")
	t.check_not_eq(r2["plan"].signature, signature_before, "the plan signature changed with the move")
	t.check_eq(g2.get_child_count(), 0, "the source group is empty")
	t.check(r2["composer"].unit_weights.has(g2.get_instance_id()),
		"the emptied group keeps its own weight entry (it is still a unit)")
	t.check_almost_eq(_w(r2, g2, 12, 0), 0.0, "with coverage 0: it contributes nothing")
	t.check_almost_eq(_w(r2, b, 12, 0), 1.0, "and the moved child's weight is recorded under its own id")
	# Remove the child entirely: the survivor must be exactly a again, and the dead weight gone.
	g1.remove_child(b)
	gen.rebuild_now()
	var r3 := _recompose(gen)
	t.check_almost_eq(_h(gen, 12, 0), 0.0, "after removing b: nothing is left at x = 12")
	t.check_almost_eq(_h(gen, -12, 0), 5.0, "and the survivor still composes exactly as before")
	t.check_eq(r3["plan"].unit_count, 3, "group, child, emptied group")
	t.check(not r3["composer"].unit_weights.has(b.get_instance_id()), "the removed child has no weight entry")
	t.check(b.get_parent() == null, "and it really left the tree")

## X2-21 (card body) — modifier child of a group x modifier child of a field: same order,
## different space.
##
## Binding: a FIELD hands its LOCAL modifier its own map (the field's delta, rebased against the
## enclosing composite), a GROUP hands a GROUP-space modifier the group composite (every child's
## delta). With ONE child the two targets hold the same number, so the heights agree; with a second
## child already in the composite they cannot.
## Broken shape: the field-local modifier is given the enclosing composite instead of the field's
## own map (the flatten would pull the whole terrain down), or the group-space one is applied to the
## group's composite before the siblings that precede it were composed.
func test_x2_21_modifier_child_of_a_group_vs_of_a_field() -> void:
	# One child, a clamp: identical.
	for mode in ["local", "group"]:
		var hill := _hard_field(10.0, 20.0)
		var clamp_mod := _clamp_mod(4.0)
		clamp_mod.space = TerrainTypes.Space.LOCAL if mode == "local" else TerrainTypes.Space.GROUP
		hill.add_child(clamp_mod)
		var gen: TerrainGenerator
		if mode == "local":
			gen = build(make_generator(), [_whole(20.0), hill])
		else:
			var group := TerrainFieldGroup.new()
			group.add_child(hill)
			gen = build(make_generator(), [_whole(20.0), group])
		t.check_almost_eq(_h(gen, 0, 0), 24.0, "clamp %s of one child: 20 + min(10, 4)" % mode)
		t.check_almost_eq(_h(gen, 16, 0), 20.0, "clamp %s: outside the hill's domain the base survives" % mode)
	# One child, an ABSOLUTE flatten: identical, and both rebase against the 20 m datum.
	for mode in ["local", "group"]:
		var hill := _hard_field(10.0, 20.0)
		var flat := _flatten_mod(4.0)
		flat.space = TerrainTypes.Space.LOCAL if mode == "local" else TerrainTypes.Space.GROUP
		hill.add_child(flat)
		var gen: TerrainGenerator
		if mode == "local":
			gen = build(make_generator(), [_whole(20.0), hill])
		else:
			var group := TerrainFieldGroup.new()
			group.add_child(hill)
			gen = build(make_generator(), [_whole(20.0), group])
		t.check_almost_eq(_h(gen, 0, 0), 4.0, "flatten to 4 m %s of one child: the plane the gizmo draws" % mode)
	# Two children: the group-space flatten sees both deltas, the field-local one only its own.
	var readings := {}
	for mode in ["local", "group"]:
		var first := _hard_field(10.0, 20.0)
		var second := _hard_field(10.0, 20.0)
		var flat := _flatten_mod(4.0)
		flat.space = TerrainTypes.Space.LOCAL if mode == "local" else TerrainTypes.Space.GROUP
		second.add_child(flat)
		var group := TerrainFieldGroup.new()
		group.add_child(first)
		group.add_child(second)
		var gen := build(make_generator(), [_whole(20.0), group])
		readings[mode] = _h(gen, 0, 0)
	t.check_almost_eq(readings["local"], 14.0,
		"field-local flatten on the second child: 20 + 10 composed, then that child's -16 delta stays inside it")
	t.check_almost_eq(readings["group"], 4.0,
		"group-space flatten on the same child: it sees the 20 m composite and flattens BOTH children to 4 m")
	t.check_not_eq(readings["local"], readings["group"], "same order, different space — and this is where they must differ")

## X2-22 (card body) — a GROUP-space grandchild x the group's own pixel rect.
##
## Binding: the group composite must cover every sample that any unit writes into it. A GROUP-space
## descendant of a field writes into the ENCLOSING group composite (a LOCAL one only into the
## field's own map), so `_group_span` recurses through the whole subtree and unions the group's own
## influence bounds as well — a grandchild widens the rect exactly like a direct child does.
## Broken shape: the group rect is the union of its DIRECT children's own rects only, so the
## grandchild's writes outside its parent field's footprint are silently clipped by `blend()`'s rect
## intersection — invisible in `unit_count`, `unit_weights` and the plan signature.
func test_x2_22_a_group_space_grandchild_is_clipped_to_the_parent_rect() -> void:
	# A: the grandchild (60 m, GROUP space) under a 20 m field, both inside a group.
	var group := TerrainFieldGroup.new()
	var parent := _hard_field(10.0, 20.0)
	var grand := _hard_field(5.0, 60.0)
	grand.space = TerrainTypes.Space.GROUP
	parent.add_child(grand)
	group.add_child(parent)
	var gen := build(make_generator(), [group])
	var r := _recompose(gen)
	t.check_almost_eq(_h(gen, 0, 0), 15.0, "centre: 10 + 5, the grandchild's weight does reach the composite")
	t.check_eq(_rect_of(r, group), _expected_rect(gen, Rect2(-30, -30, 60, 60)),
		"the group composite covers the GRANDCHILD's 60 m rect, not only the parent's 20 m")
	t.check_almost_eq(_h(gen, 25, 0), 5.0,
		"so at x = 25 the grandchild's 5 m is composed there — the parent's 20 m footprint does not reach it (got %.3f)" % _h(gen, 25, 0))
	# B: the same grandchild under a 60 m parent — the composite reaches it either way.
	var group_b := TerrainFieldGroup.new()
	var parent_b := _hard_field(10.0, 60.0)
	var grand_b := _hard_field(5.0, 60.0)
	grand_b.space = TerrainTypes.Space.GROUP
	parent_b.add_child(grand_b)
	group_b.add_child(parent_b)
	var gen_b := build(make_generator(), [group_b])
	t.check_almost_eq(_h(gen_b, 25, 0), 15.0, "with a 60 m parent the same grandchild composes at x = 25 (10 + 5)")
	# C: the same node as a child of a bare field: there is no group rect to clip it.
	var bare := _hard_field(10.0, 20.0)
	var bare_child := _hard_field(5.0, 60.0)
	bare_child.space = TerrainTypes.Space.GROUP
	bare.add_child(bare_child)
	var gen_c := build(make_generator(), [bare])
	t.check_almost_eq(_h(gen_c, 25, 0), 5.0,
		"outside any group the identical subtree composes 5 m at x = 25 — the clip was the group's, not the space's")

## X2-23 (card body) — a composable child of a MODIFIER or of a HOLE.
##
## Binding: `_make_unit` only recurses into a unit's children when it is not a modifier
## (plan_builder.gd:103), and a hole returns before recursing at all (:62-65) — a field parked under
## a modifier or a hole is absent from the plan, the composite and the structure signature. A
## modifier still does not compose children (that is a separate feature), but the silence is gone:
## the scan names the node, the parent kind that made it dead, and counts it.
## Broken shape: the nested field composes anyway (heights appear while nothing in the plan explains
## them), the plan lists a unit the composer never visits, or the node is dead configuration with no
## diagnostic at all.
func test_x2_23_a_composable_child_of_a_modifier_or_hole_never_enters_the_plan() -> void:
	var base := _hard_field(4.0, 40.0)
	var modify := _clamp_mod(6.0)   # does not bind: the clamp only ever lowers
	var under_mod := _hard_field(9.0, 40.0)
	under_mod.name = "NestedField"
	modify.add_child(under_mod)
	base.add_child(modify)
	var gen := build(make_generator(), [base])
	t.check_eq(int(gen.get_diagnostics()["counters"].get("plan_unreachable_node", 0)), 1,
		"the scan counts the dead node once per build (IX22)")
	var r := _recompose(gen)
	t.check_almost_eq(_h(gen, 0, 0), 4.0, "the 9 m field under the modifier composes nothing (the clamp cannot raise 4)")
	t.check_eq(r["plan"].unit_count, 2, "the plan holds the field and its modifier — not the nested field")
	t.check(_unit(r, under_mod) == null, "the nested field has no unit")
	t.check_eq(r["plan"].structure.size(), 2, "and it is not in the structure signature either")
	t.check_eq(_unit(r, modify).children.size(), 0, "the modifier unit has no children at all")
	t.check(_noted(r["plan"].notes, "'NestedField'"),
		"the dead node is named (IX22): %s" % str(r["plan"].notes))
	t.check(_noted(r["plan"].notes, "modifier"),
		"with the parent kind that made it unreachable")
	# Under a hole, the same: the subtree is not scanned, and that is said out loud.
	var hole := TerrainHoleNode.new()
	hole.size = Vector3(6, 6, 6)
	var under_hole := _hard_field(9.0, 40.0)
	under_hole.name = "UnderHole"
	hole.add_child(under_hole)
	var gen2 := build(make_generator(), [hole])
	t.check_eq(int(gen2.get_diagnostics()["counters"].get("plan_unreachable_node", 0)), 1,
		"the hole's dead child is counted too")
	var r2 := _recompose(gen2)
	t.check_almost_eq(_h(gen2, 0, 0), 0.0, "nothing else is left: the nested 9 m field could not compose")
	t.check_eq(r2["plan"].unit_count, 0, "no unit was made for the hole's subtree")
	t.check_eq(r2["plan"].holes.size(), 1, "the hole itself still punches")
	t.check(_unit(r2, under_hole) == null, "and the nested field is invisible to the plan")
	t.check(_noted(r2["plan"].notes, "'UnderHole'") and _noted(r2["plan"].notes, "hole"),
		"and the hole names what it dropped: %s" % str(r2["plan"].notes))

## X2-24 (cap row) — the group's cap members: `strength` (export_range 0..2) and `blend_mode`.
##
## Binding: the range is an INSPECTOR hint, not a clamp — a strength of 4 composes 4x the child, and
## that stays. What does NOT stay is the silent accept of a value the composer cannot express: an
## out-of-enum `blend_mode` used to reach `Composer.blend_value`, whose `match` falls through to
## `t + h * ws` (i.e. it silently became ADD, no warning, no fallback), while `TerrainFieldNode.
## domain_kind` warns and falls back to REGION. The group now does the same: validate in the setter
## (a hand-edited `.tscn` goes through it on load), warn once per (node, member) and fall back to the
## documented default. A negative or non-finite `strength` is that same case — a negative weight
## blends NOTHING (the blend skips `ws <= 0`) and NaN poisons the whole map.
## Broken shape: the strength is clamped to the hint (a strength of 4 would compose 2x), or an
## out-of-range member composes nothing / silently like ADD instead of falling back with a warning.
func test_x2_24_group_caps_strength_and_blend_mode_are_hints_not_clamps() -> void:
	var group := TerrainFieldGroup.new()
	group.name = "Group"
	var child := _hard_field(10.0, 20.0)
	group.add_child(child)
	var gen := build(make_generator(), [group])
	for strength in [1.0, 2.0, 4.0]:
		group.strength = strength
		gen.rebuild_now()
		t.check_almost_eq(group.strength, strength, "the setter stores strength %.1f beyond the 0..2 hint" % strength)
		t.check_almost_eq(_h(gen, 0, 0), 10.0 * strength,
			"and the composer honours it: %.1f x 10 m" % strength)
	group.strength = 1.0
	group.blend_mode = TerrainTypes.BlendMode.ADD
	gen.rebuild_now()
	var plain := _h(gen, 0, 0)
	group.blend_mode = 99  # outside TerrainTypes.BlendMode
	gen.rebuild_now()
	t.check_eq(int(group.blend_mode), int(TerrainTypes.BlendMode.ADD),
		"an out-of-enum blend_mode falls back to the documented default (ADD) instead of being stored")
	t.check_almost_eq(_h(gen, 0, 0), plain, "and the composed height is the fallback's, not a silent coincidence")
	var notes: Dictionary = TerrainFieldGroup.validation_notes().get(group.get_instance_id(), {})
	t.check(notes.has("blend_mode"), "the fallback is reported, not silent (IX34): %s" % str(notes))
	t.check(String(notes.get("blend_mode", "")).contains("99"),
		"naming the value it saw: %s" % str(notes.get("blend_mode", "")))
	# Once per (node, member): assigning the same bad value again re-reports nothing.
	var before_size: int = notes.size()
	group.blend_mode = 99
	t.check_eq(TerrainFieldGroup.validation_notes().get(group.get_instance_id(), {}).size(), before_size,
		"a second assignment of the same bad value adds no note (warn once)")
	# `strength` keeps its range as a hint but falls back where the composer cannot express the value.
	group.blend_mode = TerrainTypes.BlendMode.ADD
	group.strength = -1.0
	gen.rebuild_now()
	t.check_almost_eq(group.strength, 1.0, "a negative strength falls back to the default 1.0")
	t.check_almost_eq(_h(gen, 0, 0), 10.0,
		"so the group composes its child instead of silently blending nothing (a negative weight is skipped)")
	group.strength = NAN
	t.check_almost_eq(group.strength, 1.0, "and a NaN strength falls back too")
	t.check(TerrainFieldGroup.validation_notes().get(group.get_instance_id(), {}).has("strength"),
		"both are reported: %s" % str(TerrainFieldGroup.validation_notes().get(group.get_instance_id(), {})))
	# The cap is a hint on the CHILD's strength too: nothing clamps an authored 4.
	group.blend_mode = TerrainTypes.BlendMode.ADD
	child.strength = 4.0
	gen.rebuild_now()
	t.check_almost_eq(child.strength, 4.0, "a child field's strength is not clamped to its hint either")
	t.check_almost_eq(_h(gen, 0, 0), 40.0, "and 4 x 10 m reaches the composite")

## X2-25 (capability, IX23) — a group mask gates the whole composite against the REAL height.
##
## Binding: `TerrainFieldGroup.mask` is evaluated over the group's composite footprint against the
## map the group is about to modify (the enclosing composite: the current height state, not a
## constant) and multiplies the group's coverage. Measured against the unmasked control in the same
## scene, never against a constant.
## Broken shape: the group mask is evaluated against the group's own composite (a mask that should
## read the terrain sees the group's own 0 m plane), or it narrows the child's weight instead of the
## composite's coverage (the two differ as soon as the group has more than one child).
func test_x2_25_a_group_mask_gates_the_composite_against_the_current_height() -> void:
	# Control: the same group without a mask.
	var g_plain := TerrainFieldGroup.new()
	g_plain.add_child(_hard_field(10.0, 40.0))
	var gen_plain := build(make_generator(), [g_plain])
	t.check_almost_eq(_h(gen_plain, 0, 0), 10.0, "control: the grouped field composes 10 m")
	var r_plain := _recompose(gen_plain)
	t.check_almost_eq(_w(r_plain, g_plain, 0, 0), 1.0, "control: the group's coverage is 1")
	# Half: a mask at strength 0.5 on the same group halves the composed height.
	var g_half := TerrainFieldGroup.new()
	g_half.add_child(_hard_field(10.0, 40.0))
	var half := _rect_mask(Vector2(40, 40))
	half.strength = 0.5
	g_half.mask = half
	var gen_half := build(make_generator(), [g_half])
	t.check_almost_eq(_h(gen_half, 0, 0), 0.5 * _h(gen_plain, 0, 0),
		"a strength-0.5 group mask halves the height the unmasked control composed")
	t.check_almost_eq(_w(_recompose(gen_half), g_half, 0, 0), 0.5, "and the group's coverage is the mask value")
	# An elevation mask reads the state the group is about to modify: on a 5 m base a mask for
	# [0, 2] m blocks the group, one for [4, 6] m passes it — and neither value comes from the
	# group's own composite (which is 0 before it is composed).
	var base := _whole(5.0)
	var g_elev := TerrainFieldGroup.new()
	g_elev.add_child(_hard_field(10.0, 40.0))
	var elev := TerrainMaskElevation.new()
	elev.min_height = 0.0
	elev.max_height = 2.0
	elev.softness = 0.0
	g_elev.mask = elev
	var gen_elev := build(make_generator(), [base, g_elev])
	t.check_almost_eq(_h(gen_elev, 0, 0), 5.0,
		"an elevation mask for 0..2 m reads the 5 m composite under the group, so it blocks it")
	elev.min_height = 4.0
	elev.max_height = 6.0
	gen_elev.rebuild_now()
	t.check_almost_eq(_h(gen_elev, 0, 0), 15.0, "inside the band the same group composes its 10 m on top")
	t.check_almost_eq(_w(_recompose(gen_elev), g_elev, 0, 0), 1.0, "coverage 1 inside the band")
