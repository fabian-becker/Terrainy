@tool
extends EditorInspectorPlugin

## Focused landform controls for the six shipped recipes; the full field editor is opt-in.
##
## - A Flatten gets the same treatment: a pad (a rectangular one) shows Height, Width, Length and
##   Edge softness, any other shape its Radius or sizes; "Advanced" brings back its own settings.
## - Every field gets a Noise stack: its Relief Layers as a short list of styled layers, with an
##   "Add noise" menu of styles and of built-in and project relief presets (each added as a copy).
## - A Roughen (a noise modifier) gets the same Noise stack; "Advanced" brings back the raw array.
## - A road or a river gets a "Drape Route on Terrain" button above its Noise stack (see [RouteTool]).
## - Every relief layer gets a "Save as preset…" button that writes a copy of it to the project's
##   preset folder, after which it shows up in that menu for every field.

const PresetNameDialog = preload("res://addons/terrainy/editor/preset_name_dialog.gd")

const LandformProperty = preload("res://addons/terrainy/editor/landform_property.gd")
const NoiseStack = preload("res://addons/terrainy/editor/noise_stack_editor.gd")
const RouteTool = preload("res://addons/terrainy/editor/route_tool.gd")
const FIELD_SETTINGS := ["space", "domain_kind", "region_shape", "region_size", "domain_path",
	"domain_width", "domain_falloff", "profile", "profile_height", "profile_offset", "elevation_origin",
	"relief_layers", "blend_mode", "strength", "mask", "surface_contributions"]
## What the friendly rows of a Flatten stand in for. Strength, mask and space are not among them:
## no row covers those, so they stay in view.
const FLATTEN_SETTINGS := ["target_mode", "target_height", "footprint_shape", "footprint_size", "falloff"]
## What the Noise stack of a Roughen stands in for.
const NOISE_SETTINGS := ["relief_layers"]

var undo_redo: EditorUndoRedoManager = null
var _advanced_id := 0

func _can_handle(object: Object) -> bool:
	return handles(object)

static func handles(object: Object) -> bool:
	return object is TerrainFieldNode or object is TerrainReliefSource or object is TerrainFlattenModifier \
			or object is TerrainNoiseModifier

## The friendly rows of [param flatten], top to bottom, as [code][property, row][/code] pairs. Height
## is listed once per property it can live on (the node's own height, or the target height in the
## other target modes): each of the two rows shows only while its property is the one in use, so
## the Inspector follows a change of mode without being rebuilt.
static func flatten_rows(flatten: TerrainFlattenModifier) -> Array:
	var rows := []
	for control in LandformProperty.controls(flatten):
		if control == "Height":
			rows.append([LandformProperty.FLATTEN_BINDINGS[control], control])
			rows.append([LandformProperty.TARGET_HEIGHT, control])
		else:
			rows.append([LandformProperty.property_of(flatten, control), control])
	return rows

## True for a property of [param object] that its friendly rows stand in for: hidden unless
## "Advanced" is on.
static func covers(object: Object, property: String) -> bool:
	if object is TerrainFlattenModifier:
		return property in FLATTEN_SETTINGS
	if object is TerrainNoiseModifier:
		return property in NOISE_SETTINGS
	return object is TerrainFieldNode and property in FIELD_SETTINGS \
			and not LandformProperty.kind_of(object).is_empty()

## Add the title row of [param object] with its "Advanced" switch. True when that is on.
func _add_header(object: Object, kind: String, tooltip: String) -> bool:
	var header := HBoxContainer.new()
	var title := Label.new()
	title.text = kind.capitalize()
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(title)
	var advanced := CheckButton.new()
	advanced.text = "Advanced"
	advanced.tooltip_text = tooltip
	advanced.button_pressed = object.get_instance_id() == _advanced_id
	advanced.toggled.connect(_toggle_advanced.bind(object))
	header.add_child(advanced)
	add_custom_control(header)
	return advanced.button_pressed

