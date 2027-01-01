extends RefCounted

## Turns the scene tree under a [Terrain] into an [code]EncodedStack[/code].
##
## The rule is one sentence: a node acts only inside its parent, top to bottom. A [TerrainArea] or
## [TerrainPath] says where, a [TerrainEffect] says what, and the [Terrain] itself is "everywhere".
## Plain [Node3D]s are folders. Surfaces run after all heights, in the same order, so what they ask
## about slope and height is the finished ground.
##
## Main thread only, no rendering: it runs headless too.

const EncodedStack = preload("res://addons/terrainy_live/core/encoded_stack.gd")

enum Stage { CLEAR, HEIGHT, BLUR_X, BLUR_Z, GROUND, EVEN, SURFACE, OUTPUT, CHUNKS, FALL, UNCOVER }

const CHUNK := 64
const LUT_SIZE := 256
## Route segments under one bounding box.
const BLOCK := 16
## As many layers as every GPU can put in one texture array. Only those in use cost anything.
const MAX_MATERIALS := 256
const MAX_BLUR := 64

## Where an effect acts, as the encoder needs it while it walks the tree.
class Place:
	extends RefCounted
	var id := 0
	var kind := 0
	## Samples it can reach, its parents' reach included.
	var rect := Rect2i()
	## Path or area: index of its first point, and how many.
	var first_point := 0
	var point_count := 0
	## Metres between two points of a path.
	var spacing := 1.0

var out: EncodedStack
var _to_terrain: Transform3D
var _surfaces: Array = []
var _lut_index := {}
var _noise_seed := 0

static func encode(terrain: Terrain) -> EncodedStack:
	return new()._encode(terrain)

func _encode(terrain: Terrain) -> EncodedStack:
	out = EncodedStack.new()
	out.cells = terrain.cells()
	out.cell = terrain.size / out.cells
	_to_terrain = terrain.global_transform.affine_inverse()
	_noise_seed = terrain.noise_seed
	var full := Rect2i(0, 0, out.samples(), out.samples())
	_step(Stage.CLEAR, full)
	var everywhere := Place.new()
	everywhere.id = _put_where([0, 0, -1, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0, 0, 0, 0])
	everywhere.rect = full
	_walk(terrain, everywhere)
	_cover(full)
	_step(Stage.OUTPUT, full)
	var side := out.cells / CHUNK
	_step(Stage.CHUNKS, Rect2i(0, 0, side, side))
	out.seal()
	return out

func _walk(node: Node, place: Place) -> void:
	for child in node.get_children():
		if child is TerrainEffect:
			if child.enabled:
				_effect(child, place)
		elif child is TerrainArea or child is TerrainPath:
			if child.visible:
				var inner := _area(child, place) if child is TerrainArea else _path(child, place)
				if inner != null and inner.rect.has_area():
					_walk(child, inner)
		elif child is Terrain:
			pass
		elif child is Node3D and child.visible and not (child is VisualInstance3D or child is CollisionObject3D):
			_walk(child, place)

# --- Where ----------------------------------------------------------------------------------

func _area(area: TerrainArea, parent: Place) -> Place:
	var at := area.plane_transform(_to_terrain)
	if is_zero_approx(at.determinant()):
		return null
	var half := area.size * 0.5
	var place := Place.new()
	place.kind = 1
	var bounds := Rect2(at * -half, Vector2.ZERO)
	for corner: Vector2 in [Vector2(half.x, -half.y), half, Vector2(-half.x, half.y)]:
		bounds = bounds.expand(at * corner)
	place.rect = _samples_in(bounds).intersection(parent.rect)
	place.first_point = out.points.size() / 4
	place.point_count = 1
	var y := (_to_terrain * area.global_position).y
	out.points.append_array([at.origin.x, y, at.origin.y, 0.0])
	var inv := at.affine_inverse()
	place.id = _put_where([1, area.shape, parent.id, area.softness, inv.x.x, inv.y.x, inv.origin.x, half.x,
		inv.x.y, inv.y.y, inv.origin.y, half.y, place.first_point, 1, 0, 0])
	return place

