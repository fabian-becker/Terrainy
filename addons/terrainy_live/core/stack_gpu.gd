extends RefCounted

## Runs an [code]EncodedStack[/code] on the GPU and keeps the result there, as textures the ground
## shader reads. The CPU gets a copy only when it asks for one, a few frames later.
##
## Public methods are for the main thread; the ones ending in "_rt" run on the render thread.

const EncodedStack = preload("res://addons/terrainy_live/core/encoded_stack.gd")
const SHADER_PATH := "res://addons/terrainy_live/shaders/stack.glsl"
const CHUNK := 64
const HEIGHT_LAYERS := 3

enum { HEIGHTS, SPLATS, CHUNKS, WHERES, OPS, NOISES, LUTS, POINTS, GROUND, BUFFERS }

var height_map := Texture2DRD.new()
var normal_map := Texture2DRD.new()
var splat_map := Texture2DArrayRD.new()

## Called on the main thread with (run, chunks): min, max and a two-part hash per chunk.
var on_chunks := Callable()
## Called on the main thread with (run, heights).
var on_heights := Callable()

var _rd: RenderingDevice
var _shader := RID()
var _pipeline := RID()
var _set := RID()
var _buffers: Array[RID] = []
var _capacity := PackedInt64Array()
var _textures: Array[RID] = [RID(), RID(), RID()]
var _cells := 0
var _layers := 0

## False without a rendering device: headless, or the Compatibility renderer.
static func available() -> bool:
	return RenderingServer.get_rendering_device() != null

## Compute [param stack]. The ground is on screen with the next frame that is drawn.
func run(stack: EncodedStack, id: int) -> void:
	RenderingServer.call_on_render_thread(_run_rt.bind(stack, id))

## Ask for the heights of the last run.
func read_heights(id: int) -> void:
	RenderingServer.call_on_render_thread(_read_heights_rt.bind(id))

## The finished maps, waiting for the GPU: [code]{heights, normals, splats}[/code] as images.
func read_maps() -> Dictionary:
	var out := {}
	RenderingServer.call_on_render_thread(_read_maps_rt.bind(out))
	RenderingServer.force_sync()
	return out

func free_all() -> void:
	on_chunks = Callable()
	on_heights = Callable()
	RenderingServer.call_on_render_thread(_free_rt.bind(self))

# --- Render thread --------------------------------------------------------------------------

func _run_rt(stack: EncodedStack, id: int) -> void:
	if _rd == null:
		_rd = RenderingServer.get_rendering_device()
		var file: RDShaderFile = load(SHADER_PATH)
		_shader = _rd.shader_create_from_spirv(file.get_spirv())
		_pipeline = _rd.compute_pipeline_create(_shader)
		_buffers.resize(BUFFERS)
		_capacity.resize(BUFFERS)
	var n := stack.samples()
	var side := stack.cells / CHUNK
	_make_textures_rt(stack)
	_reserve_rt(HEIGHTS, n * n * 4 * HEIGHT_LAYERS)
	_reserve_rt(SPLATS, n * n * 4 * stack.splat_layers())
	_reserve_rt(CHUNKS, side * side * 16)
	_reserve_rt(GROUND, stack.points.size())
	_write_rt(WHERES, stack.wheres.data_array)
	_write_rt(OPS, stack.ops.data_array)
	_write_rt(NOISES, stack.noises.data_array)
	_write_rt(LUTS, stack.luts.to_byte_array())
	_write_rt(POINTS, stack.points.to_byte_array())
	if not _set.is_valid() or not _rd.uniform_set_is_valid(_set):
		_set = _rd.uniform_set_create(_uniforms_rt(), _shader, 0)
	var list := _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _pipeline)
	_rd.compute_list_bind_uniform_set(list, _set, 0)
	for i in stack.steps.size():
		_rd.compute_list_set_push_constant(list, stack.steps[i], EncodedStack.STEP_BYTES)
		var g := stack.groups[i]
		_rd.compute_list_dispatch(list, g.x, g.y, g.z)
		_rd.compute_list_add_barrier(list)
	_rd.compute_list_end()
	_rd.buffer_get_data_async(_buffers[CHUNKS], _got_chunks.bind(self, id), 0, side * side * 16)

