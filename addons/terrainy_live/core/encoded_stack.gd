extends RefCounted

## One terrain as plain data: what [code]stack_encoder.gd[/code] makes of the scene tree and what
## [code]stack_gpu.gd[/code] runs. Nothing in here points at a node.

## Bytes of one [code]Step[/code] push constant.
const STEP_BYTES := 64
## Where in it the number of splat layers is.
const LAYERS_AT := 56

## Cells per side; there are [code]cells + 1[/code] height samples.
var cells := 0
## Metres per cell.
var cell := 1.0
var wheres := StreamPeerBuffer.new()
var ops := StreamPeerBuffer.new()
var noises := StreamPeerBuffer.new()
var luts := PackedFloat32Array()
## x, own height, z, and room for the evened ground.
var points := PackedFloat32Array()
## Push constants and work groups of every step, in order.
var steps: Array[PackedByteArray] = []
var groups: Array[Vector3i] = []
## The [TerrainMaterial]s the surface weights stand for, by slot.
var materials: Array[TerrainMaterial] = []
var where_count := 0
var op_count := 0
var noise_count := 0
## Equal for two stacks that give the same ground, also in another session. Which materials the
## surface weights stand for is not part of it.
var signature := 0

func samples() -> int:
	return cells + 1

## Four surfaces to a layer. Never one layer: Godot does not take that for an array.
func splat_layers() -> int:
	return maxi(ceili(materials.size() / 4.0), 2)

## Last thing to do: only now is it known how many materials there are.
func seal() -> void:
	for i in steps.size():
		var step := steps[i]
		step.encode_s32(LAYERS_AT, splat_layers())
		steps[i] = step
	var all := PackedByteArray()
	for part: StreamPeerBuffer in [wheres, ops, noises]:
		all.append_array(part.data_array)
	all.append_array(luts.to_byte_array())
	all.append_array(points.to_byte_array())
	for step in steps:
		all.append_array(step)
	signature = hash([all, cells, cell, materials.size()])
