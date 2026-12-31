@tool
extends RefCounted

## World-space draft. Paths accumulate clicks; areas use a centre and a dragged radius.
## No history entry exists before the gesture is complete. Kinds marked live in [constant KINDS]
## preview as real terrain: the plugin keeps one unowned node under the generator and
## re-[method configure]s it as the draft changes.
const NodeFactory = preload("res://addons/terrainy/editor/node_factory.gd")
const StackSlots = preload("res://addons/terrainy/editor/stack_slots.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")

## Categories, sorted by intent. [constant CATEGORIES] is the Draw menu, in order; the raw
## building blocks of [constant ADVANCED] are kept out of it.
const LANDFORM := "Landform"
const PATH := "Path"
const SCULPT := "Sculpt"
const CUT_PLACE := "Cut/Place"
const ADVANCED := "Advanced"
const CATEGORIES: Array[String] = [LANDFORM, PATH, SCULPT, CUT_PLACE]

## Gestures: an area is dragged out from its centre, a route is clicked point by point.
const AREA := "area"
const ROUTE := "route"

## The one table of Draw kinds, in menu order. The menus, the hotkeys and every draft read it.
## [code]live[/code]: previews as real terrain while drawn. [code]hotkey[/code]: the physical key
## that picks the kind while Shift is held, or [constant KEY_NONE].
const KINDS: Array[Dictionary] = [
	{"name": "Hill", "category": LANDFORM, "gesture": AREA, "live": true, "hotkey": KEY_1,
		"tooltip": "Drag out a low, rounded rise."},
	{"name": "Mountain", "category": LANDFORM, "gesture": AREA, "live": true, "hotkey": KEY_2,
		"tooltip": "Drag out a tall, rocky peak."},
	{"name": "Island", "category": LANDFORM, "gesture": AREA, "live": true, "hotkey": KEY_3,
		"tooltip": "Drag out a wide oval that rises from a low shore."},
	{"name": "Road", "category": PATH, "gesture": ROUTE, "live": true, "hotkey": KEY_4,
		"tooltip": "Click a route: the ground is levelled to its grade."},
	{"name": "River", "category": PATH, "gesture": ROUTE, "live": true, "hotkey": KEY_5,
		"tooltip": "Click a route: a bed is cut along it."},
	{"name": "Canyon", "category": PATH, "gesture": ROUTE, "live": true, "hotkey": KEY_6,
		"tooltip": "Click a route: a deep gorge is carved along it."},
	{"name": "Smooth", "category": SCULPT, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Drag an area: the terrain below it is blurred."},
	{"name": "Roughen", "category": SCULPT, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Drag an area: rocky relief is added to the terrain below it."},
	{"name": "Flatten", "category": SCULPT, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Click or drag: a level, rectangular pad at the height you start on, turned the way you drag."},
	{"name": "Hole", "category": CUT_PLACE, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Drag an area: the terrain is cut open."},
	{"name": "Scatter", "category": CUT_PLACE, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Drag an area: meshes are scattered inside it."},
	{"name": "Region", "category": ADVANCED, "gesture": AREA, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Drag out a plain Region field."},
	{"name": "Corridor", "category": ADVANCED, "gesture": ROUTE, "live": false, "hotkey": KEY_NONE,
		"tooltip": "Click the route of a plain Corridor field."},
]
const INK := Color(1.0, 0.83, 0.28)
const OUTLINE := Color(0.06, 0.08, 0.12, 0.9)
## Shape seeds are drawn from 1..SEED_RANGE - 1: the range of the noise stack's Reroll button, and
## never 0, the seed the built-in presets are saved with.
const SEED_RANGE := 100000

## The Flatten kind places a pad: a level rectangle, see [method make_pad]. Its gesture differs from the other
## areas in three ways.
## [br]- The drag gives the direction as well as the size: the pad's length runs from the centre
## to the pointer and on as far again, so dragging along a road lines the pad up with it. Holding
## Ctrl keeps the direction to steps of [constant PAD_TURN_STEP] degrees.
## [br]- The width is a share of the length, [constant PAD_ASPECT] to begin with; Shift+wheel changes
## it in the 10 % steps of a route's width.
## [br]- A click without a drag places a pad too: [constant PAD_LENGTH] long and facing north the
## first time, after that with the length and direction of the last pad dragged out with the tool.
const PAD := "Flatten"
const PAD_LENGTH := 12.0
const PAD_ASPECT := 2.0 / 3.0
const PAD_TURN_STEP := 15.0
## The embankment: the share of the way from a pad's edge to its centre over which it meets the
## ground around it. The rest, the middle, is level.
const PAD_EDGE := 0.25
## A press and release closer together than this, on the ground (m) or on screen (px), is a click.
const PAD_MIN_DRAG := 0.5
const CLICK_PIXELS := 5.0
## No area is placed narrower than this (m).
const MIN_AREA := 0.5

## The last seed handed to any draft, so two shapes drawn in a row never share one.
static var _last_seed := 0

var kind: String
## This kind's row of [constant KINDS]; empty for a kind the table does not know.
var info: Dictionary
var points := PackedVector3Array()
var cursor := Vector3.INF
var _width := 0.0
var _aspect := 1.0
var _rise := 0.0
var _steps := 0
var _base_size := 1.0
var _base_weights := PackedFloat64Array()
## The noise seed of the shape being drawn; see [method shape_seed].
var _seed := 0
## The stack slot of what this tool draws, once [method slot] has looked it up.
var _slot := StackSlots.Slot.NONE
var _slot_known := false
## Pad: what a click places, see [constant PAD].
var _pad_length := PAD_LENGTH
var _pad_yaw := 0.0
## Pad: whether the direction is held to steps (Ctrl), as of the last [method track].
var _snap := false
## The pointer on screen as of the last [method track], and where it was when the centre of the
## area went down. Infinite for a draft that is driven without a viewport.
var _pointer := Vector2.INF
var _pressed_at := Vector2.INF

## The row of [param kind] in [constant KINDS], or an empty dictionary.
static func kind_info(kind: String) -> Dictionary:
	for row in KINDS:
		if row["name"] == kind:
			return row
	return {}

## The kinds of [param category], in menu order.
static func kinds_in(category: String) -> Array[String]:
	var names: Array[String] = []
	for row in KINDS:
		if row["category"] == category:
			names.append(row["name"])
	return names

## The category of [param kind], or "" for a kind the table does not know.
static func category_of(kind: String) -> String:
	return kind_info(kind).get("category", "")

## The kind picked by Shift + [param key], or "".
static func kind_for_hotkey(key: Key) -> String:
	if key != KEY_NONE:
		for row in KINDS:
			if row["hotkey"] == key:
				return row["name"]
	return ""

## What a menu shows for [param kind]: its name and, if it has one, its hotkey.
static func menu_label(kind: String) -> String:
	var key: Key = kind_info(kind).get("hotkey", KEY_NONE)
	return kind if key == KEY_NONE else "%s    Shift+%s" % [kind, OS.get_keycode_string(key)]

## Append the kinds of [param categories] to [param popup], each category under its own labelled
## separator. An item's metadata is its kind name: that, not its text, identifies it.
static func add_menu_items(popup: PopupMenu, categories: Array) -> void:
	for category in categories:
		popup.add_separator(category)
		for row in KINDS:
			if row["category"] != category:
				continue
			popup.add_item(menu_label(row["name"]))
			popup.set_item_metadata(popup.item_count - 1, row["name"])
			popup.set_item_tooltip(popup.item_count - 1, row["tooltip"])

func _init(tool: String) -> void:
	kind = tool
	info = kind_info(kind)
	_reroll_seed()
	if _has_preset():
		# Read the preset's proportions once; configure() scales from them, so it can run repeatedly.
		var template := _builtin()
		if template:
			_width = template.domain_width
			_base_size = maxf(template.region_size.x, 0.001)
			for relief in template.relief_layers:
				_base_weights.append(relief.weight if relief else 0.0)
			_aspect = template.region_size.y / template.region_size.x
			_rise = template.profile_height / template.region_size.x
			template.free()

func _builtin() -> TerrainFieldNode:
	return TerrainyPresets.instantiate_builtin_field(kind.to_lower())

func category() -> String:
	return info.get("category", "")

## Landforms and paths are built-in field presets; the draft scales one from its proportions.
func _has_preset() -> bool:
	return category() in [LANDFORM, PATH]

func is_route() -> bool:
	return info.get("gesture", AREA) == ROUTE

func is_pad() -> bool:
	return kind == PAD

## Live kinds show real terrain while they are drawn.
func is_live() -> bool:
	return info.get("live", false)

## Forget the gesture but keep the tool and its width/height steps: ready for the next one, which
## gets a noise seed of its own.
func reset() -> void:
	points.clear()
	_pressed_at = Vector2.INF
	_reroll_seed()

## The noise seed of the shape being drawn. It is picked once per shape and renewed by
## [method reset], so the live preview and the node placed on release carry the same noise, and two
## shapes of one kind do not.
func shape_seed() -> int:
	return _seed

func _reroll_seed() -> void:
	var previous := _seed
	while _seed == previous or _seed == _last_seed:
		_seed = 1 + randi() % (SEED_RANGE - 1)
	_last_seed = _seed

## Give the relief layers of [param node] this shape's seed (one apart per layer, so layers stay
## distinct). Without it every drawn landform, and every Roughen, would repeat its preset's noise
## exactly: relief is sampled in the node's own space. The preset file is not touched;
## [param node] owns its layers.
func _seed_relief(node: TerrainComposableNode) -> void:
	if not (node is TerrainFieldNode or node is TerrainNoiseModifier):
		return
	var layers: Array[TerrainReliefSource] = node.relief_layers
	for i in layers.size():
		var relief := layers[i]
		if relief and relief.noise_seed != _seed + i:
			relief.noise_seed = _seed + i

## Where the pointer is for this draft. A route follows the terrain. An area, once its centre is
## down, tracks the horizontal plane through that centre instead: the landform growing under the
## pointer must not feed back into its own radius. [param snap] is the Ctrl key: it holds a pad's
## direction to steps.
func track(camera: Camera3D, screen: Vector2, terrain_hit: Vector3, snap: bool = false) -> void:
	_pointer = screen
	_snap = snap
	if is_route() or points.is_empty():
		cursor = terrain_hit
		return
	var hit = Plane(Vector3.UP, points[0].y).intersects_ray(camera.project_ray_origin(screen), camera.project_ray_normal(screen))
	if hit != null:
		cursor = hit

## Everything configure() reads; the preview is only refreshed when this changes.
func state() -> Array:
	return [points.duplicate(), _steps, Vector3.ZERO if is_route() else cursor, _seed]

## Whether Shift+wheel changes something: a route's width, a pad's width, the height of the
## landform being dragged.
func can_adjust() -> bool:
	return category() == PATH or is_pad() or (category() == LANDFORM and not points.is_empty())

func adjust(direction: int) -> void:
	_steps = clampi(_steps + direction, -16, 16)

func route_width() -> float:
	return _width * pow(1.1, _steps)

func peak_height() -> float:
	return footprint().x * _rise * pow(1.1, _steps)

func add_point(hit: Vector3) -> void:
	if not hit.is_finite():
		return
	if not is_route():
		points.clear()
		_pressed_at = _pointer
	elif not points.is_empty():
		var delta := hit - points[-1]
		if Vector2(delta.x, delta.z).length() < 0.1:
			return
	points.append(hit)

func pop_point() -> void:
	if not points.is_empty():
		points.remove_at(points.size() - 1)

func footprint() -> Vector2:
	if points.is_empty() or not cursor.is_finite():
		return Vector2.ZERO
	if is_pad():
		return pad_size()
	var delta := cursor - points[0]
	var diameter := 2.0 * Vector2(delta.x, delta.z).length()
	return Vector2(diameter, diameter * _aspect)

## From the centre of the pad to the pointer, on the ground: half of the pad's length, along it.
## Zero while the gesture is still a click (see [constant PAD_MIN_DRAG]).
func _pad_drag() -> Vector2:
	if points.is_empty() or not cursor.is_finite():
		return Vector2.ZERO
	var delta := cursor - points[0]
	var drag := Vector2(delta.x, delta.z)
	if drag.length() < PAD_MIN_DRAG:
		return Vector2.ZERO
	if _pressed_at.is_finite() and _pointer.is_finite() and _pointer.distance_to(_pressed_at) < CLICK_PIXELS:
		return Vector2.ZERO
	return drag

## Width (the node's X) and length (its Z) of the pad a release would place now, in metres.
func pad_size() -> Vector2:
	var drag := _pad_drag()
	var length := _pad_length if drag == Vector2.ZERO else 2.0 * drag.length()
	return Vector2(maxf(length * PAD_ASPECT * pow(1.1, _steps), MIN_AREA), length)

## The turn of that pad about the vertical, in radians: its length (the node's Z) lies along the
## drag. A rectangle looks the same turned half way round, so the angle is kept within a quarter
## turn of north.
func pad_yaw() -> float:
	var drag := _pad_drag()
	if drag == Vector2.ZERO:
		return _pad_yaw
	var yaw := atan2(drag.x, drag.y)
	if _snap:
		yaw = snappedf(yaw, deg_to_rad(PAD_TURN_STEP))
	return wrapf(yaw, -PI * 0.5, PI * 0.5)

func can_finish() -> bool:
	if is_route():
		return points.size() >= 2
	return footprint().x >= MIN_AREA

## The node of the current draft, placed and sized but not yet in the tree; null while the draft
## cannot be finished. A pad made here is the one the next click repeats.
func make_node(generator: TerrainGenerator) -> TerrainComposableNode:
	if not can_finish():
		return null
	var node := create()
	if node != null:
		configure(node, generator)
		if is_pad():
			_pad_length = pad_size().y
			_pad_yaw = pad_yaw()
	return node

## A node of this tool's kind, not yet placed.
func create() -> TerrainComposableNode:
	return _builtin() if _has_preset() else _plain()

func _plain() -> TerrainComposableNode:
	if is_pad():
		return make_pad()
	var id := kind.to_lower()
	# The raw shapes are plain fields.
	if category() == ADVANCED:
		id = "field_" + id
	return NodeFactory.create_node(id) as TerrainComposableNode

## A building pad, not yet placed or sized: a Flatten that levels a rectangle to its own height
## and meets the ground around it over an embankment (see [constant PAD_EDGE]). It is a plain
## [TerrainFlattenModifier] and nothing more, so every tool that knows a Flatten knows a pad.
static func make_pad() -> TerrainFlattenModifier:
	var pad := NodeFactory.create_node("flatten") as TerrainFlattenModifier
	pad.target_mode = TerrainFlattenModifier.TargetMode.NODE_HEIGHT
	pad.footprint_shape = TerrainTypes.RegionShape.RECTANGLE
	# The standard edge ramp, so the Inspector can show it as one "Edge softness" number.
	var edge := CurveLut.default_falloff()
	edge.set_point_offset(1, PAD_EDGE)
	pad.falloff = edge
	return pad

## The stack slot of the nodes this tool draws (see [StackSlots]). It follows from the node, not
## from the menu category.
func slot() -> StackSlots.Slot:
	if not _slot_known:
		var probe := create()
		_slot = StackSlots.slot_of(probe)
		if probe != null:
			probe.free()
		_slot_known = true
	return _slot

## Where the node of this draft goes among the children of [param generator]. Pass the live
## [param preview] while it is in the tree: the index is then the one the placed node gets after
## the preview is dropped, so both sit in the same place and the terrain does not change on release.
func insert_index(generator: Node, preview: Node = null) -> int:
	return StackSlots.insert_index(generator, slot(), preview)

## Move the live [param preview] to where the placed node will go. True when it moved.
func seat(preview: Node, generator: Node) -> bool:
	return StackSlots.seat(generator, preview, slot())

## What the hint line says about the place in the stack: "placed below Road" when the node goes
## in front of that sibling, "" when it goes last and there is nothing to say.
func placement_note(generator: Node, preview: Node = null) -> String:
	var above := StackSlots.sibling_above(generator, slot(), preview)
	return "" if above == null else "placed below %s" % above.name

## Place and size [param node], which comes from [method create], for the current draft. Safe to
## call again on the same node for the live kinds (see [method is_live]); the other kinds are
## configured once.
func configure(node: TerrainComposableNode, generator: TerrainGenerator) -> void:
	_seed_relief(node)
	var center := points[0]
	if is_route():
		var bounds := AABB(center, Vector3.ZERO)
		for point in points:
			bounds = bounds.expand(point)
		center = bounds.get_center()
	# For additive/subtractive fields node Y is a delta. Putting a hill on a hill must
	# not add the first hill's entire elevation a second time.
	if node is TerrainFieldNode and TerrainTypes.is_delta_blend(node.blend_mode):
		center.y = generator.global_position.y
	var world := Transform3D(Basis(Vector3.UP, pad_yaw()) if is_pad() else Basis.IDENTITY, center)
	node.transform = generator.global_transform.affine_inverse() * world
	if is_route():
		if category() == PATH:
			(node as TerrainFieldNode).domain_width = route_width()
		var path := (node as TerrainFieldNode).get_domain_path_node()
		var to_route := (world * path.transform).affine_inverse()
		var curve := Curve3D.new()
		for point in points:
			curve.add_point(to_route * point)
		path.curve = curve
	else:
		_configure_area(node, footprint())

func _configure_area(node: TerrainComposableNode, size: Vector2) -> void:
	if node is TerrainFieldNode:
		if category() == LANDFORM:
			# Preserve the preset's proportions at small sizes, including its noise amplitude.
			var scale: float = size.x / _base_size * pow(1.1, _steps)
			node.profile_height = peak_height()
			for i in mini(node.relief_layers.size(), _base_weights.size()):
				if node.relief_layers[i]:
					node.relief_layers[i].weight = _base_weights[i] * scale
		node.region_size = size
	elif node is TerrainFlattenModifier:
		# The level is the node's own height, and configure() has put the node at the height the
		# gesture started on.
		node.footprint_size = size
	elif node is TerrainHoleNode:
		node.size = Vector3(size.x, node.size.y, size.y)
	else:
		var mask := TerrainMaskRegion.new()
		mask.size = size
		if node is TerrainScatterNode:
			node.placement_scope = TerrainTypes.Space.GLOBAL
			node.masks = [mask] as Array[TerrainMaskResource]
		elif node is TerrainModifier:
			node.mask = mask

## Draw the draft and its hint line. [param note] is appended to the hint: the plugin passes
## [method placement_note].
func draw_overlay(overlay: Control, camera: Camera3D, note: String = "") -> void:
	var hint := kind + " · "
	if is_route():
		hint += "Click terrain to place points" if points.is_empty() else "Click to extend · Backspace removes last"
		if can_finish():
			hint += " · Double-click or right-click finishes"
		if category() == PATH:
			hint += " · Shift+wheel: width %.1f m" % route_width()
		_draw_route(overlay, camera)
	elif is_pad():
		hint += _draw_pad(overlay, camera)
	elif points.is_empty():
		hint += "Drag out from the centre"
	else:
		var size := footprint()
		hint += "%.1f × %.1f m · Release to place" % [size.x, size.y] if can_finish() else "Drag farther on the terrain"
		if size.x > 0.0:
			_draw_area(overlay, camera, size * 0.5)
			if category() == LANDFORM:
				hint += " · Shift+wheel: height %.1f m" % peak_height()
	if not note.is_empty():
		hint += " · " + note
	hint += " · Esc cancels" if not points.is_empty() else " · Esc or right-click stops"
	var font := ThemeDB.fallback_font
	var font_size := ThemeDB.fallback_font_size
	var label := Vector2(16, 48 + font_size)
	overlay.draw_string_outline(font, label, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, 4, OUTLINE)
	overlay.draw_string(font, label, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, INK)
	if cursor.is_finite() and not camera.is_position_behind(cursor):
		overlay.draw_circle(camera.unproject_position(cursor), 5.0, INK, false, 2.0)

func _draw_area(overlay: Control, camera: Camera3D, half: Vector2) -> void:
	var ring := PackedVector3Array()
	for i in 65:
		var p := Vector2.from_angle(TAU * i / 64)
		ring.append(points[0] + Vector3(p.x * half.x, 0, p.y * half.y))
	if _draw_ring(overlay, camera, ring):
		overlay.draw_circle(camera.unproject_position(points[0]), 4.0, INK)

## Draw the closed world-space [param ring]; [param faint] for a secondary line. Nothing is drawn,
## and false returned, when a part of it is behind the camera.
func _draw_ring(overlay: Control, camera: Camera3D, ring: PackedVector3Array, faint: bool = false) -> bool:
	var outline := PackedVector2Array()
	for world in ring:
		if camera.is_position_behind(world):
			return false
		outline.append(camera.unproject_position(world))
	if not faint:
		overlay.draw_polyline(outline, OUTLINE, 5.0, true)
	overlay.draw_polyline(outline, INK, 1.0 if faint else 2.0, true)
	return true

## The corners of a pad of [param size] around [param center], closed, in world space.
func pad_corners(center: Vector3, size: Vector2) -> PackedVector3Array:
	var turn := Basis(Vector3.UP, pad_yaw())
	var half := size * 0.5
	var ring := PackedVector3Array()
	for corner in [Vector2(-1, -1), Vector2(1, -1), Vector2(1, 1), Vector2(-1, 1), Vector2(-1, -1)]:
		ring.append(center + turn * Vector3(corner.x * half.x, 0.0, corner.y * half.y))
	return ring

## Draw the pad a release (or, before the press, a click) would place: its footprint and, inside
## it, the part that ends up level. Returns its part of the hint line.
func _draw_pad(overlay: Control, camera: Camera3D) -> String:
	var size := pad_size()
	var level := size * (1.0 - PAD_EDGE)
	var center := cursor if points.is_empty() else points[0]
	if center.is_finite():
		if _draw_ring(overlay, camera, pad_corners(center, size)):
			_draw_ring(overlay, camera, pad_corners(center, level), true)
			if not points.is_empty():
				overlay.draw_circle(camera.unproject_position(center), 4.0, INK)
	var measure := "%.1f × %.1f m, level %.1f × %.1f m" % [size.x, size.y, level.x, level.y]
	if points.is_empty():
		return "Click places %s · Drag sets length and direction · Shift+wheel: width" % measure
	return "%s · Release to place · Shift+wheel: width · Ctrl: %d° steps" % [measure, int(PAD_TURN_STEP)]

func _draw_route(overlay: Control, camera: Camera3D) -> void:
	var previous := Vector2.INF
	for i in points.size() + 1:
		var ghost := i == points.size()
		var point := cursor if ghost else points[i]
		if not point.is_finite() or camera.is_position_behind(point):
			previous = Vector2.INF
			continue
		var screen := camera.unproject_position(point)
		if previous.is_finite():
			if category() == PATH:
				var start := points[i - 1]
				var side := (point - start).cross(Vector3.UP).normalized() * route_width() * 0.5
				for offset in [side, -side]:
					if camera.is_position_behind(start + offset) or camera.is_position_behind(point + offset):
						continue
					overlay.draw_line(camera.unproject_position(start + offset),
						camera.unproject_position(point + offset), INK, 1.5, true)
			if ghost:
				overlay.draw_dashed_line(previous, screen, INK, 2.0)
			else:
				overlay.draw_line(previous, screen, OUTLINE, 5.0, true)
				overlay.draw_line(previous, screen, INK, 2.0, true)
		if not ghost:
			overlay.draw_circle(screen, 6.0, OUTLINE)
			overlay.draw_circle(screen, 4.0, INK)
		previous = screen
