extends "res://addons/terrainy/tests/framework/test_case.gd"

## Deep regression case for the scene-tree composition semantics (card R2).
##
## Pins the group/composable contract: TerrainFieldGroup (scope, blend_mode, strength),
## TerrainComposableNode (enabled, space), child-scope membership, group-as-one-feature
## (the double-blend regression), modifier order under a group, influence-bounds union,
## nested groups, holes/scatter ignoring `space`, and the invalidation chain.
##
## Every assertion reads an observable: composed height, plan contents, chunk image
## hashes, or the composed map's byte hash. Assign-and-read-back is never enough.

const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")

# --- helpers ---------------------------------------------------------------------------------

## Flat-topped region field (no domain falloff): weight is exactly 1 inside the footprint
## and 0 outside it, so blend arithmetic can be asserted exactly.
func _flat(height: float, size: Vector2, pos: Vector3 = Vector3.ZERO) -> TerrainFieldNode:
	var f := make_field(height, size, pos)
	f.domain_falloff = null
	return f

## Whole-terrain field (weight 1 everywhere): the composite datum of these scenes.
func _global(height: float) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
	f.profile_height = height
	f.domain_falloff = null
	return f

## Snapshot of the whole composed FORMAT_RF map: the bit-identical oracle (copied, because a
## later compose replaces the generator's map and paint pastes into it in place).
func _map_data(gen: TerrainGenerator) -> PackedFloat32Array:
	return gen.get_final_map().data.duplicate()

## Number of samples that differ between two composed maps (0 = bit-identical).
func _map_difference(a: PackedFloat32Array, b: PackedFloat32Array) -> int:
	if a.size() != b.size():
		return maxi(a.size(), b.size())
	var n := 0
	for i in a.size():
		if a[i] != b[i]:
			n += 1
	return n

func _count_kind(gen: TerrainGenerator, kind: int) -> int:
	var n := 0
	for unit in gen.get_plan().all_units():
		if unit.kind == kind:
			n += 1
	return n

func _root_unit_ids(gen: TerrainGenerator) -> Array:
	var out: Array = []
	for unit in gen.get_plan().root.children:
		out.append(unit.node_id)
	return out

## key -> image hash of every chunk, i.e. "which chunks changed" between two rebuilds.
func _chunk_hashes(gen: TerrainGenerator) -> Dictionary:
	var out: Dictionary = {}
	for chunk in gen.get_chunk_manager().chunks.values():
		out[chunk.key] = chunk.image_hash
	return out

func _changed_chunk_keys(before: Dictionary, gen: TerrainGenerator) -> Array:
	var out: Array = []
	for chunk in gen.get_chunk_manager().chunks.values():
		if before.get(chunk.key, -1) != chunk.image_hash:
			out.append(chunk.key)
	return out

func _usage_of(node: Node, property_name: String) -> int:
	for entry in node.get_property_list():
		if entry["name"] == property_name:
			return int(entry["usage"])
	return -1

# --- TerrainFieldGroup.scope ------------------------------------------------------------------

## Default is CONTRIBUTE (the group blends into the enclosing composite); INDEPENDENT removes
## it from the outer composite, and switching back reproduces the terrain bit for bit.
func test_group_scope_default_contribute_and_independent_toggle() -> void:
	var base := _global(3.0)
	var group := TerrainFieldGroup.new()
	group.add_child(_flat(4.0, Vector2(20, 20)))
	t.check_eq(group.scope, TerrainTypes.Scope.CONTRIBUTE, "scope default is CONTRIBUTE")
	var gen := build(make_generator(), [base, group])
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "default: the group contributes its composite (3 + 4)")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 1, "the plan holds one group unit")
	var contribute_map: PackedFloat32Array = _map_data(gen)
	# Changed value.
	group.scope = TerrainTypes.Scope.INDEPENDENT
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "INDEPENDENT: the group is left out of the composite")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 0,
		"INDEPENDENT: not a unit of the plan at all")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.FIELD), 1,
		"INDEPENDENT: its children are not planned either")
	t.check(_map_difference(contribute_map, _map_data(gen)) > 0,
		"the exclusion changes the composed map")
	# Back to the default (extreme of the two-value enum).
	group.scope = TerrainTypes.Scope.CONTRIBUTE
	gen.rebuild_now()
	t.check_eq(_map_difference(contribute_map, _map_data(gen)), 0,
		"CONTRIBUTE again: every sample restored bit-identically")

