@tool
extends RefCounted

## Direct manipulation in the 3D viewport, no scene tree needed: point at a landform, a Flatten pad,
## a masked modifier, a hole or a scatter patch to highlight it, click to select it, drag to slide
## it across the terrain, Shift+wheel for its main effect (a hill's height, a road's width, a
## Smooth's strength, a Roughen's roughness) and Ctrl+wheel for its size.
##
## The Godot transform gizmo and Terrainy's own handles keep priority: a press on either is left
## alone. No key is taken but Esc during a drag, so R, Del and Ctrl+D stay the editor's. Everything
## here writes the node's real properties, one undo step per gesture.

const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const NoiseStack = preload("res://addons/terrainy/editor/noise_stack_editor.gd")
const INK := Color(1.0, 0.83, 0.28)
const OUTLINE := Color(0.06, 0.08, 0.12, 0.9)
const DRAG_PIXELS := 5.0
const STEP := 1.06
## One wheel notch on a level in metres (a pad's height, a Clamp's ceiling) and on a 0..1 strength.
## Levels move in fixed steps: a height can be zero or below it, where a factor does nothing.
const LEVEL_STEP := 0.25
const STRENGTH_STEP := 0.05
const MIN_SIZE := Vector2(0.5, 0.5)

var generator: TerrainGenerator
## The editor's undo manager, or null. It is not typed: the tests hand in a stand-in.
var undo_redo = null
## The field gizmo plugin (for `handle_near`), or null.
var gizmos = null
## What a drag or the wheel acts on, or null. Its outline is the one drawn.
var hover: TerrainComposableNode = null
## What a click selects: the smallest node under the pointer, or null. It differs from
## [member hover] only while the selected node holds the pointer (see [method held]).
var pointed: TerrainComposableNode = null

## `node`, `click` (what a press without a drag selects), `press` (screen), `grab` (world point on
## the drag plane), `origin` (the node's global position at press), `moving`.
var _drag := {}
var _route_cache := {}

# --- Geometry: pure functions ---------------------------------------------------------------------

## The corridor field behind [param node], or null. A corridor is pointed at along its route,
## every other node by its region (see [method region_of]).
static func corridor_of(node: TerrainComposableNode) -> TerrainFieldNode:
	var field := node as TerrainFieldNode
	return field if field != null and field.domain_kind == TerrainTypes.DomainKind.CORRIDOR else null

## The one region mask that is [param node]'s footprint, or null. The rule of the gizmo handles: the
## mask must follow the node (a generator-relative one stays put when the node is dragged), and a
## scatter node must have exactly that one mask. A Flatten is its own footprint, whatever its mask.
static func mask_of(node: TerrainComposableNode) -> TerrainMaskRegion:
	var mask: TerrainMaskRegion = null
	if node is TerrainFlattenModifier:
		return null
	if node is TerrainModifier:
		mask = node.mask as TerrainMaskRegion
	elif node is TerrainScatterNode and node.masks.size() == 1:
		mask = node.masks[0] as TerrainMaskRegion
	return mask if mask != null and mask.relative_to_owner else null

## The area [param node] is pointed at by: `xform` (to world), `shape` (a
## [enum TerrainTypes.RegionShape]) and `size` (full X and Z, in metres). Empty for a node without
## one: a whole-terrain field, a corridor, a group, a modifier that acts everywhere or through
## another kind of mask.
static func region_of(node: TerrainComposableNode) -> Dictionary:
	if node is TerrainFieldNode:
		if node.domain_kind != TerrainTypes.DomainKind.REGION:
			return {}
		return {"xform": node.world_transform(), "shape": node.region_shape, "size": node.region_size}
	if node is TerrainFlattenModifier:
		return {"xform": node.world_transform(), "shape": node.footprint_shape, "size": node.footprint_size}
	if node is TerrainHoleNode:
		# Seen from above, a box is a rectangle and a cylinder or a sphere an ellipse.
		var box: bool = node.hole_shape == TerrainHoleNode.HoleShape.BOX
		return {"xform": node.world_transform(), "size": Vector2(node.size.x, node.size.z),
			"shape": TerrainTypes.RegionShape.RECTANGLE if box else TerrainTypes.RegionShape.ELLIPSE}
	var mask := mask_of(node)
	if mask == null:
		return {}
	return {"xform": node.world_transform() * mask.local_transform(), "shape": mask.shape, "size": mask.size}