func _path(path: TerrainPath, parent: Place) -> Place:
	var line := path.line(_to_terrain, out.cell)
	if line.size() < 2:
		return null
	var place := Place.new()
	place.kind = 2
	place.spacing = path.line_spacing
	var head := out.points.size() / 4
	var bounds := Rect2(line[0].x, line[0].z, 0.0, 0.0)
	for b in (line.size() - 2) / BLOCK + 1:
		var box := Rect2(line[b * BLOCK].x, line[b * BLOCK].z, 0.0, 0.0)
		for i in range(b * BLOCK + 1, mini((b + 1) * BLOCK, line.size() - 1) + 1):
			box = box.expand(Vector2(line[i].x, line[i].z))
		out.points.append_array([box.position.x, box.position.y, box.end.x, box.end.y])
		bounds = bounds.merge(box)
	place.first_point = out.points.size() / 4
	place.point_count = line.size()
	for p in line:
		out.points.append_array([p.x, p.y, p.z, 0.0])
	var half := path.width * 0.5
	place.rect = _samples_in(bounds.grow(half)).intersection(parent.rect)
	place.id = _put_where([2, 0, parent.id, path.softness, 1.0, 0.0, 0.0, half, 0.0, 1.0, 0.0, half,
		head, line.size(), 0, 0])
	return place

## The samples inside [param bounds] (metres in the terrain's own space), one to spare all round.
func _samples_in(bounds: Rect2) -> Rect2i:
	var middle := Vector2.ONE * out.cells * 0.5
	var from := (bounds.position / out.cell + middle).floor() - Vector2.ONE
	var to := (bounds.end / out.cell + middle).ceil() + Vector2.ONE
	from = from.clampf(0.0, out.cells + 1)
	to = to.clampf(-1.0, out.cells)
	return Rect2i(Vector2i(from), Vector2i(to - from) + Vector2i.ONE) if to.x >= from.x and to.y >= from.y else Rect2i()

# --- What -----------------------------------------------------------------------------------

func _effect(effect: TerrainEffect, place: Place) -> void:
	if effect is TerrainSurface:
		_surfaces.append([effect, place])
	elif effect is TerrainRaise:
		_height(_put_op([place.id, 0, _lut(effect.curve()), 0], [effect.height]), place)
	elif effect is TerrainRoughen:
		_height(_put_op([place.id, 2, _noise(effect.style, effect.feature_size, effect.detail, effect.warp, effect.stretch, effect.noise_seed), 0],
			[effect.amount, effect.toward_middle]), place)
	elif effect is TerrainSmooth:
		_smooth(effect, place)
	elif effect is TerrainLevel:
		_level(effect, place)

func _height(op: int, place: Place) -> void:
	_step(Stage.HEIGHT, place.rect, op)

func _smooth(effect: TerrainSmooth, place: Place) -> void:
	var r := clampi(roundi(effect.radius / out.cell), 1, MAX_BLUR)
	var full := Rect2i(0, 0, out.samples(), out.samples())
	# The second pass reads r rows beyond the area, so the first one has to fill them.
	var rows := Rect2i(place.rect.position - Vector2i(0, r), place.rect.size + Vector2i(0, 2 * r)).intersection(full)
	_step(Stage.BLUR_X, rows, 0, 0, 1, r)
	_step(Stage.BLUR_Z, place.rect, 0, 1, 2, r)
	_height(_put_op([place.id, 3, 0, 0], [effect.strength]), place)

func _level(effect: TerrainLevel, place: Place) -> void:
	var target := effect.offset
	var source := 0
	if place.kind == 1:
		if effect.follow_ground:
			source = 3
			_step(Stage.GROUND, Rect2i(0, 0, 1, 1), 0, 0, 0, 0, place.first_point, 1)
			# The shader finds the sample through the area's first point.
		else:
			target += out.points[place.first_point * 4 + 1]
	elif place.kind == 2:
		source = 1
		if effect.follow_ground:
			source = 2
			_step(Stage.GROUND, Rect2i(0, 0, 1, 1), 0, 0, 0, 0, place.first_point, place.point_count)
			if effect.downhill:
				_step(Stage.FALL, Rect2i(0, 0, 1, 1), 0, 0, 0, 0, place.first_point, place.point_count)
			_step(Stage.EVEN, Rect2i(0, 0, 1, 1), 0, 0, 0, roundi(effect.even_out * 0.5 / place.spacing), place.first_point, place.point_count)
	_height(_put_op([place.id, 1, effect.only, source], [target, effect.strength]), place)

