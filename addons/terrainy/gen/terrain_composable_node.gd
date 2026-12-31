@tool
@icon("res://addons/terrainy/icons/field.svg")
class_name TerrainComposableNode
extends Node3D

## Base class of every node that takes part in a [TerrainGenerator]'s composition tree
## (fields, heightmaps, groups, modifiers, holes, scatter).
##
## The scene tree IS the composition structure: siblings blend in tree order, and [member space]
## decides what a node reads/evaluates against (see the design doc §5.9):
## - Local: the direct parent unit's own output (nested sculpting: a child of a mountain
##   field shapes only that mountain).
## - Group: the nearest ancestor [TerrainFieldGroup]'s accumulated composite (the generator's
##   running composite at the root). Default.
## - Global: the whole-terrain composite, in a dedicated post-compose pass in scene order.

## Disabled nodes (and their subtree) are skipped by the composition.
@export var enabled: bool = true:
	set(value):
		enabled = value
		_commit()

# An explicit Group assignment is a choice, even though it equals the serialized default.
var _space_initialized := false

## What this node reads / evaluates against.
@export var space: TerrainTypes.Space = TerrainTypes.Space.GROUP:
	set(value):
		_space_initialized = true
		space = value
		_commit()

## Bumped on every parameter change; joins the composition signature.
var revision: int = 0

var _generator_cache: WeakRef = null

func _init() -> void:
	set_notify_transform(true)

func _notification(what: int) -> void:
	match what:
		NOTIFICATION_TRANSFORM_CHANGED:
			if is_inside_tree():
				_on_transform_changed()
		NOTIFICATION_ENTER_TREE, NOTIFICATION_EXIT_TREE, NOTIFICATION_PARENTED, NOTIFICATION_UNPARENTED:
			_generator_cache = null
			if what == NOTIFICATION_ENTER_TREE and Engine.is_editor_hint():
				update_configuration_warnings()
		NOTIFICATION_VISIBILITY_CHANGED:
			_commit()

func _on_transform_changed() -> void:
	_commit()

## Record a parameter change and ask the owning generator for a (debounced) rebuild.
func _commit() -> void:
	revision += 1
	var generator := get_generator()
	if generator:
		generator.notify_node_changed(self)
	update_gizmos()
	if Engine.is_editor_hint() and is_inside_tree():
		update_configuration_warnings()

# --- Configuration warnings ---------------------------------------------------------------------
# A node that silently does nothing is the most confusing thing an editor can show: every case the
# composition drops or ignores without a visible result gets a scene-tree warning instead. The
# checks are static (no plan, no rebuild) so they are cheap enough to run on every edit.

func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	if not is_inside_tree():
		return out
	if get_generator() == null:
		out.append("Not below a TerrainGenerator, so this node has no effect. Move it under one.")
		return out
	if _is_composed_unit():
		var node := get_parent()
		while node != null and not (node is TerrainGenerator):
			if node is TerrainComposableNode:
				var kind: int = node.get_unit_kind()
				if kind == 1 or kind == 3:  # MODIFIER, HOLE: never compose their children
					out.append("Parented under the %s '%s', which never composes children, so this node has no effect. Move it next to it instead." % [
						"modifier" if kind == 1 else "hole", node.name])
					break
			node = node.get_parent()
	_append_warnings(out)
	return out

## Kinds the plan scan turns into units (field, modifier, group, hole); scatter is placed separately.
func _is_composed_unit() -> bool:
	var kind := get_unit_kind()
	return kind >= 0 and kind <= 3

## Subclass hook: add this node type's own warnings.
func _append_warnings(_out: PackedStringArray) -> void:
	pass

## Warnings for a mask a node references: a mask that resolves to nothing gates its owner to zero
## (or, inverted, to everything) without a visible reason.
static func mask_warnings(mask: Resource, owner_node: Node, label: String = "Mask") -> PackedStringArray:
	var out := PackedStringArray()
	if mask == null:
		return out
	if mask is TerrainMaskPath:
		if not mask.path_node.is_empty():
			var path := owner_node.get_node_or_null(mask.path_node) if owner_node.is_inside_tree() else null
			if not (path is Path3D):
				out.append("%s: Path Node '%s' does not point at a Path3D (it is resolved relative to '%s')." % [
					label, mask.path_node, owner_node.name])
		elif mask.curve == null or mask.curve.point_count < 2:
			out.append("%s: a path mask needs a Path Node or a Curve with at least two points." % label)
	elif mask is TerrainMaskTexture:
		if mask.texture == null:
			out.append("%s: the texture mask has no Texture." % label)
	elif mask is TerrainMaskPaint:
		var generator: Node = owner_node.get_generator() if owner_node.has_method("get_generator") else null
		if String(mask.layer_name).is_empty():
			out.append("%s: the paint mask has no Layer Name. Name a MASK paint layer of the generator." % label)
		elif generator != null and generator.has_method("find_paint_layer"):
			var layer = generator.find_paint_layer(mask.layer_name)
			if layer == null:
				out.append("%s: the generator has no paint layer named '%s'." % [label, mask.layer_name])
			elif layer.kind != TerrainPaintLayer.PaintKind.MASK:
				out.append("%s: paint layer '%s' is not a MASK layer, so the mask reads nothing." % [
					label, mask.layer_name])
	return out

## Nearest [TerrainGenerator] ancestor, or null.
func get_generator() -> Node:
	if _generator_cache != null:
		var cached = _generator_cache.get_ref()
		if is_instance_valid(cached) and cached.is_ancestor_of(self):
			return cached
	var node := get_parent()
	while node != null:
		if node is TerrainGenerator:
			_generator_cache = weakref(node)
			return node
		node = node.get_parent()
	return null

## True when the node and every composable ancestor are enabled and visible.
func is_effectively_enabled() -> bool:
	if not enabled or not is_visible_in_tree():
		return false
	var node := get_parent()
	while node != null and not (node is TerrainGenerator):
		if node is TerrainComposableNode and not node.enabled:
			return false
		node = node.get_parent()
	return true

## Global transform, or the local one while outside the tree (snapshots of detached nodes).
func world_transform() -> Transform3D:
	return global_transform if is_inside_tree() else transform

## Plan unit kind, see composition_plan.gd. -1 = not a composition unit.
func get_unit_kind() -> int:
	return -1

## Connect a resource's change signal to [method _commit] (no duplicates), replacing the connection
## the resource had before.
##
## A [TerrainySurfaceContribution] is tracked through its own `contribution_changed` - the signal a
## composition listener is meant to trust - and every other resource through the built-in `changed`,
## which stays the generic hook for the inspector and any other resource listener. The contribution
## emits both from the same `_commit()`, so subscribing to both would request every rebuild twice:
## exactly one subscription path per resource, deliberately (register IX33).
func _track_resource(old: Resource, new: Resource) -> void:
	if old:
		_untrack_resource(old)
	if new and not new.is_connected(_change_signal_of(new), _commit):
		new.connect(_change_signal_of(new), _commit)

## The signal a tracked resource reports an edit through (see [method _track_resource]).
static func _change_signal_of(resource: Resource) -> StringName:
	if resource is TerrainySurfaceContribution:
		return &"contribution_changed"
	return &"changed"

## Drop the connection [method _track_resource] made, wherever it was made on.
func _untrack_resource(resource: Resource) -> void:
	var signal_name := _change_signal_of(resource)
	if resource.is_connected(signal_name, _commit):
		resource.disconnect(signal_name, _commit)

## World XZ rectangle this node can affect (used for dirty-chunk bookkeeping and gizmos).
func get_influence_bounds() -> Rect2:
	return Rect2()