## How far inside [param node]'s footprint a world XZ lies: 0 = outside, up to 1 at the centre (a
## corridor's centre line). A node without a footprint has nothing to point at.
static func coverage(node: TerrainComposableNode, wx: float, wz: float, route: PackedVector3Array = PackedVector3Array()) -> float:
	var corridor := corridor_of(node)
	if corridor != null:
		var line := route if not route.is_empty() else route_of(corridor)
		if line.size() < 2:
			return 0.0
		var half := maxf(corridor.domain_width * 0.5, 0.0001)
		var distance: float = Raster.polyline_nearest(line, wx, wz).x
		return 1.0 - distance / half if distance < half else 0.0
	var region := region_of(node)
	if region.is_empty():
		return 0.0
	var xform: Transform3D = region["xform"]
	var local := xform.affine_inverse() * Vector3(wx, xform.origin.y, wz)
	var half_extents := Raster.shape_half_extents(region["shape"], region["size"])
	var d := Raster.shape_distance(region["shape"], local.x, local.z, half_extents)
	return 1.0 - d if d < 1.0 else 0.0

## A corridor's centre line in world space (empty when it has no usable route).
static func route_of(field: TerrainFieldNode) -> PackedVector3Array:
	var path := field.get_domain_path_node()
	if path == null or path.curve == null or path.curve.point_count < 2:
		return PackedVector3Array()
	var xform := path.global_transform if path.is_inside_tree() else field.world_transform() * path.transform
	return Raster.polyline_from_curve(path.curve, xform, 2.0)

## Ground area in m²: the smaller footprint wins when several overlap, so a road across a mountain,
## a hill on its flank or a pad on its top can still be pointed at. Infinite without a footprint.
static func area_of(node: TerrainComposableNode, route: PackedVector3Array = PackedVector3Array()) -> float:
	var corridor := corridor_of(node)
	if corridor != null:
		var line := route if not route.is_empty() else route_of(corridor)
		var length := 0.0
		for i in range(1, line.size()):
			length += Vector2(line[i].x - line[i - 1].x, line[i].z - line[i - 1].z).length()
		return length * corridor.domain_width
	var region := region_of(node)
	if region.is_empty():
		return INF
	var half := Raster.shape_half_extents(region["shape"], region["size"])
	return 4.0 * half.x * half.y

## Footprint outline as world XZ points (y = 0), closed for regions. Corridors return the centre line.
static func outline_of(node: TerrainComposableNode, route: PackedVector3Array = PackedVector3Array()) -> PackedVector3Array:
	var corridor := corridor_of(node)
	if corridor != null:
		return route if not route.is_empty() else route_of(corridor)
	var out := PackedVector3Array()
	var region := region_of(node)
	if region.is_empty():
		return out
	var xform: Transform3D = region["xform"]
	var half := Raster.shape_half_extents(region["shape"], region["size"])
	var steps := 64
	for i in steps + 1:
		var p := Vector2.from_angle(TAU * i / steps)
		if region["shape"] == TerrainTypes.RegionShape.RECTANGLE:
			p /= maxf(absf(p.x), absf(p.y))  # onto the unit square
		var world := xform * Vector3(p.x * half.x, 0.0, p.y * half.y)
		out.append(Vector3(world.x, 0.0, world.z))
	return out

## The two edges of a corridor: [param line] offset by [param half] to either side in XZ.
static func edges_of(line: PackedVector3Array, half: float) -> Array:
	var left := PackedVector3Array()
	var right := PackedVector3Array()
	for i in line.size():
		var along := line[mini(i + 1, line.size() - 1)] - line[maxi(i - 1, 0)]
		var side := Vector3(-along.z, 0.0, along.x).normalized() * half
		left.append(line[i] + side)
		right.append(line[i] - side)
	return [left, right]

# --- Wheel: pure functions ------------------------------------------------------------------------

## The property changes for one wheel gesture: [param what] is "height" (Shift+wheel, the node's
## main effect) or "size" (Ctrl+wheel), [param steps] the wheel notches (+ grows). Returns
## `{property: new value}` for [method nudge_target]; empty when there is nothing to do.
static func nudged(node: TerrainComposableNode, what: String, steps: int) -> Dictionary:
	if node is TerrainFieldNode:
		return _nudged_field(node, what, steps)
	if what != "size":
		return _nudged_effect(node, steps)
	var factor := pow(STEP, steps)
	if node is TerrainFlattenModifier:
		return {"footprint_size": (node.footprint_size * factor).max(MIN_SIZE)}
	if node is TerrainHoleNode:
		# The footprint only: a hole's Y is how deep it reaches, not how wide it is.
		return {"size": (node.size * Vector3(factor, 1.0, factor)).max(Vector3(MIN_SIZE.x, 0.0, MIN_SIZE.y))}
	var mask := mask_of(node)
	return {} if mask == null else {"size": (mask.size * factor).max(MIN_SIZE)}

