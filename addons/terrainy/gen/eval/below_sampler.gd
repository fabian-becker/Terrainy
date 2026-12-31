@tool
extends RefCounted

## Heights of the LOWER PART of a committed composition at a handful of points: what the terrain
## would be without one node and everything composed after it.
##
## A route that follows the terrain (a road, a river) must read the ground it lies on, and that is
## not [method TerrainGenerator.get_height_at]: the composed terrain already holds the route itself,
## so laying the route on it is circular.
##
## Nothing is rebuilt. The lower part is the committed plan cut short ([method lower_plan]); it is
## composed over a window of a few samples around each point ([method sample]) with the field maps
## the last rebuild left in its evaluation cache, so a point costs a few small blends. The window
## is the dirty-rect compose's ([DirtyRect]): grown by the reach of every pass that reads
## neighbours, so the samples taken from it are the ones a full compose of the lower part holds.

const Composer = preload("res://addons/terrainy/gen/eval/composer.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const DirtyRect = preload("res://addons/terrainy/gen/eval/dirty_rect.gd")

## The part of [param plan] made of the units in [param keep] (node id -> anything), in plan
## order: its top-level units and, when [param with_post], its Global-space units. A unit comes
## with its whole subtree or not at all.
static func lower_plan(plan, keep: Dictionary, with_post: bool) -> RefCounted:
	var lower := CompositionPlan.new()
	for unit in plan.root.children:
		if keep.has(unit.node_id):
			lower.root.children.append(unit)
	if with_post:
		for unit in plan.post:
			if keep.has(unit.node_id):
				lower.post.append(unit)
	return lower

## Generator-local heights of [param plan] at the world XZ [param points], bilinear between the
## samples of [param grid] like the terrain's own height query. [param cache] is the evaluation
## cache of the compose [param plan] was committed with; it is only read. A point outside the
## grid gets the height of the nearest sample on its edge.
##
## Returns an EMPTY array when a compose did not finish: there is no height to report then.
static func sample(plan, cache: Dictionary, grid, points: PackedVector2Array, base_height: float,
		min_height: float = -INF, max_height: float = INF) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(points.size())
	var full: Rect2i = grid.full_rect()
	var composer := Composer.new()
	composer.quiet = true
	# A copy that keeps what this call evaluates itself, so a field the cache does not hold (there
	# should be none) is evaluated for the first point only.
	var known := cache.duplicate()
	composer.previous_cache = known
	# [exact rect, composite] of the windows composed so far: points next to each other share one.
	var windows: Array = []
	for i in points.size():
		var at: Vector2 = grid.sample_of(points[i])
		at = at.clamp(Vector2.ZERO, Vector2(full.size - Vector2i.ONE))
		var cell := Rect2i(Vector2i(at.floor()), Vector2i(2, 2)).intersection(full)
		var map = null
		for entry in windows:
			if (entry[0] as Rect2i).encloses(cell):
				map = entry[1]
				break
		if map == null:
			var around := DirtyRect.window_around(plan, grid, cell)
			composer.window = around["window"]
			map = composer.compose(plan, grid, base_height, min_height, max_height)
			if composer.failed:
				return PackedFloat32Array()
			known.merge(composer.cache)
			windows.append([around["exact"], map])
		out[i] = map.sample_bilinear(at.x, at.y)
	return out
