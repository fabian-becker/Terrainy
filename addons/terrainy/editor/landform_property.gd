@tool
extends EditorProperty

## Friendly units over real node properties: of the six landform recipes and of a Flatten (a pad).
## There is no second set of terrain parameters: Inspector undo, viewport handles, scripts and
## serialization all use the same values.

## Row -> property, for a field.
const BINDINGS := {
	"Height": "profile_height", "Depth": "profile_height", "Grade offset": "profile_height",
	"Radius": "region_size", "Width": "domain_width", "Island width": "region_size",
	"Island length": "region_size", "Edge softness": "domain_falloff",
	"Shoulder": "domain_falloff", "Bank softness": "domain_falloff",
	"Surface": "surface_contributions",
	# Roughness lives in the Noise stack (noise_stack_editor.gd), which handles any number of layers.
}
## Row -> property, for a Flatten. Its size is its footprint (X = width, Z = length). Its Height is
## the node's own height, or [constant TARGET_HEIGHT] when the target mode says so: ask
## [method property_of].
const FLATTEN_BINDINGS := {
	"Height": "position", "Radius": "footprint_size", "Width": "footprint_size",
	"Length": "footprint_size", "Edge softness": "falloff",
}
const TARGET_HEIGHT := "target_height"

var _control: String
var _number: EditorSpinSlider
var _picker: EditorResourcePicker
var _refreshing := false

## What [param node] is shown as: one of the six landform recipes, "pad" (a rectangular Flatten),
## "flatten" (any other), or "" for a node without friendly rows.
static func kind_of(node: Object) -> String:
	if node is TerrainFlattenModifier:
		return "pad" if node.footprint_shape == TerrainTypes.RegionShape.RECTANGLE else "flatten"
	var field := node as TerrainFieldNode
	if field == null or field is TerrainHeightmapNode:
		return ""
	var kind := str(field.get_meta(TerrainyPresets.LANDFORM_META, ""))
	match kind:
		"hill", "mountain", "island":
			if field.domain_kind == TerrainTypes.DomainKind.REGION and field.blend_mode == TerrainTypes.BlendMode.ADD:
				return kind
		"road", "river", "canyon":
			var modes := {"road": TerrainTypes.BlendMode.REPLACE, "river": TerrainTypes.BlendMode.MIN,
				"canyon": TerrainTypes.BlendMode.SUBTRACT}
			if field.domain_kind == TerrainTypes.DomainKind.CORRIDOR and field.blend_mode == modes[kind]:
				return kind
	return ""

## The rows of [param node], top to bottom. They follow from what the node is now: a circle has a
## Radius, a custom falloff curve no Edge softness.
static func controls(node: Object) -> PackedStringArray:
	if node is TerrainFlattenModifier:
		return _flatten_controls(node)
	var kind := kind_of(node)
	var rows := PackedStringArray()
	var field := node as TerrainFieldNode
	match kind:
		"hill", "mountain", "island":
			rows.append("Height")
			if field.region_shape == TerrainTypes.RegionShape.CIRCLE:
				rows.append("Radius")
			else:
				rows.append("Island width")
				rows.append("Island length")
		"road":
			rows.append("Width")
			rows.append("Grade offset")
		"river", "canyon":
			rows.append("Width")
			rows.append("Depth")
		_:
			return rows
	if _is_edge_ramp(field.domain_falloff):
		rows.append({"road": "Shoulder", "river": "Bank softness"}.get(kind, "Edge softness"))
	var contributions := field.surface_contributions
	if contributions.is_empty() or (contributions.size() == 1 and contributions[0] and contributions[0].enabled \
			and contributions[0].mode == TerrainySurfaceContribution.Mode.REPLACE):
		rows.append("Surface")
	return rows

static func _flatten_controls(flatten: TerrainFlattenModifier) -> PackedStringArray:
	var rows := PackedStringArray(["Height"])
	if flatten.footprint_shape == TerrainTypes.RegionShape.CIRCLE:
		rows.append("Radius")
	else:
		rows.append("Width")
		rows.append("Length")
	if _is_edge_ramp(flatten.falloff):
		rows.append("Edge softness")
	return rows

## Only the standard edge ramp has a single meaningful transition width. Custom curves are left
## to the curve editor, and so is a hard edge (no curve).
static func _is_edge_ramp(edge: Curve) -> bool:
	return edge != null and edge.point_count == 3 and edge.get_point_position(0) == Vector2.ZERO \
			and edge.get_point_position(1).y == 1.0 and edge.get_point_position(2) == Vector2.ONE

## A copy of the edge ramp [param edge] with its transition set to [param percent] of the way from
## the edge to the centre. A copy, so undo retains the exact previous object.
static func _edge_ramp(edge: Curve, percent: float) -> Curve:
	var ramp := edge.duplicate() as Curve
	ramp.set_point_offset(1, clampf(percent / 100.0, 0.01, 0.99))
	return ramp

## The property the row [param control] of [param node] reads and writes, or "".
static func property_of(node: Object, control: String) -> String:
	if node is TerrainFlattenModifier:
		if control == "Height" and node.target_mode != TerrainFlattenModifier.TargetMode.NODE_HEIGHT:
			return TARGET_HEIGHT
		return FLATTEN_BINDINGS.get(control, "")
	return BINDINGS.get(control, "") if node is TerrainFieldNode else ""