## The object the properties of [method nudged] belong to: [param node] itself, or its region mask
## for the size of a masked modifier or a scatter patch.
static func nudge_target(node: TerrainComposableNode, what: String) -> Object:
	var mask: TerrainMaskRegion = mask_of(node) if what == "size" else null
	return mask if mask != null else node

static func _nudged_field(field: TerrainFieldNode, what: String, steps: int) -> Dictionary:
	var factor := pow(STEP, steps)
	var corridor := field.domain_kind == TerrainTypes.DomainKind.CORRIDOR
	if field.domain_kind == TerrainTypes.DomainKind.WHOLE_TERRAIN and what == "size":
		return {}
	# A road has no height of its own (it replaces the ground at its grade): both wheels size it.
	if corridor and (what == "size" or field.blend_mode == TerrainTypes.BlendMode.REPLACE):
		return {"domain_width": maxf(field.domain_width * factor, 0.5)}
	if what == "size":
		return {"region_size": (field.region_size * factor).max(MIN_SIZE)}
	var height := field.profile_height
	if absf(height) < 0.05:
		return {"profile_height": 0.25 * signf(steps)}
	return {"profile_height": height * factor}

## Shift+wheel on a node that is not a field: the one number that says how much it does. Smooth
## changes its strength, not its radius: that is the blur radius, not the size of the area. Roughen
## changes the amount of every relief layer, not its strength: that stops at 1, and rougher than
## drawn is the usual wish.
static func _nudged_effect(node: TerrainComposableNode, steps: int) -> Dictionary:
	var level := LEVEL_STEP * steps
	if node is TerrainFlattenModifier:
		# The target is the node's own height unless the mode says otherwise.
		if node.target_mode == TerrainFlattenModifier.TargetMode.NODE_HEIGHT:
			return {"global_position": node.global_position + Vector3.UP * level}
		return {"target_height": node.target_height + level}
	if node is TerrainSmoothModifier:
		var strength: float = clampf(node.strength + STRENGTH_STEP * steps, 0.0, 1.0)
		return {} if is_equal_approx(strength, node.strength) else {"strength": strength}
	if node is TerrainNoiseModifier:
		var layers: Array[TerrainReliefSource] = NoiseStack.scaled(node.relief_layers, pow(STEP, steps))
		return {} if layers.is_empty() else {"relief_layers": layers}
	if node is TerrainTerraceModifier:
		return {"step_height": maxf(node.step_height * pow(STEP, steps), 0.1)}
	if node is TerrainClampModifier:
		if node.use_max:
			return {"max_height": node.max_height + level}
		return {"min_height": node.min_height + level} if node.use_min else {}
	if node is TerrainRemapModifier:
		# Stretch or squeeze the output range around its middle: more or less relief.
		var middle: float = (node.output_min + node.output_max) * 0.5
		var half: float = (node.output_max - node.output_min) * 0.5 * pow(STEP, steps)
		return {} if is_zero_approx(half) else {"output_min": middle - half, "output_max": middle + half}
	return {}

## What Shift+wheel changes on [param node], for the hint line and the undo step. Empty when it
## changes nothing (a hole, a scatter patch).
static func height_word(node: TerrainComposableNode) -> String:
	if node is TerrainFlattenModifier:
		return "height"
	if node is TerrainSmoothModifier:
		return "strength"
	if node is TerrainNoiseModifier:
		return "roughness"
	if node is TerrainTerraceModifier:
		return "step height"
	if node is TerrainClampModifier:
		return "ceiling" if node.use_max else ("floor" if node.use_min else "")
	if node is TerrainRemapModifier:
		return "relief"
	var field := node as TerrainFieldNode
	if field == null:
		return ""
	if field.domain_kind == TerrainTypes.DomainKind.CORRIDOR and field.blend_mode == TerrainTypes.BlendMode.REPLACE:
		return "width"
	return "depth" if field.profile_height < 0.0 or field.blend_mode in [TerrainTypes.BlendMode.SUBTRACT, TerrainTypes.BlendMode.MIN] else "height"

