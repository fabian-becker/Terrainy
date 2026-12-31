@tool
extends VBoxContainer

## The Noise stack of a [TerrainFieldNode] or a [TerrainNoiseModifier] (a Roughen): its
## `relief_layers`, edited as a short list of layers. See [method supports].
##
## Each layer picks a noise style and has an amount, a feature size, detail, warp and a seed; layers
## are applied top to bottom. There is no second data model: every edit writes a new `relief_layers`
## array with a copy of the edited layer (and of its noise), so undo restores the exact old objects.
## "More…" opens the layer itself for everything this list leaves out.

## Style name -> the [FastNoiseLite] settings that define it. Frequency, octaves, warp and the seed
## are the layer's own and survive a style change.
const STYLES := {
	"Rolling": {"noise_type": FastNoiseLite.TYPE_SIMPLEX_SMOOTH, "fractal_type": FastNoiseLite.FRACTAL_FBM},
	"Ridged": {"noise_type": FastNoiseLite.TYPE_SIMPLEX_SMOOTH, "fractal_type": FastNoiseLite.FRACTAL_RIDGED},
	"Banded": {"noise_type": FastNoiseLite.TYPE_SIMPLEX_SMOOTH, "fractal_type": FastNoiseLite.FRACTAL_PING_PONG},
	"Lumpy": {"noise_type": FastNoiseLite.TYPE_VALUE_CUBIC, "fractal_type": FastNoiseLite.FRACTAL_FBM},
	"Cracked": {"noise_type": FastNoiseLite.TYPE_CELLULAR, "fractal_type": FastNoiseLite.FRACTAL_FBM,
		"cellular_return_type": FastNoiseLite.RETURN_DISTANCE},
	"Plateaus": {"noise_type": FastNoiseLite.TYPE_CELLULAR, "fractal_type": FastNoiseLite.FRACTAL_NONE,
		"cellular_return_type": FastNoiseLite.RETURN_CELL_VALUE},
}
const STYLE_TIPS := {
	"Rolling": "Soft, rounded undulation. The usual base layer.",
	"Ridged": "Sharp connected crests, like mountain ridgelines.",
	"Banded": "Folded bands and ledges that follow the noise contours.",
	"Lumpy": "Blunt, blocky mounds.",
	"Cracked": "Rounded cells separated by creases.",
	"Plateaus": "Flat patches at different levels with abrupt steps between them.",
}
## Shown for a noise that matches none of the styles (edited by hand under More…).
const CUSTOM := "Custom"

const SLIDERS := ["amount", "size", "detail", "warp", "seed"]

## The node whose stack this is: a field or a noise modifier. Both own a `relief_layers` array of
## the same type, and nothing below asks for more than that except [method new_layer].
var field: Node
var undo_redo: EditorUndoRedoManager = null

var _rows: VBoxContainer
var _structure := ""
## One Dictionary of slider name -> EditorSpinSlider (plus "enabled" -> CheckBox) per layer.
var _widgets: Array = []

# --- Model: pure functions over the relief stack ---------------------------------------------------

## True for a node that has a noise stack.
static func supports(node: Object) -> bool:
	return node is TerrainFieldNode or node is TerrainNoiseModifier

## The stack of [param node] (see [method supports]).
static func layers_of(node: Node) -> Array[TerrainReliefSource]:
	return node.relief_layers

static func style_of(noise: FastNoiseLite) -> String:
	if noise == null:
		return CUSTOM
	for style in STYLES:
		var matches := true
		for property in STYLES[style]:
			if noise.get(property) != STYLES[style][property]:
				matches = false
				break
		if matches:
			return style
	return CUSTOM

static func apply_style(noise: FastNoiseLite, style: String) -> void:
	for property in STYLES.get(style, {}):
		noise.set(property, STYLES[style][property])

## The value a row shows for [param key] (one of [constant SLIDERS]).
static func value_of(layer: TerrainReliefSource, key: String) -> float:
	match key:
		"amount": return layer.weight
		"seed": return layer.noise_seed
	if layer.noise == null:
		return 0.0
	match key:
		"size": return 1.0 / maxf(layer.noise.frequency, 0.00001)
		"detail": return layer.noise.fractal_octaves
		"warp": return layer.noise.domain_warp_amplitude if layer.noise.domain_warp_enabled else 0.0
	return 0.0