## The card's `scope` contract mentions AUTO / explicit bounds and a revision-keyed union rect.
## The implemented enum has two values and no bounds mode; the influence rect is recomputed on
## every call instead (field_group.gd:31-40). Positives are asserted, the missing contract is
## recorded as a known gap rather than a red test.
func test_group_scope_has_no_auto_or_bounds_mode() -> void:
	var keys: Array = TerrainTypes.Scope.keys()
	t.check_eq(keys.size(), 2, "scope is a two-value enum: %s" % str(keys))
	t.check_eq(int(TerrainTypes.Scope.CONTRIBUTE), 0, "CONTRIBUTE is the storage-compatible 0")
	t.check_eq(int(TerrainTypes.Scope.INDEPENDENT), 1, "INDEPENDENT is 1")
	var group := TerrainFieldGroup.new()
	t.check(not group.has_method("mark_dirty"), "a group has no mark_dirty() of its own")
	t.check(not group.has_signal("parameters_changed"), "a group re-emits no parameters_changed")
	t.skip("KNOWN GAP: card claims Scope.AUTO + explicit bounds and a revision-keyed AUTO union rect; "
		+ "only CONTRIBUTE/INDEPENDENT exist and get_influence_bounds() is recomputed per call")

# --- TerrainFieldGroup.blend_mode -------------------------------------------------------------

## All seven modes of the group blend, against the exact blend_value() formula
## (t = enclosing composite 5, h = group composite 10, ws = 1 inside the child's coverage).
func test_group_blend_mode_per_mode_value() -> void:
	var expected := {
		TerrainTypes.BlendMode.ADD: 15.0,        # 5 + 10
		TerrainTypes.BlendMode.SUBTRACT: -5.0,   # 5 - 10
		TerrainTypes.BlendMode.MAX: 10.0,        # max(5, 10)
		TerrainTypes.BlendMode.MIN: 5.0,         # min(5, 10)
		TerrainTypes.BlendMode.MULTIPLY: 55.0,   # 5 * (1 + 10)
		TerrainTypes.BlendMode.AVERAGE: 7.5,     # (5 + 10) / 2
		TerrainTypes.BlendMode.REPLACE: 10.0,    # the composite replaces the terrain
	}
	for mode in expected.keys():
		var base := _global(5.0)
		var group := TerrainFieldGroup.new()
		group.blend_mode = mode
		group.add_child(_flat(10.0, Vector2(20, 20)))
		var gen := build(make_generator(), [base, group])
		var label: String = TerrainTypes.BlendMode.keys()[mode]
		t.check_almost_eq(h_at(gen, 0, 0), expected[mode], "%s: group composite blended into 5" % label)
		t.check_almost_eq(h_at(gen, 20, 0), 5.0,
			"%s: outside the children's coverage the terrain is untouched" % label)

# --- TerrainFieldGroup.strength ---------------------------------------------------------------