## The hint line for [param node] under the pointer; [param click] is what a click selects.
static func hint_of(node: TerrainComposableNode, click: TerrainComposableNode = null, dragging: bool = false) -> String:
	if dragging:
		return "%s · Dragging · Esc cancels" % node.name
	var parts := PackedStringArray([String(node.name)])
	var other := click != null and click != node
	if not other:
		parts.append("Click selects")
	parts.append("Drag moves")
	var word := height_word(node)
	if not word.is_empty():
		parts.append("Shift+wheel: %s" % word)
	parts.append("Ctrl+wheel: size")
	if other:
		parts.append("Click selects %s" % click.name)
	return " · ".join(parts)

# --- Who is under the pointer ---------------------------------------------------------------------

static func _collect(node: Node, out: Array) -> void:
	for child in node.get_children():
		if child is TerrainGenerator:
			continue
		# Unowned children are the draw tool's live preview, not part of the scene.
		if child is TerrainComposableNode and child.enabled and child.owner != null:
			out.append(child)
		_collect(child, out)

## Every enabled node whose footprint contains a world position, smallest footprint first (equal
## ones in scene order).
func nodes_at(world: Vector3) -> Array[TerrainComposableNode]:
	var found: Array[TerrainComposableNode] = []
	if not world.is_finite() or not is_instance_valid(generator):
		return found
	var nodes: Array = []
	_collect(generator, nodes)
	var areas := PackedFloat64Array()
	for node: TerrainComposableNode in nodes:
		var route := _route(node)
		if coverage(node, world.x, world.z, route) <= 0.0:
			continue
		var area := area_of(node, route)
		var at := areas.size()
		while at > 0 and areas[at - 1] > area:
			at -= 1
		areas.insert(at, area)
		found.insert(at, node)
	return found

## The node a click at a world position selects: the smallest footprint that contains it.
func node_at(world: Vector3) -> TerrainComposableNode:
	var stack := nodes_at(world)
	return null if stack.is_empty() else stack[0]

## Who gets the pointer when footprints overlap. [param stack] is everything under it, smallest
## first ([method nodes_at]); [param selected] the one selected node, or null.
##
## 1. The smallest footprint wins. That is all there is to it between landforms, and it is always
##    what a click selects.
## 2. But a modifier, a hole or a scatter patch does not take a drag or the wheel from the selected
##    node it lies on. Such a node only changes what is already there, so pointing at it means
##    pointing at the hill below it as well, and a Smooth nearly as large as its hill would leave
##    no place to grab the hill by. Select the hill and all of it is the hill again; click the pad
##    on it to select the pad, and then the pad is what moves.
##
## The outline and the hint line always name the node a drag would move; when a click would select
## another one, the hint says which.
static func held(stack: Array[TerrainComposableNode], selected: Node) -> TerrainComposableNode:
	if stack.is_empty():
		return null
	# The stack is a typed array: asking it for any other type (the generator) is an engine error.
	if selected is TerrainComposableNode and stack.has(selected):
		for node in stack:
			if node == selected or node is TerrainFieldNode:
				return node
	return stack[0]

## Resampling a curve on every pointer move would be wasteful; a corridor's line only changes with
## its revision or its path transform.
func _route(node: TerrainComposableNode) -> PackedVector3Array:
	var field := corridor_of(node)
	if field == null:
		return PackedVector3Array()
	var path := field.get_domain_path_node()
	var key := [field.revision, path.global_transform if path and path.is_inside_tree() else Transform3D()]
	var cached: Array = _route_cache.get(field.get_instance_id(), [])
	if cached.size() == 2 and cached[0] == key:
		return cached[1]
	if _route_cache.size() > 256:
		_route_cache.clear()
	var line := route_of(field)
	_route_cache[field.get_instance_id()] = [key, line]
	return line

# --- Input ----------------------------------------------------------------------------------------

func is_dragging() -> bool:
	return not _drag.is_empty()

func clear() -> void:
	cancel()
	hover = null
	pointed = null

## Abort a drag in progress and put the node back.
func cancel() -> void:
	if _drag.is_empty():
		return
	var node: TerrainComposableNode = _drag["node"]
	if is_instance_valid(node) and _drag["moving"]:
		node.global_position = _drag["origin"]
	_drag = {}

