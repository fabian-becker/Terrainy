@tool
@icon("res://addons/terrainy_live/icons/terrain.svg")
class_name Terrain
extends Node3D

## A square of ground, made by the nodes below it.
##
## The scene tree is the recipe, read top to bottom: a [TerrainArea] or a [TerrainPath] says where,
## the effects inside it say what. Every edit runs the whole recipe again on the GPU, so what is on
## screen is always the result. Collision and [method height_at] follow a moment after the last edit.
##
## Saving the scene saves the finished ground with it, and a game starts from that.

## The ground on screen changed.
signal updated
## [method height_at], [method raycast] and collision have caught up with the screen.
signal settled

const StackEncoder = preload("res://addons/terrainy_live/core/stack_encoder.gd")
const EncodedStack = preload("res://addons/terrainy_live/core/encoded_stack.gd")
const StackGPU = preload("res://addons/terrainy_live/core/stack_gpu.gd")
const GroundView = preload("res://addons/terrainy_live/core/ground_view.gd")
const GroundBody = preload("res://addons/terrainy_live/core/ground_body.gd")
const Heights = preload("res://addons/terrainy_live/core/heights.gd")

const CHUNK := 64
const MAX_CELLS := 4096
## Milliseconds without an edit before the CPU's copy and collision follow.
const SETTLE_MSEC := 120

## Metres along one side. You can type more than the slider offers. What is limited is the number of
## cells, 4096 along a side: 4096 m with a [member cell_size] of 1 m, 8192 m with 2 m.
@export_range(16.0, 4096.0, 1.0, "or_greater", "suffix:m") var size := 256.0:
	set(value):
		size = maxf(value, 1.0)
		request_update()
		update_configuration_warnings()
		update_gizmos()

## Metres between two height samples. Smaller is finer and costs more. Rounded so that the terrain
## is a whole number of 64-cell chunks. With more than 4096 cells along a side they get larger than this.
@export_range(0.1, 8.0, 0.05, "or_greater", "suffix:m") var cell_size := 1.0:
	set(value):
		cell_size = maxf(value, 0.01)
		request_update()
		update_configuration_warnings()
		update_gizmos()

## Another number, another terrain from the same nodes.
@export var noise_seed := 0:
	set(value):
		noise_seed = value
		request_update()

@export_group("Collision")
@export var collision_enabled := true:
	set(value):
		collision_enabled = value
		_reset_body()
@export_flags_3d_physics var collision_layer := 1:
	set(value):
		collision_layer = value
		_reset_body()
@export_flags_3d_physics var collision_mask := 1:
	set(value):
		collision_mask = value
		_reset_body()
@export var physics_material: PhysicsMaterial:
	set(value):
		physics_material = value
		_reset_body()

## The finished ground as of the last save. Written by [method save_data].
@export_storage var data: TerrainData

var _gpu: StackGPU
var _view: GroundView
var _body: GroundBody
var _heights := Heights.new()
var _stack: EncodedStack
var _materials: Array[TerrainMaterial] = []
var _hashes := PackedInt64Array()
var _dirty := false
var _run := 0
## Run the CPU's copy belongs to, and the one it was last asked for.
var _settled_run := 0
var _asked_run := 0
var _chunks_run := 0
var _chunks := PackedFloat32Array()
var _last_edit := 0
var _body_busy := false
var _moving_body := false

func _init() -> void:
	set_notify_transform(true)

func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_WORLD:
			_make_view()
			_view.set_world(get_world_3d().scenario)
			_view.set_transform(global_transform)
			_view.set_visible(is_visible_in_tree())
		NOTIFICATION_EXIT_WORLD:
			_view.set_world(RID())
		NOTIFICATION_READY:
			_start()
		NOTIFICATION_TRANSFORM_CHANGED:
			if _view != null:
				_view.set_transform(global_transform)
		NOTIFICATION_VISIBILITY_CHANGED:
			if _view != null and is_inside_tree():
				_view.set_visible(is_visible_in_tree())
		NOTIFICATION_CHILD_ORDER_CHANGED:
			# The collision body is a child as well, but not part of the recipe.
			if not _moving_body:
				request_update()
		NOTIFICATION_PROCESS:
			_tick()
		NOTIFICATION_EDITOR_PRE_SAVE:
			save_data()
		NOTIFICATION_PREDELETE:
			if _view != null:
				_view.free_all()
			if _gpu != null:
				_gpu.free_all()

# --- Asking about the ground ----------------------------------------------------------------

## Height samples minus one along a side.
func cells() -> int:
	return clampi(ceili(size / cell_size / CHUNK - 0.0001), 1, MAX_CELLS / CHUNK) * CHUNK