## strength scales the group as ONE unit (weights * strength), per mode.
func test_group_strength_scales_the_composite() -> void:
	var base := _global(5.0)
	var group := TerrainFieldGroup.new()
	group.add_child(_flat(10.0, Vector2(20, 20)))
	t.check_almost_eq(group.strength, 1.0, "strength default is 1.0")
	var gen := build(make_generator(), [base, group])
	t.check_almost_eq(h_at(gen, 0, 0), 15.0, "strength 1.0: full composite (5 + 10)")
	group.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "strength 0.5: half of the composite (5 + 5)")
	group.strength = 0.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 5.0, "strength 0.0: the group has no effect")
	group.strength = 2.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 25.0, "strength 2.0 (export_range maximum): double (5 + 20)")
	# API-only: the export_range hint is editor-side only, the setter does not clamp.
	group.strength = 5.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 55.0, "strength 5.0 set from code: scale is not clamped")
	group.strength = -1.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 15.0,
		"negative strength: the setter refuses it (the blend would skip every sample, i.e. silently compose nothing) and falls back to the default 1.0")
	t.check(TerrainFieldGroup.validation_notes().has(group.get_instance_id()),
		"and reports the fallback once (IX34)")
	group.strength = 1.0
	gen.rebuild_now()
	# A target mode is lerped by the scaled weight, so strength is not just an ADD scale.
	group.blend_mode = TerrainTypes.BlendMode.REPLACE
	group.strength = 1.0
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0, "REPLACE at strength 1.0")
	group.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 7.5, "REPLACE at strength 0.5 lerps half way (5 + 5 * 0.5)")

## A group at strength 0 must leave the composed map bit-identical to a scene without it.
func test_group_strength_zero_is_bit_identical_to_no_group() -> void:
	var plain := build(make_generator(), [_global(6.0)])
	var reference: PackedFloat32Array = _map_data(plain)
	var base := _global(6.0)
	var group := TerrainFieldGroup.new()
	group.strength = 0.0
	group.add_child(_flat(9.0, Vector2(24, 24)))
	var gen := build(make_generator(), [base, group])
	t.check_eq(_map_difference(reference, _map_data(gen)), 0,
		"strength 0.0: composed map identical to the group-less scene")
	group.strength = 1.0
	gen.rebuild_now()
	t.check(_map_difference(reference, _map_data(gen)) > 0, "strength 1.0: the group now changes the map")

# --- group-as-one-feature / no double blend ---------------------------------------------------

## The classic regression: a group's CONTRIBUTE children compose into the group composite and
## enter the terrain as ONE unit — the children are not planned as independent features (the root
## unit ids and the kind counts below pin that), so the group's blend mode meets the terrain once.
##
## Which value that one blend carries depends on the group's mode: a delta group ADDS the children's
## weighted deltas, a target-mode group combines their LEVELS by its own rule (AVERAGE: the mean,
## MAX/MIN: the extreme, REPLACE: the last child with its own weight). Two overlapping children of
## 4 m and 6 m therefore reach a REPLACE / MAX group as 6 (one level, the group's rule) rather than
## 10 (their sum) — the sum is what a delta group is for.
func test_group_composes_children_as_one_feature() -> void:
	var base := _global(5.0)
	var group := TerrainFieldGroup.new()
	group.blend_mode = TerrainTypes.BlendMode.REPLACE
	var a := _flat(4.0, Vector2(20, 20), Vector3(-3, 0, 0))
	var b := _flat(6.0, Vector2(20, 20), Vector3(3, 0, 0))
	group.add_child(a)
	group.add_child(b)
	var gen := build(make_generator(), [base, group])
	t.check_almost_eq(h_at(gen, 0, 0), 6.0,
		"overlap: REPLACE keeps the last child's level (6) and replaces the terrain with it ONCE")
	t.check_almost_eq(h_at(gen, -9, 0), 4.0, "only child a covers this point: 4")
	t.check_almost_eq(h_at(gen, 9, 0), 6.0, "only child b covers this point: 6")
	t.check_eq(_root_unit_ids(gen).size(), 2, "the group is a top-level feature beside the base")
	t.check(_root_unit_ids(gen).has(group.get_instance_id()), "the group itself sits at the root")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 1, "one group unit")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.FIELD), 3, "base + two contributing children")
	t.check(not _root_unit_ids(gen).has(a.get_instance_id()), "child a is not an independent feature")
	t.check(not _root_unit_ids(gen).has(b.get_instance_id()), "child b is not an independent feature")
	# Second, independent observation with a non-additive mode: MAX keeps each child's absolute
	# level, so the composite is the extreme of 4 and 6 — and still lands on the terrain once.
	group.blend_mode = TerrainTypes.BlendMode.MAX
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 6.0, "MAX takes the extreme level (6), not the sum (10)")
	# ...and the group as ONE unit is what makes the strength reach the children together.
	group.blend_mode = TerrainTypes.BlendMode.ADD
	group.strength = 0.5
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 10.0,
		"as a delta group the children's deltas sum (4 + 6) and the group's 0.5 halves them: 5 + 5")

