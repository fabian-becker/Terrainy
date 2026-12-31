@tool
extends RefCounted

## Stage 1: scans a generator subtree into a [CompositionPlan] (main thread only).
##
## The scene tree is the composition structure. Plain Node3D containers are transparent; a hidden
## container and a disabled/hidden composable node drop out with their subtree; INDEPENDENT groups
## are skipped unless they are the preview-isolated node; Global-space units go to the post pass.
##
## A node the scan drops although the inspector shows it as part of the composition is never silent:
## the reason goes into [member CompositionPlan.notes], out as a warning naming the node, and into
## the generator's diagnostics as a counter (a hidden container, a composable node under a modifier
## or a hole, a contribution with no target layer).

const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const Signature = preload("res://addons/terrainy/gen/eval/signature.gd")

## [param context]: grid, generator, generator_xform, noise_seed, palette (Array, appended to
## for contribution-owned layers), owned_layers (Array of indices, appended), isolate (Node),
## paint_nodes (the generator's paint layers, skipped here) and paint_snapshots (their ready
## snapshots, in scene order). Paint arrives pre-snapshotted because this layer must not know the
## paint node type -- the generator owns paint and hands over plain data.
static func build(generator: Node, context: Dictionary) -> RefCounted:
	var plan := CompositionPlan.new()
	plan.paint_layers = context.get("paint_snapshots", [])
	var isolate: Node = context.get("isolate")
	if isolate != null and is_instance_valid(isolate) and generator.is_ancestor_of(isolate) and isolate is TerrainComposableNode:
		var unit = _make_unit(isolate, context, plan, true)
		if unit != null:
			unit.space = TerrainTypes.Space.GROUP
			plan.root.children.append(unit)
	else:
		plan.root.children = _build_children(generator, context, plan)
	var parts := PackedStringArray()
	for unit in plan.root.children:
		parts.append(unit.signature)
	parts.append("#post")
	for unit in plan.post:
		parts.append(unit.signature)
	plan.signature = "|".join(parts)
	return plan

static func _build_children(node: Node, context: Dictionary, plan) -> Array:
	var result: Array = []
	var paint_nodes: Array = context.get("paint_nodes", [])
	for child in node.get_children():
		if child in paint_nodes:
			continue
		if child is TerrainComposableNode:
			var unit = _make_unit(child, context, plan, false)
			if unit == null:
				continue
			if unit.space == TerrainTypes.Space.GLOBAL:
				continue  # already registered in plan.post
			result.append(unit)
		elif child is TerrainGenerator:
			continue  # a nested generator builds its own terrain from its own subtree
		elif child is Node3D and not (child is Path3D) and not (child is VisualInstance3D) and not (child is CollisionObject3D):
			# Organisational containers are transparent -- while they are visible. An invisible node
			# and everything below it are not drawn, and for a folder that is the only mute there is,
			# so the drop stays exactly as it was. It just is not silent any more (IX21).
			if child.visible:
				result.append_array(_build_children(child, context, plan))
			else:
				var dropped := _enabled_composables(child)
				if not dropped.is_empty():
					_note(plan, context, "plan_hidden_container",
						"'%s' is hidden, so the %d composable node%s inside it (%s) %s not composed: hiding a plain container drops its whole subtree. Show the container to compose %s again." % [
							child.name, dropped.size(), "" if dropped.size() == 1 else "s",
							_names_of(dropped), "is" if dropped.size() == 1 else "are",
							"it" if dropped.size() == 1 else "them"])
	return result

