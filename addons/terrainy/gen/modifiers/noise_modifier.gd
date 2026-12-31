@tool
@icon("res://addons/terrainy/icons/relief.svg")
class_name TerrainNoiseModifier
extends TerrainModifier

## Adds relief noise to the target map ("Roughen"): `h += relief * strength * mask`.
##
## The relief is a stack of [TerrainReliefSource] layers, the same resource a [TerrainFieldNode]
## uses, so the presets (gentle, rocky, dunes) and the Noise stack editor work here too. The layers
## carry the amplitude in metres ([member TerrainReliefSource.weight]); [member strength] is 0..1
## and only fades the result.
##
## - The noise is sampled in the node's local XZ space: it moves, turns and scales with the node,
##   like a field's relief, and never depends on which part of the grid a rebuild covers.
## - The stack starts at 0. An Add layer adds its noise; a Multiply layer scales what the layers
##   above it have added (`relief *= 1 + noise`), so it varies the roughness from place to place.
## - [member TerrainReliefSource.follow_profile] has no meaning here (a modifier has no profile)
##   and is ignored. The mask does the fading toward the edges.

@export var relief_layers: Array[TerrainReliefSource] = []:
	set(value):
		for r in relief_layers:
			_track_resource(r, null)
		relief_layers = value
		for r in relief_layers:
			_track_resource(null, r)
		_commit()

## True when [param layer] can change a height on its own: an enabled Add layer with a noise and an
## amplitude (or a constant offset).
static func adds_relief(layer: TerrainReliefSource) -> bool:
	return layer != null and layer.enabled and layer.noise != null \
			and layer.blend == TerrainReliefSource.Blend.ADD \
			and not (is_zero_approx(layer.weight) and is_zero_approx(layer.offset))

func _append_warnings(out: PackedStringArray) -> void:
	super._append_warnings(out)
	for r in relief_layers:
		if adds_relief(r):
			return
	out.append("No relief layer adds anything, so this modifier has no effect. Add an enabled layer that adds (not scales) with an Amount.")

func make_snapshot(context: Dictionary) -> RefCounted:
	var snap = super.make_snapshot(context)
	# The layers' seeds are combined with the generator's, which only the context knows.
	snap.signature += "|seed:%d" % int(context.get("noise_seed", 0))
	return snap

func _fill_snapshot(snap, context: Dictionary) -> void:
	snap.op = ModifierSnapshot.Op.NOISE
	var xform := world_transform()
	snap.inv_xform = xform.affine_inverse()
	snap.noise_y = xform.origin.y
	var seed_base: int = context.get("noise_seed", 0)
	for r in relief_layers:
		if r == null or not r.enabled or r.noise == null:
			continue
		# A private copy: the worker must never read a noise the Inspector is editing.
		var noise := r.noise.duplicate() as FastNoiseLite
		noise.seed = r.effective_seed(seed_base)
		snap.relief_noise.append(noise)
		snap.relief_cos.append(cos(r.rotation))
		snap.relief_sin.append(sin(r.rotation))
		snap.relief_sx.append(absf(r.scale.x))
		snap.relief_sy.append(absf(r.scale.y))
		# The sign of a negative axis is the mirror: the lookup negates that local coordinate.
		snap.relief_mx.append(-1.0 if r.scale.x < 0.0 else 1.0)
		snap.relief_my.append(-1.0 if r.scale.y < 0.0 else 1.0)
		snap.relief_weight.append(r.weight)
		snap.relief_offset.append(r.offset)
		snap.relief_mul.append(1 if r.blend == TerrainReliefSource.Blend.MULTIPLY else 0)

## The noise is anchored to the node, so its transform is part of the result with or without a
## mask (the base signature only adds it for a masked modifier).
func _params_signature() -> String:
	var parts := PackedStringArray([var_to_str(world_transform())])
	for r in relief_layers:
		parts.append(Signature.of_object(r) if r else "null")
	return "|".join(parts)
