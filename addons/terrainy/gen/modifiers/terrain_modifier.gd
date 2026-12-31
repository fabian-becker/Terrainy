@tool
@icon("res://addons/terrainy/icons/modifier.svg")
class_name TerrainModifier
extends TerrainComposableNode

## Base of the six Terrainy 2 modifiers. A modifier is a scene-order child of a field,
## heightmap, group or the generator; [member space] picks the map it modifies:
## Local = the owner unit's own map, Group = the nearest group composite, Global = the whole
## terrain after composition (post-compose pass, scene order).

const ModifierSnapshot = preload("res://addons/terrainy/gen/eval/modifier_snapshot.gd")
const Signature = preload("res://addons/terrainy/gen/eval/signature.gd")

@export_range(0.0, 1.0, 0.001) var strength: float = 1.0:
	set(value):
		strength = clampf(value, 0.0, 1.0)
		_commit()

@export var mask: TerrainMaskResource:
	set(value):
		_track_resource(mask, value)
		mask = value
		_commit()

func _notification(what: int) -> void:
	if what == NOTIFICATION_SCENE_INSTANTIATED:
		# A modifier can itself be the root of a saved scene or preset.
		_space_initialized = true
	elif what == NOTIFICATION_ENTER_TREE and not _space_initialized:
		_space_initialized = true
		# Packed children already have an owner. Old scenes omit the default Group value,
		# so never reinterpret it. Fresh nodes enter before the editor assigns ownership.
		if owner == null and get_owner_unit() is TerrainFieldNode:
			space = TerrainTypes.Space.LOCAL

func get_unit_kind() -> int:
	return 1  # CompositionPlan.UnitKind.MODIFIER

## Owner unit for Local space: nearest field / group ancestor (null = generator).
func get_owner_unit() -> Node:
	var node := get_parent()
	while node != null and not (node is TerrainGenerator):
		if node is TerrainFieldNode or node is TerrainFieldGroup:
			return node
		node = node.get_parent()
	return null

## True when the modifier only acts inside its own footprint (a flatten), whatever its space.
func _is_bounded() -> bool:
	return false

func _append_warnings(out: PackedStringArray) -> void:
	# The scene tree reads "this smooth belongs to that mountain", but a Group-space child of a field
	# writes into the enclosing composite: the WHOLE terrain (or group), not just the field. That is
	# the documented model and sometimes wanted, so it is a hint, not an error.
	var owner_unit := get_owner_unit()
	if space == TerrainTypes.Space.GROUP and owner_unit is TerrainFieldNode and owner_unit == get_parent() \
			and not _is_bounded() and mask == null:
		out.append("Space is Group, so this modifier acts on the whole %s, not only on '%s'. Set Space to Local to shape only '%s'." % [
			"group composite" if _enclosing_group() != null else "terrain",
			owner_unit.name, owner_unit.name])
	if is_zero_approx(strength):
		out.append("Strength is 0, so this modifier has no effect.")
	out.append_array(mask_warnings(mask, self))

func _enclosing_group() -> Node:
	var node := get_parent()
	while node != null and not (node is TerrainGenerator):
		if node is TerrainFieldGroup:
			return node
		node = node.get_parent()
	return null

func make_snapshot(context: Dictionary) -> RefCounted:
	var snap := ModifierSnapshot.new()
	snap.strength = strength
	snap.center = Vector2(global_position.x, global_position.z)
	if mask:
		var mask_ctx := context.duplicate()
		mask_ctx["owner_xform"] = global_transform
		mask_ctx["owner_node"] = self
		snap.mask = mask.make_snapshot(mask_ctx)
	_fill_snapshot(snap, context)
	snap.signature = "%s|%s|%s|%s" % [
		get_script().resource_path, var_to_str(strength),
		Signature.of_object(mask) if mask else "nomask", _params_signature()
	]
	if mask:
		snap.signature += "|%s|%s" % [var_to_str(global_transform), snap.mask.signature]
	return snap

func _fill_snapshot(_snap, _context: Dictionary) -> void:
	pass

func _params_signature() -> String:
	return ""