# --- modifier order under a group -------------------------------------------------------------

## Modifier children of a group apply in strict scene order to the group's composite.
## clamp(max 8) then remap(0..32 -> 0..64) of a composite of 10 gives 16; reversed it gives 8.
func test_modifier_children_under_group_apply_in_scene_order() -> void:
	var group := TerrainFieldGroup.new()
	group.add_child(_flat(10.0, Vector2(20, 20)))
	var clamp_mod := TerrainClampModifier.new()
	clamp_mod.use_min = false
	clamp_mod.max_height = 8.0
	var remap := TerrainRemapModifier.new()
	remap.input_min = 0.0
	remap.input_max = 32.0
	remap.output_min = 0.0
	remap.output_max = 64.0
	group.add_child(clamp_mod)
	group.add_child(remap)
	var gen := build(make_generator(), [group])
	t.check_almost_eq(h_at(gen, 0, 0), 16.0, "clamp (10 -> 8) then remap (*2) = 16")
	group.move_child(clamp_mod, group.get_child_count() - 1)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 8.0, "reversed: remap (10 -> 20) then clamp (max 8) = 8")
	t.check_almost_eq(h_at(gen, 20, 0), 0.0,
		"modifiers stay inside the group composite: nothing outside the children's coverage")
	group.move_child(clamp_mod, 1)
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 16.0, "order restored: 16 again")

# --- nested groups ----------------------------------------------------------------------------

## Three levels of groups must compose once each: every level adds its delta, none re-applies
## the level below (which would compound 2 m into 4 or 8).
func test_three_level_group_nesting_composes_once() -> void:
	var base := _global(1.0)
	var inner_field := _flat(2.0, Vector2(20, 20))
	var level3 := TerrainFieldGroup.new()
	level3.add_child(inner_field)
	var level2 := TerrainFieldGroup.new()
	level2.add_child(level3)
	var level1 := TerrainFieldGroup.new()
	level1.add_child(level2)
	var gen := build(make_generator(), [base, level1])
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "1 (base) + 2 composed up through three groups, once")
	t.check_almost_eq(h_at(gen, 25, 0), 1.0, "outside the innermost coverage only the base remains")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 3, "three group units in the plan")
	var weights: Dictionary = gen.get_unit_weights()
	for g in [level1, level2, level3]:
		t.check(weights.has(g.get_instance_id()), "group %s was composed (weight map recorded)" % g.name)
	# Middle level disabled: everything below it drops out with its subtree.
	level2.enabled = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 1.0, "disabled middle group drops the whole chain")
	level2.enabled = true
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "re-enabled: 3 again")

# --- TerrainComposableNode.enabled ------------------------------------------------------------