## [param terrain_hit] is the pointer's hit on the terrain (non-finite when it misses). Returns true
## when the event was used and must not reach the editor.
func handle_input(camera: Camera3D, event: InputEvent, terrain_hit: Vector3) -> bool:
	if not is_instance_valid(hover) or not hover.is_inside_tree():
		hover = null
	if not is_instance_valid(pointed) or not pointed.is_inside_tree():
		pointed = null
	if is_dragging() and not is_instance_valid(_drag["node"]):
		_drag = {}
	if event is InputEventKey:
		# Esc during a drag is the only key taken: every other one is an editor shortcut.
		if is_dragging() and event.pressed and event.keycode == KEY_ESCAPE:
			cancel()
			return true
		return false
	if event is InputEventMouseMotion:
		if is_dragging():
			_move(camera, event.position)
			return true
		if event.button_mask == 0:
			_point(terrain_hit)
		return false
	if not event is InputEventMouseButton:
		return false
	var plain: bool = not (event.alt_pressed or event.shift_pressed or event.ctrl_pressed or event.meta_pressed)
	match event.button_index:
		MOUSE_BUTTON_LEFT:
			if not event.pressed:
				if not is_dragging():
					return false
				_release()
				return true
			if not plain or hover == null or not terrain_hit.is_finite() or on_gizmo(camera, event.position):
				return false
			_drag = {"node": hover, "click": pointed, "press": event.position, "grab": terrain_hit,
				"origin": hover.global_position, "moving": false}
			return true
		MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN:
			if hover == null or is_dragging() or event.alt_pressed or event.meta_pressed \
					or event.shift_pressed == event.ctrl_pressed:
				return false
			var what := "height" if event.shift_pressed else "size"
			# A node without a main effect (a hole, a scatter patch) leaves Shift+wheel to the editor.
			if what == "height" and height_word(hover).is_empty():
				return false
			if event.pressed:
				_nudge(hover, what, 1 if event.button_index == MOUSE_BUTTON_WHEEL_UP else -1)
			return true
	return false

## Work out [member hover] and [member pointed] for the pointer's hit on the terrain.
func _point(terrain_hit: Vector3) -> void:
	hover = null
	pointed = null
	if not _selection_allows():
		return
	var stack := nodes_at(terrain_hit)
	if stack.is_empty():
		return
	var selected := _selected_nodes()
	pointed = stack[0]
	hover = held(stack, selected[0] if selected.size() == 1 else null)

## The nodes selected in the editor. Outside the editor (the headless tests) there is no selection.
func _selected_nodes() -> Array[Node]:
	if not Engine.is_editor_hint():
		return []
	return EditorInterface.get_selection().get_selected_nodes()

## Make [param node] the editor's selection.
func _select(node: Node) -> void:
	if not Engine.is_editor_hint():
		return
	var selection := EditorInterface.get_selection()
	var selected := selection.get_selected_nodes()
	if selected.size() != 1 or selected[0] != node:
		selection.clear()
		selection.add_node(node)

## Grabbing is for terrain selections. With anything else selected (a route's Path3D being edited
## point by point, a light, a mesh) the viewport belongs to that node's own tools.
func _selection_allows() -> bool:
	for node in _selected_nodes():
		if not (node is TerrainGenerator or node is TerrainComposableNode):
			return false
	return true

## True when a press at [param screen] belongs to a gizmo of a selected node: the editor's transform
## gizmo at its origin, or one of Terrainy's handles.
func on_gizmo(camera: Camera3D, screen: Vector2) -> bool:
	var reach := _gizmo_reach()
	for node in _selected_nodes():
		if not node is Node3D or node is TerrainGenerator:
			continue
		var origin: Vector3 = node.global_position
		if not camera.is_position_behind(origin) and camera.unproject_position(origin).distance_to(screen) <= reach:
			return true
		if gizmos != null and gizmos.handle_near(node, camera, screen):
			return true
	return false

## How far from a selected node's origin a press still belongs to the transform gizmo, in pixels.
func _gizmo_reach() -> float:
	var settings := EditorInterface.get_editor_settings() if Engine.is_editor_hint() else null
	if settings and settings.has_setting("editors/3d/manipulator_gizmo_size"):
		return float(settings.get_setting("editors/3d/manipulator_gizmo_size")) * 1.2
	return 96.0