static func _make_unit(node: TerrainComposableNode, context: Dictionary, plan, forced: bool):
	if not node.enabled or not node.visible:
		return null
	var kind := node.get_unit_kind()
	match kind:
		CompositionPlan.UnitKind.HOLE:
			plan.holes.append(node.make_snapshot(context))
			plan.structure.append(node.get_instance_id())
			_note_unreachable(node, context, plan)
			return null
		CompositionPlan.UnitKind.SCATTER, -1:
			return null
	if kind == CompositionPlan.UnitKind.GROUP and node.scope == TerrainTypes.Scope.INDEPENDENT and not forced:
		return null
	var unit := CompositionPlan.Unit.new()
	unit.kind = kind
	unit.node_id = node.get_instance_id()
	unit.node_name = node.name
	unit.space = node.space
	unit.bounds = node.get_influence_bounds()
	plan.structure.append(unit.node_id)
	plan.unit_count += 1
	var own_sig := ""
	match kind:
		CompositionPlan.UnitKind.FIELD:
			unit.snap = node.make_snapshot(context)
			unit.blend_mode = node.blend_mode
			unit.strength = node.strength
			own_sig = unit.snap.signature
			if node.mask:
				unit.mask = _mask_snapshot(node, context)
				own_sig += "|mask:%s|%s" % [Signature.of_object(node.mask), unit.mask.signature]
			unit.contributions = _resolve_contributions(node, context, plan)
			own_sig += "|c:%s" % str(unit.contributions)
		CompositionPlan.UnitKind.MODIFIER:
			unit.snap = node.make_snapshot(context)
			own_sig = unit.snap.signature
		CompositionPlan.UnitKind.GROUP:
			unit.blend_mode = node.blend_mode
			unit.strength = node.strength
			own_sig = "group|%d|%s" % [node.blend_mode, var_to_str(node.strength)]
			# A group is gated as a whole: its mask multiplies the coverage of the composite it
			# blends, so its children's weights stay their own (the same snapshot a field takes).
			if node.mask:
				unit.mask = _mask_snapshot(node, context)
				own_sig += "|mask:%s|%s" % [Signature.of_object(node.mask), unit.mask.signature]
			# Its contributions claim from the group's OWN composite weight (the coverage the group's
			# blend spent), which the composer records under the group's id -- the same source a
			# field's claim reads.
			unit.contributions = _resolve_contributions(node, context, plan)
			own_sig += "|c:%s" % str(unit.contributions)
	# Global units register before their descendants so the post pass keeps scene pre-order.
	if unit.space == TerrainTypes.Space.GLOBAL and not forced:
		plan.post.append(unit)
	if kind == CompositionPlan.UnitKind.MODIFIER:
		# A modifier shapes its parent's map and has no composite of its own, so nothing below it can
		# ever be composed. That is a separate feature; what it is not is silent (IX22).
		_note_unreachable(node, context, plan)
	else:
		unit.children = _build_children(node, context, plan)
	var child_sigs := PackedStringArray()
	for child in unit.children:
		child_sigs.append(child.signature)
	unit.own_signature = "%d:%d:%d:%d:%s{%s}" % [unit.kind, unit.node_id, unit.space, unit.blend_mode,
		var_to_str(unit.strength), own_sig]
	unit.signature = "%s[%s]" % [unit.own_signature, ";".join(child_sigs)]
	return unit

static func _resolve_contributions(node: Node, context: Dictionary, plan) -> Array:
	var result: Array = []
	if not ("surface_contributions" in node):
		return result
	var palette: Array = context.get("palette", [])
	var owned: Array = context.get("owned_layers", [])
	var slot := 0
	for contribution in node.surface_contributions:
		slot += 1
		if contribution == null:
			continue
		if not contribution.enabled:
			# Switched off is a user choice, not a mistake: no diagnostic (X5-23).
			continue
		if contribution.texture_layer == null:
			# Enabled, with a mode and a strength, but nowhere to write: a half-finished
			# configuration. `is_active()` folds this into "inactive" with `enabled = false`, which is
			# why it used to vanish without a word (IX25).
			_note(plan, context, "plan_contribution_no_layer",
				"'%s': surface contribution %d has no texture_layer, so it cannot claim anything (mode %s, strength %.2f). Pick a layer or disable it." % [
					node.name, slot, _contribution_mode_name(int(contribution.mode)), contribution.strength])
			continue
		var index := palette.find(contribution.texture_layer)
		if index < 0:
			if palette.size() >= 32:
				_note(plan, context, "plan_contribution_palette_full",
					"'%s': texture layer limit (32) reached, contribution %d skipped" % [node.name, slot])
				continue
			palette.append(contribution.texture_layer)
			index = palette.size() - 1
			owned.append(index)
		result.append({
			"layer": index, "mode": int(contribution.mode),
			"strength": contribution.strength, "gate": contribution.respect_layer_gate,
		})
	return result