## enabled = false removes a node and its subtree from the plan and from the composed map;
## re-enabling restores the heights bit-identically.
func test_enabled_false_drops_subtree_and_reenable_restores_bit_identical() -> void:
	var base := _global(3.0)
	var group := TerrainFieldGroup.new()
	var child := _flat(4.0, Vector2(20, 20))
	group.add_child(child)
	var other := _flat(2.0, Vector2(10, 10), Vector3(20, 0, 20))
	t.check_eq(group.enabled, true, "enabled default is true")
	var gen := build(make_generator(), [base, group, other])
	var reference: PackedFloat32Array = _map_data(gen)
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "baseline: 3 + 4")
	group.enabled = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "disabled group: its contribution is gone")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 0, "disabled group is not planned")
	t.check(not gen.get_plan().structure.has(child.get_instance_id()),
		"the child of a disabled group is not planned either")
	t.check_almost_eq(h_at(gen, 20, 20), 5.0, "the sibling feature keeps working")
	group.enabled = true
	gen.rebuild_now()
	t.check_eq(_map_difference(reference, _map_data(gen)), 0,
		"re-enabled: composed map restored bit-identically")
	# Disabling the group's only child empties the group composite instead of the whole group.
	child.enabled = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "disabled child: the group composes to nothing")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 1, "the group itself is still planned")
	t.check(not gen.get_plan().structure.has(child.get_instance_id()), "the child dropped out")
	child.enabled = true
	gen.rebuild_now()
	t.check_eq(_map_difference(reference, _map_data(gen)), 0, "child re-enabled: bit-identical again")

## A group whose only child is disabled must contribute nothing at all - not an empty
## full-grid composite blended with coverage 1 (which would REPLACE everything with 0).
func test_group_with_only_a_disabled_child_contributes_nothing() -> void:
	for mode in [TerrainTypes.BlendMode.ADD, TerrainTypes.BlendMode.REPLACE, TerrainTypes.BlendMode.MIN]:
		var base := _global(6.0)
		var group := TerrainFieldGroup.new()
		group.blend_mode = mode
		var child := _flat(2.0, Vector2(20, 20))
		child.enabled = false
		group.add_child(child)
		var gen := build(make_generator(), [base, group])
		var label: String = TerrainTypes.BlendMode.keys()[mode]
		for probe in [Vector2(0, 0), Vector2(10, 0), Vector2(-20, 15)]:
			t.check_almost_eq(h_at(gen, probe.x, probe.y), 6.0,
				"%s: no child coverage, terrain untouched at %s" % [label, str(probe)])

# --- TerrainComposableNode.space --------------------------------------------------------------

## LOCAL reads the direct parent unit's map, GROUP the nearest group composite, GLOBAL the
## finished terrain in the post pass. The scene is built so all three disagree at one probe:
## base 3, parent field (+10) at x = -20, its child bump (+6), then a MAX 8 plateau at the origin.
##   LOCAL  -> the bump is clipped to the parent's footprint  -> max(3, 8) = 8
##   GROUP  -> the bump acts on the running composite (3+6=9) -> max(9, 8) = 9
##   GLOBAL -> the plateau lands first, the bump adds on top -> 8 + 6 = 14
func test_space_local_group_global_select_the_blend_target() -> void:
	var expected := {
		TerrainTypes.Space.LOCAL: 8.0,
		TerrainTypes.Space.GROUP: 9.0,
		TerrainTypes.Space.GLOBAL: 14.0,
	}
	for space in expected.keys():
		var base := _global(3.0)
		var parent := _flat(10.0, Vector2(20, 20), Vector3(-20, 0, 0))
		var bump := _flat(6.0, Vector2(60, 60))
		bump.space = space
		parent.add_child(bump)
		var plateau := _flat(8.0, Vector2(12, 12))
		plateau.blend_mode = TerrainTypes.BlendMode.MAX
		var gen := build(make_generator(), [base, parent, plateau])
		var label: String = TerrainTypes.Space.keys()[space]
		t.check_almost_eq(h_at(gen, 0, 0), expected[space], "%s: probe at the origin" % label)
		t.check_almost_eq(h_at(gen, -20, 0), 19.0,
			"%s: inside parent and bump both spaces agree (3 + 10 + 6)" % label)
		var post_count: int = gen.get_plan().post.size()
		t.check_eq(post_count, 1 if space == TerrainTypes.Space.GLOBAL else 0,
			"%s: post-compose section size" % label)
		if post_count == 1:
			t.check_eq(gen.get_plan().post[0].node_id, bump.get_instance_id(),
				"GLOBAL: the bump is the hoisted post unit")