func _move(camera: Camera3D, screen: Vector2) -> void:
	if not _drag["moving"]:
		if screen.distance_to(_drag["press"]) < DRAG_PIXELS:
			return
		_drag["moving"] = true
	# Slide on the horizontal plane through the grabbed point: the terrain under the pointer is
	# changing as the node moves, so it cannot be the reference. The node keeps its height, and
	# with it a pad its level.
	var grab: Vector3 = _drag["grab"]
	var hit = Plane(Vector3.UP, grab.y).intersects_ray(camera.project_ray_origin(screen), camera.project_ray_normal(screen))
	if hit == null:
		return
	var reach: float = generator.terrain_size * 1.5
	var delta: Vector3 = hit - grab
	delta.y = 0.0
	if delta.length() > reach:
		return
	(_drag["node"] as TerrainComposableNode).global_position = _drag["origin"] + delta

func _release() -> void:
	var node: TerrainComposableNode = _drag["node"]
	var origin: Vector3 = _drag["origin"]
	var moved: bool = _drag["moving"] and not node.global_position.is_equal_approx(origin)
	# A drag keeps what it moved; a plain click goes to the smallest node under the pointer.
	var chosen: Node = node
	var click = _drag.get("click")
	if not _drag["moving"] and is_instance_valid(click) and click.is_inside_tree():
		chosen = click
	_drag = {}
	if moved and undo_redo:
		undo_redo.create_action("Terrainy: move %s" % node.name, UndoRedo.MERGE_DISABLE, node)
		undo_redo.add_do_property(node, "global_position", node.global_position)
		undo_redo.add_undo_property(node, "global_position", origin)
		undo_redo.commit_action(false)
	_select(chosen)

func _nudge(node: TerrainComposableNode, what: String, steps: int) -> void:
	var changes := nudged(node, what, steps)
	if changes.is_empty():
		return
	var target := nudge_target(node, what)
	if undo_redo == null:
		for property in changes:
			target.set(property, changes[property])
		return
	# Successive notches merge into one step.
	var word := height_word(node) if what == "height" else what
	undo_redo.create_action("Terrainy: %s of %s" % [word, node.name], UndoRedo.MERGE_ENDS, node)
	for property in changes:
		undo_redo.add_do_property(target, property, changes[property])
		undo_redo.add_undo_property(target, property, target.get(property))
	undo_redo.commit_action()

# --- Overlay --------------------------------------------------------------------------------------

func draw_overlay(overlay: Control, camera: Camera3D) -> void:
	var node: TerrainComposableNode = _drag["node"] if is_dragging() else hover
	if not is_instance_valid(node) or not node.is_inside_tree() or not is_instance_valid(generator):
		return
	var click: TerrainComposableNode = null
	if not is_dragging() and is_instance_valid(pointed) and pointed.is_inside_tree() and pointed != node:
		# What a click would select instead, drawn fainter below the node a drag moves.
		click = pointed
		_draw_outline(overlay, camera, click, 1.0)
	_draw_outline(overlay, camera, node, 2.0)
	var hint := hint_of(node, click, is_dragging())
	var font := ThemeDB.fallback_font
	var font_size := ThemeDB.fallback_font_size
	var at := Vector2(16, 48 + font_size)
	overlay.draw_string_outline(font, at, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, 4, OUTLINE)
	overlay.draw_string(font, at, hint, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size, INK)

func _draw_outline(overlay: Control, camera: Camera3D, node: TerrainComposableNode, width: float) -> void:
	var line := outline_of(node, _route(node))
	var lines: Array = [line]
	var corridor := corridor_of(node)
	if corridor != null:
		lines = edges_of(line, corridor.domain_width * 0.5)
	for points: PackedVector3Array in lines:
		var screen := PackedVector2Array()
		for point in points:
			# Drape the outline on the terrain so it reads as lying on the ground.
			var world := Vector3(point.x, 0.0, point.z)
			world.y = generator.get_height_at(world)
			if camera.is_position_behind(world):
				_stroke(overlay, screen, width)
				screen = PackedVector2Array()
				continue
			screen.append(camera.unproject_position(world))
		_stroke(overlay, screen, width)

static func _stroke(overlay: Control, points: PackedVector2Array, width: float = 2.0) -> void:
	if points.size() < 2:
		return
	overlay.draw_polyline(points, OUTLINE, width + 3.0, true)
	overlay.draw_polyline(points, INK, width, true)