func _make_textures_rt(stack: EncodedStack) -> void:
	if stack.cells == _cells and stack.splat_layers() == _layers:
		return
	_drop_textures_rt()
	_cells = stack.cells
	_layers = stack.splat_layers()
	_textures[0] = _texture_rt(RenderingDevice.DATA_FORMAT_R32_SFLOAT, 0)
	_textures[1] = _texture_rt(RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, 0)
	_textures[2] = _texture_rt(RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM, _layers)
	height_map.texture_rd_rid = _textures[0]
	normal_map.texture_rd_rid = _textures[1]
	splat_map.texture_rd_rid = _textures[2]

func _texture_rt(format: RenderingDevice.DataFormat, layers: int) -> RID:
	var f := RDTextureFormat.new()
	f.format = format
	f.width = _cells + 1
	f.height = _cells + 1
	f.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT \
		| RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	if layers > 0:
		f.texture_type = RenderingDevice.TEXTURE_TYPE_2D_ARRAY
		f.array_layers = layers
	return _rd.texture_create(f, RDTextureView.new())

func _drop_textures_rt() -> void:
	height_map.texture_rd_rid = RID()
	normal_map.texture_rd_rid = RID()
	splat_map.texture_rd_rid = RID()
	for i in _textures.size():
		if _textures[i].is_valid():
			_rd.free_rid(_textures[i])
		_textures[i] = RID()

## Make sure buffer [param which] holds [param bytes]. It grows by half as much again, so drawing a
## route does not make a new buffer for every point.
func _reserve_rt(which: int, bytes: int) -> void:
	bytes = maxi(bytes, 64)
	if _capacity[which] >= bytes:
		return
	if _buffers[which].is_valid():
		_rd.free_rid(_buffers[which])
		bytes = bytes * 3 / 2 if which >= WHERES else bytes
	bytes = (bytes + 63) / 64 * 64
	_buffers[which] = _rd.storage_buffer_create(bytes)
	_capacity[which] = bytes

func _write_rt(which: int, data: PackedByteArray) -> void:
	_reserve_rt(which, data.size())
	if not data.is_empty():
		_rd.buffer_update(_buffers[which], 0, data.size(), data)

func _uniforms_rt() -> Array[RDUniform]:
	var out: Array[RDUniform] = []
	for i in BUFFERS + _textures.size():
		var u := RDUniform.new()
		u.binding = i
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER if i < BUFFERS else RenderingDevice.UNIFORM_TYPE_IMAGE
		u.add_id(_buffers[i] if i < BUFFERS else _textures[i - BUFFERS])
		out.append(u)
	return out

func _read_heights_rt(id: int) -> void:
	if _rd != null and _cells > 0:
		_rd.buffer_get_data_async(_buffers[HEIGHTS], _got_heights.bind(self, id), 0, (_cells + 1) * (_cells + 1) * 4)

func _read_maps_rt(out: Dictionary) -> void:
	if _rd == null or _cells == 0:
		return
	var n := _cells + 1
	out["heights"] = Image.create_from_data(n, n, false, Image.FORMAT_RF, _rd.texture_get_data(_textures[0], 0))
	out["normals"] = Image.create_from_data(n, n, false, Image.FORMAT_RGH, _rd.texture_get_data(_textures[1], 0))
	var splats: Array[Image] = []
	for i in _layers:
		splats.append(Image.create_from_data(n, n, false, Image.FORMAT_RGBA8, _rd.texture_get_data(_textures[2], i)))
	out["splats"] = splats

# Static, with the runner as an argument: a Callable to a method does not keep a RefCounted alive,
# a bound argument does, and the terrain may be gone before the GPU answers.

static func _got_chunks(data: PackedByteArray, gpu: RefCounted, id: int) -> void:
	if gpu.on_chunks.is_valid():
		gpu.on_chunks.call_deferred(id, data.to_float32_array())

static func _got_heights(data: PackedByteArray, gpu: RefCounted, id: int) -> void:
	if gpu.on_heights.is_valid():
		gpu.on_heights.call_deferred(id, data.to_float32_array())

static func _free_rt(gpu: RefCounted) -> void:
	if gpu._rd == null:
		return
	gpu._drop_textures_rt()
	for rid: RID in gpu._buffers + [gpu._pipeline, gpu._shader]:
		if rid.is_valid():
			gpu._rd.free_rid(rid)
	gpu._rd = null