## Global height of the ground at a global position.
func height_at(where: Vector3) -> float:
	var p := to_local(where)
	return to_global(Vector3(p.x, _heights.height(Vector2(p.x, p.z)), p.z)).y

## Global direction the ground faces at a global position.
func normal_at(where: Vector3) -> Vector3:
	var p := to_local(where)
	return (global_basis.inverse().transposed() * _heights.normal(Vector2(p.x, p.z))).normalized()

## Where a ray meets the ground, or [constant Vector3.INF]. Global, and without physics.
func raycast(from: Vector3, direction: Vector3) -> Vector3:
	var inv := global_transform.affine_inverse()
	var hit := _heights.raycast(inv * from, inv.basis * direction)
	return to_global(hit) if hit.is_finite() else hit

## The ground as it is now. It is replaced on every change, so what you keep stays as it was.
func ground() -> Heights:
	return _heights

## True while the ground on screen is ahead of [method height_at] and collision.
func is_busy() -> bool:
	return _dirty or _settled_run != _run or _body_busy

# --- Updating -------------------------------------------------------------------------------

## Run the nodes again on the next frame. Every setter calls this; call it yourself only after
## changing something the terrain cannot see.
func request_update() -> void:
	_dirty = true
	_last_edit = Time.get_ticks_msec()
	if is_node_ready():
		set_process(true)

## Run the nodes now instead of on the next frame.
func update_now() -> void:
	_dirty = false
	if not is_inside_tree() or not StackGPU.available():
		return
	var stack := StackEncoder.encode(self)
	if _stack != null and _stack.signature == stack.signature and _materials == stack.materials and _gpu != null:
		return
	if _gpu == null:
		_gpu = StackGPU.new()
		_gpu.on_chunks = _on_chunks
		_gpu.on_heights = _on_heights
	_stack = stack
	_run += 1
	_view.set_grid(stack.cells, stack.cell)
	_gpu.run(stack, _run)
	_view.set_maps(_gpu.height_map, _gpu.normal_map, _gpu.splat_map)
	_set_materials(stack.materials)
	_view.poke()
	set_process(true)
	updated.emit()

## A [TerrainMaterial] in use was edited: a new look, the same ground.
func materials_changed() -> void:
	if _view != null:
		_view.set_materials(_materials)

func _make_view() -> void:
	if _view == null:
		_view = GroundView.new()

func _set_materials(materials: Array[TerrainMaterial]) -> void:
	_materials = materials
	_view.set_materials(materials)

func _start() -> void:
	if data != null and (not Engine.is_editor_hint() or not StackGPU.available()):
		var stack := StackEncoder.encode(self)
		if stack.signature == data.signature or not StackGPU.available():
			_use_data(stack)
			return
	if not StackGPU.available():
		push_warning("[Terrainy] '%s' has no saved ground and this renderer cannot compute it. Open the scene in the editor with Forward+ or Mobile and save it." % name)
		_dirty = false
		return
	request_update()

func _use_data(stack: EncodedStack) -> void:
	_dirty = false
	_stack = stack
	_view.set_grid(data.cells, size / data.cells)
	var splats := Texture2DArray.new()
	splats.create_from_images(data.splats)
	_view.set_maps(ImageTexture.create_from_image(data.heights), ImageTexture.create_from_image(data.normals), splats)
	_set_materials(stack.materials)
	var heights := Heights.new()
	heights.samples = data.cells + 1
	heights.cell = size / data.cells
	heights.values = data.heights.get_data().to_float32_array()
	var side := data.cells / CHUNK
	for i in side * side:
		var rect := Rect2i(Vector2i(i % side, i / side) * CHUNK, Vector2i.ONE * (CHUNK + 1))
		var low := INF
		var high := -INF
		for z in range(rect.position.y, rect.end.y):
			var row := Array(heights.values.slice(z * heights.samples + rect.position.x, z * heights.samples + rect.end.x))
			low = minf(low, row.min())
			high = maxf(high, row.max())
		heights.ranges.append(Vector2(low, high))
	_heights = heights
	_view.set_ranges(heights.ranges)
	_update_body(PackedInt32Array(range(side * side)))
	if _body != null:
		_body.work(true)
	_body_busy = false
	set_process(false)
	settled.emit()

func _tick() -> void:
	if _dirty:
		update_now()
	if _body_busy:
		_body_busy = not _body.work()
		if not _body_busy and _settled_run == _run:
			settled.emit()
	if _gpu != null and _settled_run != _run:
		if _asked_run != _run and Time.get_ticks_msec() - _last_edit >= SETTLE_MSEC:
			_asked_run = _run
			_gpu.read_heights(_run)
		# The GPU answers when a frame is drawn, and the editor draws none while nothing changes.
		_view.poke()
	elif not _body_busy and not _dirty:
		set_process(false)