## The materials are numbered in tree order, but the surfaces run from the top down.
func _cover(full: Rect2i) -> void:
	var slots := PackedInt32Array()
	for entry in _surfaces:
		slots.append(_slot(entry[0]))
	if not out.materials.is_empty():
		_step(Stage.UNCOVER, full)
	for i in range(_surfaces.size() - 1, -1, -1):
		if slots[i] >= 0:
			_surface(_surfaces[i][0], _surfaces[i][1], slots[i])

func _slot(effect: TerrainSurface) -> int:
	if effect.material == null:
		return -1
	var slot := out.materials.find(effect.material)
	if slot < 0:
		if out.materials.size() == MAX_MATERIALS:
			push_warning("[Terrainy] A terrain can use %d materials; '%s' is left out." % [MAX_MATERIALS, effect.name])
			return -1
		slot = out.materials.size()
		out.materials.append(effect.material)
	return slot

func _surface(effect: TerrainSurface, place: Place, slot: int) -> void:
	var ragged := _noise(0, 9.0, 3, 0.0, 1.0, 101) if effect.ragged > 0.0 else 0
	_step(Stage.SURFACE, place.rect, _put_op([place.id, 4, slot, ragged], [effect.strength, effect.slope_from, effect.slope_to,
		effect.slope_blend, effect.height_from, effect.height_to, effect.height_blend, effect.ragged]))

# --- Bytes ----------------------------------------------------------------------------------

func _put_where(values: Array) -> int:
	_put(out.wheres, values)
	out.where_count += 1
	return out.where_count - 1

func _put_op(ints: Array, floats: Array) -> int:
	_put(out.ops, ints)
	for i in 12:
		out.ops.put_float(floats[i] if i < floats.size() else 0.0)
	out.op_count += 1
	return out.op_count - 1

static func _put(to: StreamPeerBuffer, values: Array) -> void:
	for v in values:
		if v is float:
			to.put_float(v)
		else:
			to.put_32(v)

func _lut(curve: Curve) -> int:
	if _lut_index.has(curve):
		return _lut_index[curve]
	var from := out.luts.size()
	_lut_index[curve] = from
	for i in LUT_SIZE:
		out.luts.append(curve.sample(lerpf(curve.min_domain, curve.max_domain, float(i) / (LUT_SIZE - 1))))
	return from

func _noise(style: TerrainRoughen.Style, feature_size: float, detail: int, warp: float, stretch: float, seed_value: int) -> int:
	var kind: Array = TerrainRoughen.STYLES[style]
	_put(out.noises, [kind[0], kind[1], detail, int(hash([_noise_seed, seed_value]) & 0x7fffffff), 1.0 / maxf(feature_size, 0.01), warp, stretch, kind[2], kind[3]])
	out.noise_count += 1
	return out.noise_count - 1

func _step(stage: Stage, rect: Rect2i, op := 0, src := 0, dst := 0, r := 0, first := 0, count := 0) -> void:
	if not rect.has_area():
		return
	var pc := StreamPeerBuffer.new()
	_put(pc, [stage, op, rect.position.x, rect.position.y, rect.size.x, rect.size.y, out.samples(), src, dst, r, float(out.cell),
		-0.5 * out.cell * out.cells, first, count, 0, 0])
	out.steps.append(pc.data_array)
	out.groups.append(Vector3i(ceili(count / 64.0), 1, 1) if count > 0 else Vector3i(ceili(rect.size.x / 8.0), ceili(rect.size.y / 8.0), 1))