func _parse_begin(object: Object) -> void:
	if object is TerrainFlattenModifier:
		if not _add_header(object, LandformProperty.kind_of(object), "Show the target mode, footprint shape and falloff curve."):
			for row in flatten_rows(object):
				add_property_editor(row[0], LandformProperty.new(row[1]), false, row[1])
		return
	if object is TerrainNoiseModifier:
		# The stack is the modifier: it is shown either way, above the strength and the mask.
		_add_header(object, "Roughen", "Show the raw relief layer array.")
		add_custom_control(NoiseStack.new(object, undo_redo))
		return
	if not object is TerrainFieldNode or object is TerrainHeightmapNode:
		return
	var kind := LandformProperty.kind_of(object)
	if kind.is_empty():
		# Any other field: the stack is still the first thing in the Inspector.
		_add_route_actions(object)
		add_custom_control(NoiseStack.new(object, undo_redo))
		return
	if _add_header(object, kind, "Show the underlying field, blend, mask and relief settings."):
		_add_route_actions(object)
		add_custom_control(NoiseStack.new(object, undo_redo))
		return
	# Shape first, then what roughens it, then what it is painted with.
	var rows := LandformProperty.controls(object)
	for control in rows:
		if control != "Surface":
			add_property_editor(LandformProperty.BINDINGS[control], LandformProperty.new(control), false, control)
	_add_route_actions(object)
	add_custom_control(NoiseStack.new(object, undo_redo))
	if rows.has("Surface"):
		add_property_editor(LandformProperty.BINDINGS["Surface"], LandformProperty.new("Surface"), false, "Surface")

## A laid route (a road, a river) gets its Drape button: the fix the stale-route warning names.
func _add_route_actions(field: TerrainFieldNode) -> void:
	if not RouteTool.can_drape(field):
		return
	var drape := Button.new()
	drape.text = RouteTool.DRAPE
	drape.tooltip_text = RouteTool.DRAPE_TOOLTIP
	drape.pressed.connect(func() -> void:
		if is_instance_valid(field):
			RouteTool.drape(undo_redo, field))
	add_custom_control(drape)

func _toggle_advanced(on: bool, node: Object) -> void:
	if not is_instance_valid(node):
		return
	_advanced_id = node.get_instance_id() if on else 0
	node.notify_property_list_changed()

func _parse_property(object: Object, _type: Variant.Type, name: String, _hint: PropertyHint,
		_hint_string: String, _usage: int, _wide: bool) -> bool:
	return object.get_instance_id() != _advanced_id and covers(object, name)

func _parse_end(object: Object) -> void:
	if object is TerrainReliefSource:
		var save := Button.new()
		save.text = "Save as preset…"
		save.tooltip_text = "Save a copy of this relief layer as a project preset (%s/relief). It then appears in every field's \"Add relief preset\" menu." % TerrainyPresets.project_dir
		save.pressed.connect(_prompt_save.bind(object))
		add_custom_control(save)

# --- Add ------------------------------------------------------------------------------------------

## Append [param layer] to the relief stack of [param field] (a field or a noise modifier) as one
## undo step (or directly without an undo manager).
static func add_layer(field: Node, layer: TerrainReliefSource, label: String,
		undo: EditorUndoRedoManager = null) -> void:
	var after: Array[TerrainReliefSource] = NoiseStack.layers_of(field).duplicate()
	after.append(layer)
	NoiseStack.commit(field, after, "add relief '%s'" % label, undo)

# --- Save -----------------------------------------------------------------------------------------

func _prompt_save(relief: TerrainReliefSource) -> void:
	PresetNameDialog.popup(TerrainyPresets.KIND_RELIEF, "Save relief preset", "",
		func(preset_name: String) -> Error:
			return TerrainyPresets.save(TerrainyPresets.KIND_RELIEF, preset_name, relief))
