@tool
extends RefCounted

## When scatter instances are stale, and what placing them cost since the last report.

const NO_COST := {"place_ms": 0.0, "apply_ms": 0.0, "instances": 0, "refreshes": 0, "new_nodes": 0}

## Bumped whenever a scatter node or its inputs changed: chunks whose image/holes hash and this epoch
## are unchanged keep their instances (see [method ChunkApplier.process_scatter_queue]).
var epoch: int = 0
var cost: Dictionary = NO_COST.duplicate()
var _host = null

func _init(host) -> void:
	_host = host

## Hash of everything the placement pass reads that the chunk's own hashes do not carry.
##
## The placement RNG is seeded from `hash([noise_seed, scatter.noise_seed])` and the pass reads each
## scatter node's density, filters, scale/rotation and transform, so a generator reseed on ground whose
## heights do not move used to leave every transform array bit-identical: the refresh key only knew
## `image_hash`, `holes_hash` and the scatter epoch, and a reseed changes none of them (register IX16).
## The node properties already reach the key through `epoch`, but they are hashed anyway: one
## pass over a handful of nodes is cheaper than a second convention nobody remembers.
##
## Cached per (seed, epoch) because `process_scatter_queue` asks once per chunk.
func placement_key() -> int:
	var stamp: Array = [_host.noise_seed, epoch]
	if stamp == _placement_key_stamp:
		return _placement_key_cache
	var parts: Array = [_host.noise_seed]
	for node in _host.get_scatter_nodes():
		parts.append(node.get_instance_id())
		parts.append(node.noise_seed)
		parts.append(node.density)
		parts.append(node.placement_scope)
		parts.append(node.scale_min)
		parts.append(node.scale_max)
		parts.append(node.random_yaw)
		parts.append(node.align_to_normal)
		parts.append(node.height_offset)
		parts.append(node.elevation_min)
		parts.append(node.elevation_max)
		parts.append(node.slope_min)
		parts.append(node.slope_max)
		parts.append(node.max_instances_per_chunk)
		parts.append(node.global_transform)
	_placement_key_stamp = stamp
	_placement_key_cache = hash(parts)
	return _placement_key_cache

var _placement_key_cache: int = 0
var _placement_key_stamp: Array = []

## Called by [ScatterBuilder] for every refreshed chunk: separates candidate placement (GDScript math
## over the heightmap) from the MultiMesh handover to the RenderingServer.
func note_cost(place_us: int, apply_us: int, instances: int, created_node: bool) -> void:
	cost.place_ms += float(place_us) / 1000.0
	cost.apply_ms += float(apply_us) / 1000.0
	cost.instances += instances
	cost.refreshes += 1
	if created_node:
		cost.new_nodes += 1

## Hand the accumulated cost to [param diagnostics] and start over.
func flush(diagnostics) -> void:
	if diagnostics == null or cost.refreshes == 0:
		return
	diagnostics.record("scatter_place", int(cost.place_ms))
	diagnostics.record("scatter_apply", int(cost.apply_ms))
	diagnostics.count("scatter_instances", int(cost.instances))
	diagnostics.count("scatter_new_nodes", int(cost.new_nodes))
	var builder = load("res://addons/terrainy/gen/build/scatter_builder.gd")
	diagnostics.count("scatter_candidates", int(builder.debug_candidates))
	diagnostics.record("scatter_sample", int(builder.debug_sample_us / 1000))
	diagnostics.record("scatter_mask", int(builder.debug_mask_us / 1000))
	# A chunk that had to be thinned to fit the candidate ceiling, and the factors applied (the sum: one
	# thinned chunk reports its own factor) - register IX15.
	diagnostics.count("scatter_thinned", int(builder.debug_thinned_chunks))
	if int(builder.debug_thinning_factor) > 0:
		diagnostics.count("scatter_thinning_factor", int(builder.debug_thinning_factor))
	builder.debug_candidates = 0
	builder.debug_sample_us = 0
	builder.debug_mask_us = 0
	builder.debug_thinned_chunks = 0
	builder.debug_thinning_factor = 0
	cost = NO_COST.duplicate()