## A copy of [param layers] in which the layer at [param index] is replaced by an edited copy. The
## original layer and its noise are left untouched, so they remain valid undo data.
static func changed(layers: Array[TerrainReliefSource], index: int, key: String, value: Variant) -> Array[TerrainReliefSource]:
	var out: Array[TerrainReliefSource] = layers.duplicate()
	var layer: TerrainReliefSource = TerrainReliefSource.new()
	if layers[index] != null:
		layer = layers[index].duplicate() as TerrainReliefSource
		layer.noise = layers[index].noise.duplicate() if layers[index].noise else TerrainReliefSource._default_noise()
	var noise := layer.noise
	match key:
		"enabled": layer.enabled = value
		"blend": layer.blend = value
		"amount": layer.weight = value
		"seed": layer.noise_seed = int(value)
		"style": apply_style(noise, value)
		"size": noise.frequency = 1.0 / maxf(float(value), 0.01)
		"detail": noise.fractal_octaves = clampi(int(value), 1, 10)
		"warp":
			# Bend the pattern at its own scale the first time warp is switched on.
			if not noise.domain_warp_enabled:
				noise.domain_warp_frequency = noise.frequency
			noise.domain_warp_enabled = float(value) > 0.0
			noise.domain_warp_amplitude = maxf(float(value), 0.0)
	out[index] = layer
	return out

static func moved(layers: Array[TerrainReliefSource], index: int, delta: int) -> Array[TerrainReliefSource]:
	var out: Array[TerrainReliefSource] = layers.duplicate()
	var target := clampi(index + delta, 0, out.size() - 1)
	var layer: TerrainReliefSource = out[index]
	out.remove_at(index)
	out.insert(target, layer)
	return out

static func removed(layers: Array[TerrainReliefSource], index: int) -> Array[TerrainReliefSource]:
	var out: Array[TerrainReliefSource] = layers.duplicate()
	out.remove_at(index)
	return out

## A copy of [param layers] with the amount of every layer multiplied by [param factor]: the whole
## stack stronger or weaker, its character unchanged. Each layer is a copy (and so is its noise), so
## the originals remain valid undo data. Empty when that changes nothing: no layer has an amount.
static func scaled(layers: Array[TerrainReliefSource], factor: float) -> Array[TerrainReliefSource]:
	var out: Array[TerrainReliefSource] = []
	var any := false
	for layer in layers:
		if layer == null:
			out.append(null)
			continue
		var copy := layer.duplicate() as TerrainReliefSource
		if layer.noise:
			copy.noise = layer.noise.duplicate()
		copy.weight = layer.weight * factor
		any = any or not is_equal_approx(copy.weight, layer.weight)
		out.append(copy)
	if not any:
		out.clear()
	return out

## How far across [param node] acts, in metres: what a first noise layer is sized by. A noise
## modifier acts inside its mask; without a region mask there is no size to read, and a patch of
## the default mask size is assumed.
static func extent_of(node: Node) -> float:
	if node is TerrainFieldNode:
		return node.domain_width if node.domain_kind == TerrainTypes.DomainKind.CORRIDOR \
			else maxf(node.region_size.x, node.region_size.y)
	var region := node.mask as TerrainMaskRegion
	return maxf(region.size.x, region.size.y) if region != null else 32.0