# --- diagnostics ---------------------------------------------------------------------------------

## Record one author-facing diagnostic of this scan: the text lands in [member CompositionPlan.notes]
## (one entry per node per build; tests and tools read it there instead of a log), is pushed as a
## warning, and is counted in the generator's diagnostics under [param counter].
static func _note(plan, context: Dictionary, counter: String, message: String) -> void:
	var text := "[terrainy] " + message
	plan.notes.append(text)
	var diagnostics = context.get("diagnostics")
	if diagnostics != null and diagnostics.has_method("count"):
		diagnostics.count(counter)
	push_warning(text)

## True when [param node] is a composition unit kind, i.e. something the scan would have planned.
static func _is_plan_unit_kind(kind: int) -> bool:
	return kind == CompositionPlan.UnitKind.FIELD or kind == CompositionPlan.UnitKind.GROUP \
		or kind == CompositionPlan.UnitKind.MODIFIER or kind == CompositionPlan.UnitKind.HOLE

## Enabled composable descendants of [param node] that the scan would have turned into plan units —
## the nodes a dropped subtree takes with it. Recurses through plain containers and stops at a
## composable node (that one is the node being dropped, whatever hangs below it).
static func _enabled_composables(node: Node) -> Array:
	var out: Array = []
	for child in node.get_children():
		if child is TerrainComposableNode:
			if _is_plan_unit_kind(child.get_unit_kind()) and child.enabled and child.visible:
				out.append(child)
		elif child is TerrainGenerator:
			continue
		elif child is Node3D and not (child is Path3D) and not (child is VisualInstance3D) and not (child is CollisionObject3D):
			out.append_array(_enabled_composables(child))
	return out

static func _names_of(nodes: Array) -> String:
	var names := PackedStringArray()
	for node in nodes:
		names.append("'%s'" % node.name)
		if names.size() == 3 and nodes.size() > 3:
			names.append("...")
			break
	return ", ".join(names)

static func _kind_name(kind: int) -> String:
	match kind:
		CompositionPlan.UnitKind.FIELD: return "field"
		CompositionPlan.UnitKind.MODIFIER: return "modifier"
		CompositionPlan.UnitKind.GROUP: return "group"
		CompositionPlan.UnitKind.HOLE: return "hole"
		CompositionPlan.UnitKind.SCATTER: return "scatter node"
	return "node"

static func _contribution_mode_name(mode: int) -> String:
	match mode:
		TerrainySurfaceContribution.Mode.REPLACE: return "REPLACE"
		TerrainySurfaceContribution.Mode.ADD: return "ADD"
		TerrainySurfaceContribution.Mode.SUPPRESS: return "SUPPRESS"
	return "mode %d" % mode

## Name every enabled composable node under a unit that cannot compose children (a modifier shapes
## its parent's map, a hole punches) — otherwise the node sits in the inspector looking composed and
## never enters the plan (IX22).
static func _note_unreachable(parent: TerrainComposableNode, context: Dictionary, plan) -> void:
	var parent_kind: int = parent.get_unit_kind()
	var kind_name := "modifier" if parent_kind == CompositionPlan.UnitKind.MODIFIER else "hole"
	for dead in _enabled_composables(parent):
		_note(plan, context, "plan_unreachable_node",
			"'%s' (%s) is parented under the %s '%s', which never composes children, so it does not enter the plan. Move it outside the %s to compose it." % [
				dead.name, _kind_name(dead.get_unit_kind()), kind_name, parent.name, kind_name])

## Mask snapshot of [param node] — the same path a field's mask takes, so a group and a field read
## the same mask types, `invert`/`strength` and the owner's frame.
static func _mask_snapshot(node: TerrainComposableNode, context: Dictionary):
	var mask_ctx := context.duplicate()
	mask_ctx["owner_xform"] = node.global_transform
	mask_ctx["owner_node"] = node
	return node.mask.make_snapshot(mask_ctx)

