@tool
@icon("res://addons/terrainy/icons/group.svg")
class_name TerrainFieldGroup
extends TerrainComposableNode

## Pure container (no height of its own): bundles its children into one composition unit.
##
## Children compose in tree order into the group's own composite (starting flat at 0), each with its
## own weight and blend mode, and that composite is then blended into the enclosing composite with
## [member blend_mode] / [member strength] wherever a child wrote a sample (the coverage is a
## presence mask, so a child's weight is spent once). A delta group adds its children's weighted
## deltas; a target-mode group combines their levels by its own rule (AVERAGE is their weighted
## mean). Group-space children of nested fields read this group's composite. Bounds are the union of
## the children's bounds; a group with no child that can write a sample allocates nothing.
##
## [member mask] gates the group AS A WHOLE: the same mask resources a field carries (region,
## texture, path, slope, elevation, paint - `invert` and `strength` included), evaluated against the
## height state the group is about to modify and multiplied into the group's coverage. [member
## surface_contributions] claims the surface from the group's own composite weight (its coverage
## times its mask, times what the enclosing groups already put on it) - the same source a field's
## claim reads.
##
## An invisible node and everything below it are not drawn, and for a plain [Node3D] folder that is
## the only mute there is: hiding a folder (or this group) therefore drops its whole subtree from the
## composition. The plan scan reports every enabled composable node a hidden container drops, so the
## terrain never changes quietly.

## One note per (node, member) for a value that had to fall back. A setter runs on every assignment -
## including the one that loads a hand-edited `.tscn` - and the message belongs to the author's
## scene, not to the assignment.
static var _validation: Dictionary = {}

@export var scope: TerrainTypes.Scope = TerrainTypes.Scope.CONTRIBUTE:
	set(value):
		scope = value
		_commit()

## How the group's composite meets the enclosing composite. 0..2 is the authored range and stays a
## HINT (a delta blend spends a strength above 1 as it is); a value outside the enum, though, would
## silently compose like ADD, so it falls back to ADD and says so.
@export var blend_mode: TerrainTypes.BlendMode = TerrainTypes.BlendMode.ADD:
	set(value):
		var mode := int(value)
		if mode < 0 or mode >= TerrainTypes.BlendMode.size():
			_note_validation("blend_mode", "blend_mode %d is outside TerrainTypes.BlendMode; using ADD" % mode)
			mode = TerrainTypes.BlendMode.ADD
		blend_mode = mode as TerrainTypes.BlendMode
		_commit()

@export_range(0.0, 2.0, 0.001) var strength: float = 1.0:
	set(value):
		var amount := value
		# A value above 2 is expressible (a delta blend spends it as it is), so the range stays a
		# hint. What the composer cannot express at all is another matter: the blend skips a weight
		# `<= 0` (a negative strength would silently compose NOTHING) and NaN poisons every sample.
		if is_nan(amount) or is_inf(amount) or amount < 0.0:
			_note_validation("strength", "strength %s cannot be blended; using 1.0" % str(amount))
			amount = 1.0
		strength = amount
		_commit()

@export_group("Mask")
## Gates the whole composite (the same mask resources a field carries). The mask multiplies the
## group's coverage, so it decides WHERE the group lands, never what its children did.
@export var mask: TerrainMaskResource:
	set(value):
		_track_resource(mask, value)
		mask = value
		_commit()

@export_group("Surface")
## Claims the surface where the GROUP composed, from the group's own composite weight (its coverage
## times its mask), with the same mode / strength / layer-gate semantics a field's contributions have.
@export var surface_contributions: Array[TerrainySurfaceContribution] = []:
	set(value):
		for c in surface_contributions:
			_track_resource(c, null)
		surface_contributions = value
		for c in surface_contributions:
			_track_resource(null, c)
		_commit()

## Validation notes of every group in this session: `{instance_id: {member: message}}`, written once
## per (node, member) when a value had to fall back. Read by tools and tests; a valid assignment
## never appears here.
static func validation_notes() -> Dictionary:
	return _validation.duplicate(true)

## Fall back once, warn once. The same bad value assigned again (or re-read on a rebuild) is the same
## problem, so it is reported once; a different member is its own note.
func _note_validation(member: String, message: String) -> void:
	var key := get_instance_id()
	var mine: Dictionary = _validation.get(key, {})
	if mine.has(member):
		return
	mine[member] = message
	_validation[key] = mine
	push_warning("[terrainy] '%s': %s" % [name, message])

## Setters run for stored properties, but a scene loaded into an existing tree (or a property written
## through `set()` behind them) can still carry an out-of-enum mode or a non-finite strength: the same
## validation runs once more when the node enters the tree.
func _ready() -> void:
	var mode := int(blend_mode)
	if mode < 0 or mode >= TerrainTypes.BlendMode.size():
		blend_mode = TerrainTypes.BlendMode.ADD
	if is_nan(strength) or is_inf(strength) or strength < 0.0:
		strength = 1.0

func get_unit_kind() -> int:
	return 2  # CompositionPlan.UnitKind.GROUP

func _append_warnings(out: PackedStringArray) -> void:
	if scope == TerrainTypes.Scope.INDEPENDENT:
		out.append("Scope is Independent: this group is composed only while it is the isolated preview, and does not reach the terrain otherwise. Set Scope to Contribute to blend it in.")
	if is_zero_approx(strength):
		out.append("Strength is 0, so this group has no effect.")
	if not _has_field_below(self):
		out.append("The group has no fields, so it composes nothing. Add a field or heightmap under it.")
	out.append_array(mask_warnings(mask, self))

## Plain Node3D folders are transparent, so look through them (but not into a nested unit's own
## children: a group holding only a group still needs that inner group to hold a field).
static func _has_field_below(node: Node) -> bool:
	for child in node.get_children():
		if child is TerrainComposableNode:
			var kind: int = child.get_unit_kind()
			if kind == 0 or kind == 2:
				return true
		elif child is Node3D and _has_field_below(child):
			return true
	return false

func _notification(what: int) -> void:
	super._notification(what)
	if what == NOTIFICATION_CHILD_ORDER_CHANGED and Engine.is_editor_hint() and is_inside_tree():
		update_configuration_warnings()

func get_influence_bounds() -> Rect2:
	var result := Rect2()
	var first := true
	for child in get_children():
		if child is TerrainComposableNode:
			var b: Rect2 = child.get_influence_bounds()
			if b.size == Vector2.ZERO:
				continue
			result = b if first else result.merge(b)
			first = false
	return result