## Holes and scatter nodes are not composition units: PlanBuilder drops SCATTER and registers
## HOLE before reading `space`, so the value cannot change the plan or the heights.
func test_hole_and_scatter_ignore_space() -> void:
	var shapes: Array = []
	for space in [TerrainTypes.Space.LOCAL, TerrainTypes.Space.GROUP, TerrainTypes.Space.GLOBAL]:
		var base := _global(2.0)
		var hole := TerrainHoleNode.new()
		hole.position = Vector3(0, 40, 0)
		hole.space = space
		var scatter := TerrainScatterNode.new()
		scatter.position = Vector3(8, 0, 8)
		scatter.space = space
		var gen := build(make_generator(), [base, hole, scatter])
		shapes.append({
			"label": TerrainTypes.Space.keys()[space],
			"holes": gen.get_plan().holes.size(),
			"units": gen.get_plan().unit_count,
			"post": gen.get_plan().post.size(),
			"hole_id": gen.get_plan().structure.has(hole.get_instance_id()),
			"scatter_id": gen.get_plan().structure.has(scatter.get_instance_id()),
			"height": h_at(gen, 0, 0),
		})
		# The inspector hides the property but keeps it for storage compatibility.
		var hole_usage: int = _usage_of(hole, "space")
		var scatter_usage: int = _usage_of(scatter, "space")
		t.check((hole_usage & PROPERTY_USAGE_EDITOR) == 0, "hole: space is not in the inspector")
		t.check((hole_usage & PROPERTY_USAGE_STORAGE) != 0, "hole: space is still stored")
		t.check((scatter_usage & PROPERTY_USAGE_EDITOR) == 0, "scatter: space is not in the inspector")
		t.check((_usage_of(base, "space") & PROPERTY_USAGE_EDITOR) != 0,
			"control: a field keeps its space export in the inspector")
	var first: Dictionary = shapes[0]
	for entry in shapes:
		t.check_eq(entry["holes"], 1, "%s: the hole is registered once" % entry["label"])
		t.check_eq(entry["units"], 1, "%s: only the base field is a unit" % entry["label"])
		t.check_eq(entry["post"], 0, "%s: nothing is hoisted" % entry["label"])
		t.check_eq(entry["hole_id"], true, "%s: hole id present in the plan structure" % entry["label"])
		t.check_eq(entry["scatter_id"], false, "%s: scatter is never a plan unit" % entry["label"])
		t.check_almost_eq(entry["height"], 2.0, "%s: heights unchanged" % entry["label"])
		t.check_eq(entry["units"], first["units"], "%s: unit count matches the other spaces" % entry["label"])

# --- influence rect (claim 4, the part that IS implemented) -----------------------------------

## The group's influence rect is the live union of its children's bounds: it grows when a child
## is added or moved and shrinks when a child is removed - without a rebuild, because the union
## is recomputed on every call.
func test_group_influence_bounds_union_grow_move_shrink() -> void:
	var base := _global(2.0)
	var group := TerrainFieldGroup.new()
	var a := _flat(4.0, Vector2(20, 20), Vector3(-20, 0, 0))
	group.add_child(a)
	var gen := build(make_generator(), [base, group])
	t.check_almost_eq(group.get_influence_bounds().size.x, 20.0, "one child: bounds = the child's 20 m")
	t.check_almost_eq(group.get_influence_bounds().position.x, -30.0, "one child: starts at -30")
	var b := _flat(6.0, Vector2(20, 20), Vector3(20, 0, 0))
	group.add_child(b)
	var grown: Rect2 = group.get_influence_bounds()
	t.check_almost_eq(grown.size.x, 60.0, "adding a child grows the union to 60 m (no rebuild yet)")
	t.check_almost_eq(grown.position.x, -30.0, "union start is unchanged")
	b.position = Vector3(30, 0, 0)
	var moved: Rect2 = group.get_influence_bounds()
	t.check_almost_eq(moved.size.x, 70.0, "moving a child grows the union to 70 m")
	t.check_almost_eq(moved.end.x, 40.0, "union end follows the moved child")
	# The plan consumes the same rect (dirty bookkeeping / gizmos read unit.bounds).
	gen.rebuild_now()
	var unit = gen.get_plan().find_unit(group.get_instance_id())
	t.check(unit != null, "the group is a plan unit")
	if unit != null:
		t.check_almost_eq(unit.bounds.size.x, 70.0, "plan unit bounds = the union")
	group.remove_child(b)
	t.check_almost_eq(group.get_influence_bounds().size.x, 20.0, "removing the child shrinks the union")
	# An unbounded child makes the rect the whole terrain.
	var whole := _global(1.0)
	group.add_child(whole)
	gen.rebuild_now()
	var wide: Rect2 = group.get_influence_bounds()
	var terrain_rect: Rect2 = gen.get_terrain_world_rect()
	t.check_almost_eq(wide.size.x, terrain_rect.size.x, "unbounded child: the rect is the whole terrain")
	t.check_almost_eq(wide.size.y, terrain_rect.size.y, "unbounded child: in both axes")