func _on_chunks(run: int, chunks: PackedFloat32Array) -> void:
	if run < _chunks_run:
		return
	_chunks_run = run
	_chunks = chunks
	if run == _run:
		_view.set_ranges(_ranges())

func _ranges() -> PackedVector2Array:
	var out := PackedVector2Array()
	for i in range(0, _chunks.size(), 4):
		out.append(Vector2(_chunks[i], _chunks[i + 1]))
	return out

func _on_heights(run: int, values: PackedFloat32Array) -> void:
	if run != _run or _chunks_run != _run:
		_asked_run = 0
		return
	var heights := Heights.new()
	heights.samples = _stack.samples()
	heights.cell = _stack.cell
	heights.values = values
	heights.ranges = _ranges()
	_heights = heights
	_settled_run = run
	var hashes := PackedInt64Array()
	var changed := PackedInt32Array()
	for i in heights.ranges.size():
		hashes.append(int(_chunks[i * 4 + 2]) | int(_chunks[i * 4 + 3]) << 16)
		if i >= _hashes.size() or hashes[i] != _hashes[i]:
			changed.append(i)
	_hashes = hashes
	_update_body(changed)
	if not _body_busy:
		settled.emit()

# --- Collision ------------------------------------------------------------------------------

func _update_body(chunks: PackedInt32Array) -> void:
	if not collision_enabled or _heights.is_empty():
		return
	if _body == null:
		_body = GroundBody.new()
		_body.name = "Ground"
		_body.collision_layer = collision_layer
		_body.collision_mask = collision_mask
		_body.physics_material_override = physics_material
		_moving_body = true
		add_child(_body, false, INTERNAL_MODE_BACK)
		_moving_body = false
	_body.set_heights(_heights, chunks)
	_body_busy = true
	set_process(true)

func _reset_body() -> void:
	if _body != null:
		_moving_body = true
		_body.free()
		_moving_body = false
		_body = null
		_body_busy = false
	if is_node_ready():
		_update_body(PackedInt32Array())

# --- Saving ---------------------------------------------------------------------------------

## Where [method save_data] writes: next to the scene, named after the scene and this node. Empty
## while the scene has no file.
func data_path() -> String:
	var root: Node = owner if owner != null else self
	if root.scene_file_path.is_empty():
		return ""
	var part := "ground" if root == self else str(root.get_path_to(self)).replace("/", "_").to_snake_case()
	return "%s.%s.res" % [root.scene_file_path.get_basename(), part]

## Write the finished ground next to the scene. Runs by itself when the editor saves the scene.
func save_data() -> Error:
	if not is_inside_tree() or not StackGPU.available():
		return ERR_UNAVAILABLE
	var root: Node = owner if owner != null else self
	if Engine.is_editor_hint() and root != get_tree().edited_scene_root:
		return ERR_SKIP
	var path := data_path()
	if path.is_empty():
		return ERR_UNCONFIGURED
	# A node that is not saved with the scene, such as a hill being drawn, is not in the saved ground.
	var passing := get_children().filter(func(c): return Engine.is_editor_hint() and c.owner == null and c is Node3D and c.visible)
	for child in passing:
		child.visible = false
	update_now()
	var err := _write_data(path)
	for child in passing:
		child.visible = true
	return err

func _write_data(path: String) -> Error:
	if data != null and data.resource_path == path and data.signature == _stack.signature and FileAccess.file_exists(path):
		return OK
	var maps := _gpu.read_maps()
	if maps.is_empty():
		return ERR_CANT_ACQUIRE_RESOURCE
	var made := TerrainData.new()
	made.cells = _stack.cells
	made.signature = _stack.signature
	made.heights = maps["heights"]
	made.normals = maps["normals"]
	made.splats.assign(maps["splats"])
	var err := ResourceSaver.save(made, path, ResourceSaver.FLAG_COMPRESS)
	if err != OK:
		push_error("[Terrainy] Could not save the ground of '%s' to %s (error %d)." % [name, path, err])
		return err
	made.take_over_path(path)
	data = made
	return OK

## A number for a text: two decimals at most, and none that are zero.
static func short(value: float) -> String:
	return String.num(value, 2).trim_suffix(".0")

func _get_configuration_warnings() -> PackedStringArray:
	var out := PackedStringArray()
	if not StackGPU.available():
		out.append("This renderer cannot compute a terrain. Edit it with Forward+ or Mobile; the saved ground is shown.")
	var real := size / cells()
	if real > cell_size * 1.0001:
		out.append("%s m is too large for a Cell Size of %s m: a terrain has at most %d cells along a side. They are %s m now. Set Cell Size to at least that, or make the terrain smaller." \
			% [short(size), short(cell_size), MAX_CELLS, short(real)])
	return out