## A new layer of [param style] sized for [param field]: the first one spans about a quarter of the
## landform (or of a Roughen's area); each further one is a finer, weaker octave of the finest
## layer already there, so adding layers adds detail instead of repeating the same bumps.
static func new_layer(field: Node, style: String) -> TerrainReliefSource:
	var layer := TerrainReliefSource.new()
	apply_style(layer.noise, style)
	var landform := field as TerrainFieldNode
	var extent := extent_of(field)
	var size := maxf(extent / 4.0, 0.5)
	# A landform's first layer is a share of its height. A Roughen has no height of its own: its
	# first layer is a share of its width, so the bumps keep their proportions.
	var amount := maxf(absf(landform.profile_height) * 0.12, 0.25) if landform != null \
		else maxf(extent * 0.05, 0.25)
	var next_seed := 0
	var finest: TerrainReliefSource = null
	for other in layers_of(field):
		if other == null:
			continue
		next_seed = maxi(next_seed, other.noise_seed + 1)
		if other.enabled and other.noise and (finest == null or other.noise.frequency > finest.noise.frequency):
			finest = other
	if finest != null:
		size = maxf(value_of(finest, "size") / 3.0, 0.5)
		amount = maxf(absf(finest.weight) * 0.4, 0.1)
	layer.noise.frequency = 1.0 / size
	layer.weight = amount
	layer.noise_seed = next_seed
	layer.follow_profile = landform != null and landform.profile != null
	return layer

## Set the stack of [param field] as one undo step. With [param merge], quick successive commits
## under the same label (a slider drag) collapse into one.
## [param undo] is the editor's undo manager. It is not typed: the class cannot be instantiated
## outside the editor, and a test records the same calls into a plain UndoRedo.
static func commit(field: Node, layers: Array[TerrainReliefSource], label: String,
		undo = null, merge: bool = false) -> void:
	if undo == null:
		field.relief_layers = layers
		return
	var before: Array[TerrainReliefSource] = layers_of(field).duplicate()
	undo.create_action("Terrainy: " + label, UndoRedo.MERGE_ENDS if merge else UndoRedo.MERGE_DISABLE, field)
	undo.add_do_property(field, "relief_layers", layers)
	undo.add_undo_property(field, "relief_layers", before)
	undo.commit_action()

# --- View ------------------------------------------------------------------------------------------

func _init(p_field: Node = null, p_undo: EditorUndoRedoManager = null) -> void:
	field = p_field
	undo_redo = p_undo

func _ready() -> void:
	var header := HBoxContainer.new()
	var title := Label.new()
	title.text = "Noise stack"
	title.tooltip_text = "Noise layers shape the landform's surface. They are applied top to bottom; stack a broad layer with finer ones for a richer shape." \
		if field is TerrainFieldNode \
		else "Noise layers are added to the terrain inside this modifier's area. They are applied top to bottom; stack a broad layer with finer ones for a richer surface."
	title.mouse_filter = Control.MOUSE_FILTER_STOP
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(title)
	header.add_child(_add_menu())
	add_child(header)
	_rows = VBoxContainer.new()
	add_child(_rows)
	_rebuild()

## The stack also changes behind this control's back: undo/redo, the raw array under Advanced, the
## layer's own Inspector. Polling keeps the rows honest without rebuilding them mid-drag.
func _process(_delta: float) -> void:
	if not is_instance_valid(field) or _rows == null:
		return
	var layers := layers_of(field)
	if _structure_of(layers) != _structure:
		_rebuild()
		return
	for i in _widgets.size():
		var layer := layers[i]
		if layer == null:
			continue
		var row: Dictionary = _widgets[i]
		(row["enabled"] as CheckBox).set_pressed_no_signal(layer.enabled)
		for key in SLIDERS:
			var slider: EditorSpinSlider = row[key]
			var value := value_of(layer, key)
			if absf(slider.value - value) > slider.step:
				slider.set_value_no_signal(value)

## Everything that decides which widgets a row has (not their values).
static func _structure_of(layers: Array[TerrainReliefSource]) -> String:
	var parts := PackedStringArray()
	for layer in layers:
		if layer == null:
			parts.append("-")
		else:
			parts.append("%s/%d/%d" % [style_of(layer.noise), layer.blend,
				layer.noise.fractal_type if layer.noise else -1])
	return ",".join(parts)