# --- invalidation chain -----------------------------------------------------------------------

## A child edit must reach the terrain through the generator's notification path: one rebuild,
## a real recompose (not the reused-signature shortcut), new heights, and a dirty-chunk set
## bounded by the region that actually changed.
func test_child_edit_invalidates_through_the_generator() -> void:
	var base := _global(2.0)
	var group := TerrainFieldGroup.new()
	var child := _flat(4.0, Vector2(12, 12), Vector3(-20, 0, 0))
	group.add_child(child)
	var far := _flat(1.0, Vector2(8, 8), Vector3(24, 0, 24))
	var gen := build(make_generator(), [base, group, far])
	var id_before: int = gen.get_diagnostics()["rebuild_id"]
	var reused_before: int = int(gen.get_diagnostics()["counters"].get("compose_reused", 0))
	var group_revision_before: int = group.revision
	var hashes_before: Dictionary = _chunk_hashes(gen)
	var total_chunks: int = gen.get_chunk_manager().chunks.size()
	t.check(total_chunks > 1, "scene has more than one chunk (%d)" % total_chunks)
	# Edit the child; do NOT call rebuild_now: the node's own setter has to request the rebuild.
	child.profile_height = 9.0
	t.check(settle(gen), "the requested rebuild settles")
	var diag: Dictionary = gen.get_diagnostics()
	t.check_eq(int(diag["rebuild_id"]), id_before + 1, "exactly one rebuild for one child edit")
	t.check_eq(int(diag["counters"].get("compose_reused", 0)), reused_before,
		"the compose was not reused: the group's composite really recomposed")
	t.check_almost_eq(h_at(gen, -20, 0), 11.0, "new height at the child (2 + 9)")
	t.check_almost_eq(h_at(gen, 24, 24), 3.0, "the untouched sibling keeps its height")
	var changed: Array = _changed_chunk_keys(hashes_before, gen)
	t.check(changed.size() > 0, "at least one chunk was rebuilt")
	t.check(changed.size() < total_chunks,
		"the dirty set is bounded by the edit (%d of %d chunks)" % [changed.size(), total_chunks])
	var edited_samples: Rect2i = gen.get_state().grid.rect_for_world(child.get_influence_bounds(), 1)
	var spill := 0
	for chunk in gen.get_chunk_manager().chunks.values():
		if not changed.has(chunk.key):
			continue
		if not chunk.sample_rect.intersects(edited_samples):
			spill += 1
	t.check_eq(spill, 0, "every rebuilt chunk overlaps the edited region")
	# The group itself is not signalled: the chain is generator-level.
	t.check_eq(group.revision, group_revision_before, "the group's own revision is unchanged")
	t.skip("KNOWN GAP: the claimed chain (group mark_dirty() + parameters_changed re-emit + "
		+ "group-bounds dirty marking) is not implemented; a child edit calls "
		+ "notify_node_changed -> _request_rebuild (terrain_generator.gd:553) and the dirty set "
		+ "comes from per-chunk image hashes, not from the group's bounds")