static func display_value(node: Object, control: String) -> Variant:
	if node is TerrainFlattenModifier:
		return _flatten_display(node, control)
	var field := node as TerrainFieldNode
	match control:
		"Radius": return maxf(field.region_size.x, field.region_size.y) * 0.5
		"Island width": return field.region_size.x
		"Island length": return field.region_size.y
		"Depth": return -field.profile_height if kind_of(field) == "river" else field.profile_height
		"Shoulder", "Bank softness", "Edge softness":
			return field.domain_falloff.get_point_position(1).x * 100.0
		"Surface":
			return null if field.surface_contributions.is_empty() else field.surface_contributions[0].texture_layer
	return field.get(BINDINGS[control])

static func _flatten_display(flatten: TerrainFlattenModifier, control: String) -> Variant:
	match control:
		# In the frame of the parent, as the node's Position is: under a generator that is the
		# height above the terrain's own zero.
		"Height": return flatten.position.y if property_of(flatten, control) == "position" else flatten.target_height
		"Radius": return maxf(flatten.footprint_size.x, flatten.footprint_size.y) * 0.5
		"Width": return flatten.footprint_size.x
		"Length": return flatten.footprint_size.y
		"Edge softness": return flatten.falloff.get_point_position(1).x * 100.0
	return null

## What to write to [method property_of] for [param value] typed into the row [param control].
## Copy edited subresources so undo retains the exact previous objects, including custom settings.
static func stored_value(node: Object, control: String, value: Variant) -> Variant:
	if node is TerrainFlattenModifier:
		return _flatten_stored(node, control, value)
	var field := node as TerrainFieldNode
	match control:
		"Radius": return Vector2.ONE * float(value) * 2.0
		"Island width": return Vector2(value, field.region_size.y)
		"Island length": return Vector2(field.region_size.x, value)
		"Depth": return -value if kind_of(field) == "river" else value
		"Shoulder", "Bank softness", "Edge softness":
			return _edge_ramp(field.domain_falloff, float(value))
		"Surface":
			var items: Array[TerrainySurfaceContribution] = []
			if value != null:
				var item := TerrainySurfaceContribution.new()
				if not field.surface_contributions.is_empty():
					item = field.surface_contributions[0].duplicate() as TerrainySurfaceContribution
				item.texture_layer = value
				items.append(item)
			return items
	return value

static func _flatten_stored(flatten: TerrainFlattenModifier, control: String, value: Variant) -> Variant:
	match control:
		"Height":
			if property_of(flatten, control) == "position":
				return Vector3(flatten.position.x, value, flatten.position.z)
		"Radius": return Vector2.ONE * float(value) * 2.0
		"Width": return Vector2(value, flatten.footprint_size.y)
		"Length": return Vector2(flatten.footprint_size.x, value)
		"Edge softness": return _edge_ramp(flatten.falloff, float(value))
	return value

func _init(control: String) -> void:
	_control = control
	if control == "Surface":
		_picker = EditorResourcePicker.new()
		_picker.base_type = "TerrainyTextureLayer"
		_picker.resource_changed.connect(_changed)
		_picker.resource_selected.connect(func(resource: Resource, _inspect: bool): EditorInterface.edit_resource(resource))
		add_child(_picker)
		return
	_number = EditorSpinSlider.new()
	_number.step = 0.01
	_number.suffix = "m"
	_number.min_value = 0.05 if control == "Radius" else 0.1
	_number.allow_greater = true
	_number.hide_slider = true
	match control:
		"Height", "Grade offset", "Depth":
			_number.allow_lesser = true
		"Edge softness", "Shoulder", "Bank softness":
			_number.suffix = "%"
			_number.min_value = 1.0
			_number.max_value = 99.0
			_number.allow_greater = false
			_number.hide_slider = false
			_number.tooltip_text = "Percentage of the distance from the edge to the centre used to blend into the ground."
	add_child(_number)
	add_focusable(_number)
	_number.value_changed.connect(_changed)

## True while this row belongs to [param node] and is bound to the property it stands for now. A
## Flatten gets one Height row per property its height can live on; the target mode picks which.
func _applies(node: Object) -> bool:
	return is_instance_valid(node) and _control in controls(node) \
			and get_edited_property() == property_of(node, _control)

func _changed(value: Variant) -> void:
	var node := get_edited_object()
	if _refreshing or read_only or not _applies(node):
		return
	emit_changed(get_edited_property(), stored_value(node, _control, value))

func _update_property() -> void:
	var node := get_edited_object()
	if not is_instance_valid(node):
		return
	visible = _applies(node)
	if not visible:
		return
	_refreshing = true
	if _picker:
		_picker.edited_resource = display_value(node, _control)
	else:
		_number.set_value_no_signal(display_value(node, _control))
	_refreshing = false

func _set_read_only(locked: bool) -> void:
	if _picker:
		_picker.editable = not locked
	elif _number:
		_number.read_only = locked