func _add_menu() -> MenuButton:
	var menu := MenuButton.new()
	menu.text = "Add noise"
	menu.flat = false
	menu.tooltip_text = "Add a noise layer on top of the stack: a style to shape yourself, or a copy of a relief preset."
	var popup := menu.get_popup()
	var entries: Array = []
	menu.about_to_popup.connect(func():
		popup.clear()
		entries.clear()
		for style in STYLES:
			popup.add_item(style, entries.size())
			popup.set_item_tooltip(popup.item_count - 1, STYLE_TIPS[style])
			entries.append({"style": style})
		var presets := TerrainyPresets.list(TerrainyPresets.KIND_RELIEF)
		for builtin in [true, false]:
			var group := presets.filter(func(e): return e["builtin"] == builtin)
			if group.is_empty():
				continue
			popup.add_separator("Presets" if builtin else "Project presets")
			for entry in group:
				popup.add_item(String(entry["name"]).capitalize(), entries.size())
				var tip: String = entry["description"] if not String(entry["description"]).is_empty() else entry["path"]
				popup.set_item_tooltip(popup.item_count - 1, tip)
				entries.append({"preset": entry["name"]}))
	popup.id_pressed.connect(func(id: int):
		if not is_instance_valid(field) or id < 0 or id >= entries.size():
			return
		var entry: Dictionary = entries[id]
		var layer: TerrainReliefSource = new_layer(field, entry["style"]) if entry.has("style") \
			else TerrainReliefSource.from_preset(entry["preset"])
		if layer == null:
			return
		var layers: Array[TerrainReliefSource] = layers_of(field).duplicate()
		layers.append(layer)
		commit(field, layers, "add %s noise" % String(entry.get("style", entry.get("preset"))).to_lower(), undo_redo))
	return menu

func _rebuild() -> void:
	for child in _rows.get_children():
		_rows.remove_child(child)
		child.queue_free()
	_widgets.clear()
	var layers := layers_of(field)
	_structure = _structure_of(layers)
	if layers.is_empty():
		var hint := Label.new()
		hint.text = "No noise yet: the shape is perfectly smooth." if field is TerrainFieldNode \
			else "No noise yet: this modifier changes nothing."
		hint.modulate.a = 0.6
		_rows.add_child(hint)
		return
	for i in layers.size():
		_rows.add_child(_row(i))