# --- further composition-semantics edges ------------------------------------------------------

## A GLOBAL-space child of a group is hoisted out of the group and runs in the post pass. It must
## not be composed into the group composite as well - that would double it (15 instead of 9).
func test_global_child_inside_a_group_is_not_composed_twice() -> void:
	var group := TerrainFieldGroup.new()
	var local_child := _flat(3.0, Vector2(20, 20))
	group.add_child(local_child)
	var bump := _flat(6.0, Vector2(40, 40))
	bump.space = TerrainTypes.Space.GLOBAL
	group.add_child(bump)
	var gen := build(make_generator(), [group])
	t.check_almost_eq(h_at(gen, 0, 0), 9.0,
		"3 from the group composite + 6 from the single post pass (a double compose gives 15)")
	t.check_almost_eq(h_at(gen, 15, 0), 6.0, "outside the group's own child only the post bump acts")
	t.check_eq(gen.get_plan().post.size(), 1, "exactly one post-compose unit")
	if gen.get_plan().post.size() == 1:
		t.check_eq(gen.get_plan().post[0].node_id, bump.get_instance_id(), "the bump is the post unit")
	var group_unit = gen.get_plan().find_unit(group.get_instance_id())
	t.check(group_unit != null, "the group is planned")
	if group_unit != null:
		t.check_eq(group_unit.children.size(), 1,
			"the hoisted child is not also a child of the group unit")

## Visibility is part of the composition contract: a hidden node drops out exactly like a
## disabled one (PlanBuilder checks enabled AND visible).
func test_hidden_group_and_child_behave_like_disabled() -> void:
	var base := _global(3.0)
	var group := TerrainFieldGroup.new()
	var child := _flat(4.0, Vector2(20, 20))
	group.add_child(child)
	var gen := build(make_generator(), [base, group])
	var reference: PackedFloat32Array = _map_data(gen)
	t.check_almost_eq(h_at(gen, 0, 0), 7.0, "baseline: 3 + 4")
	group.visible = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "hidden group: excluded from the composite")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 0, "hidden group: not planned")
	group.visible = true
	gen.rebuild_now()
	t.check_eq(_map_difference(reference, _map_data(gen)), 0, "visible again: bit-identical")
	child.visible = false
	gen.rebuild_now()
	t.check_almost_eq(h_at(gen, 0, 0), 3.0, "hidden child: the group composes to nothing")
	t.check_eq(_count_kind(gen, CompositionPlan.UnitKind.GROUP), 1, "the group itself stays planned")
	child.visible = true
	gen.rebuild_now()
	t.check_eq(_map_difference(reference, _map_data(gen)), 0, "child visible again: bit-identical")

## `space` on the group itself picks its blend target, like any other unit: LOCAL writes into
## the parent field's own map (clipped to that field), GROUP into the running composite.
func test_space_on_the_group_unit_selects_its_blend_target() -> void:
	var expected := {
		TerrainTypes.Space.LOCAL: 2.0,
		TerrainTypes.Space.GROUP: 7.0,
	}
	for space in expected.keys():
		var base := _global(2.0)
		var parent := _flat(10.0, Vector2(20, 20), Vector3(-20, 0, 0))
		var group := TerrainFieldGroup.new()
		group.space = space
		# Local position: the parent field already sits at x = -20, and a child inherits the
		# parent's transform (a child placed at (-20,0,0) would land at -40 in world space).
		group.add_child(_flat(5.0, Vector2(60, 60)))
		parent.add_child(group)
		var gen := build(make_generator(), [base, parent])
		var label: String = TerrainTypes.Space.keys()[space]
		t.check_almost_eq(h_at(gen, -20, 0), 17.0,
			"%s: inside the parent (2 + 10 + 5), both spaces agree" % label)
		t.check_almost_eq(h_at(gen, 0, 0), expected[space],
			"%s: outside the parent's footprint, at the origin" % label)