func _row(index: int) -> Control:
	var layer := layers_of(field)[index]
	var panel := PanelContainer.new()
	var box := VBoxContainer.new()
	panel.add_child(box)
	var top := HBoxContainer.new()
	box.add_child(top)
	var widgets := {}
	_widgets.append(widgets)

	var enabled := CheckBox.new()
	enabled.button_pressed = layer != null and layer.enabled
	enabled.disabled = layer == null
	enabled.tooltip_text = "Untick to mute this layer without losing its settings."
	enabled.toggled.connect(func(on: bool): _edit(index, "enabled", on, "toggle noise layer"))
	top.add_child(enabled)
	widgets["enabled"] = enabled

	var style := OptionButton.new()
	style.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	style.tooltip_text = "The kind of noise behind this layer."
	var current := style_of(layer.noise) if layer else CUSTOM
	for style_name in STYLES:
		style.add_item(style_name)
		style.set_item_tooltip(style.item_count - 1, STYLE_TIPS[style_name])
		if style_name == current:
			style.select(style.item_count - 1)
	if current == CUSTOM:
		style.add_item("Empty slot" if layer == null else CUSTOM)
		style.select(style.item_count - 1)
	style.item_selected.connect(func(item: int):
		if item < STYLES.size():
			_edit(index, "style", STYLES.keys()[item], "change noise style"))
	top.add_child(style)

	var count := layers_of(field).size()
	top.add_child(_button("↑", "Apply this layer earlier.", index == 0,
		func(): commit(field, moved(layers_of(field), index, -1), "reorder noise", undo_redo)))
	top.add_child(_button("↓", "Apply this layer later.", index == count - 1,
		func(): commit(field, moved(layers_of(field), index, 1), "reorder noise", undo_redo)))
	top.add_child(_button("✕", "Remove this layer.", false,
		func(): commit(field, removed(layers_of(field), index), "remove noise layer", undo_redo)))
	if layer == null:
		return panel

	var multiply := layer.blend == TerrainReliefSource.Blend.MULTIPLY
	var shape := HBoxContainer.new()
	box.add_child(shape)
	shape.add_child(_slider(widgets, index, layer, "amount", "Amount", "×" if multiply else "m", 0.01,
		"How strongly this layer scales the shape (0.5 = ±50 %)." if multiply
		else "How far this layer pushes the surface up and down, in meters. Negative flips it."))
	shape.add_child(_slider(widgets, index, layer, "size", "Size", "m", 0.1,
		"Distance between features, in meters. Large = broad forms, small = fine detail."))
	var detail := HBoxContainer.new()
	box.add_child(detail)
	detail.add_child(_slider(widgets, index, layer, "detail", "Detail", "", 1.0,
		"Octaves: how many finer copies of the pattern are folded in."))
	detail.add_child(_slider(widgets, index, layer, "warp", "Warp", "m", 0.1,
		"Bends the pattern by up to this many meters so it looks less regular. 0 = off."))
	var bottom := HBoxContainer.new()
	box.add_child(bottom)
	bottom.add_child(_slider(widgets, index, layer, "seed", "Seed", "", 1.0,
		"A different seed gives a different pattern with the same character."))
	var reroll := _button("Reroll", "Pick a new random pattern.", false,
		func(): _edit(index, "seed", randi() % 100000, "reroll noise"))
	var theme_icons := EditorInterface.get_editor_theme()
	if theme_icons and theme_icons.has_icon("RandomNumberGenerator", "EditorIcons"):
		reroll.text = ""
		reroll.icon = theme_icons.get_icon("RandomNumberGenerator", "EditorIcons")
	bottom.add_child(reroll)
	var blend := OptionButton.new()
	blend.fit_to_longest_item = false
	blend.add_item("Adds")
	blend.add_item("Scales")
	blend.set_item_tooltip(0, "Raises and lowers the surface by Amount.")
	blend.set_item_tooltip(1, "Multiplies everything above it in the stack: exaggerates high ground, leaves flat ground flat.")
	blend.select(layer.blend)
	blend.tooltip_text = "How this layer combines with the shape and the layers above it."
	blend.item_selected.connect(func(item: int): _edit(index, "blend", item, "change noise blend"))
	bottom.add_child(blend)
	bottom.add_child(_button("More…", "Open this layer for every setting: the full noise, stretch, rotation, offset, fade with the shape, and Save as preset.", false,
		func(): EditorInterface.edit_resource(layers_of(field)[index])))
	return panel

func _slider(widgets: Dictionary, index: int, layer: TerrainReliefSource, key: String, label: String,
		suffix: String, step: float, tip: String) -> EditorSpinSlider:
	var slider := EditorSpinSlider.new()
	slider.label = label
	slider.suffix = suffix
	slider.step = step
	slider.hide_slider = true
	slider.allow_greater = true
	slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	slider.tooltip_text = tip
	match key:
		"amount", "seed":
			slider.allow_lesser = true
			slider.min_value = -100000.0
			slider.max_value = 100000.0
		"size":
			slider.min_value = 0.1
			slider.max_value = 100000.0
		"detail":
			slider.min_value = 1.0
			slider.max_value = 10.0
			slider.allow_greater = false
			slider.read_only = layer.noise == null or layer.noise.fractal_type == FastNoiseLite.FRACTAL_NONE
		"warp":
			slider.min_value = 0.0
			slider.max_value = 100000.0
	slider.set_value_no_signal(value_of(layer, key))
	slider.value_changed.connect(func(value: float): _edit(index, key, value, "noise layer %d %s" % [index + 1, key], true))
	widgets[key] = slider
	return slider

func _button(text: String, tip: String, disabled: bool, action: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.tooltip_text = tip
	button.disabled = disabled
	button.pressed.connect(action)
	return button

func _edit(index: int, key: String, value: Variant, label: String, merge: bool = false) -> void:
	if not is_instance_valid(field) or index >= layers_of(field).size():
		return
	commit(field, changed(layers_of(field), index, key, value), label, undo_redo, merge)
