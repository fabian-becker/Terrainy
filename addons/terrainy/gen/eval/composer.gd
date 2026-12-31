@tool
extends RefCounted

## Stages 2-4 on the CPU: evaluates every plan unit and composes the tree (worker safe).
##
## - Siblings blend in tree order into their target.
## - Local-space children of a field shape the field's own map before it is blended.
## - Group-space children (the default) apply to the nearest group composite (the terrain
##   composite at the root) right after their parent unit landed.
## - A group composites its children ONE at a time with their own weights and modes: a delta group
##   adds each child's weighted delta (`profile * w * strength`), a target-mode group combines the
##   children's levels by its own rule (AVERAGE is their weighted mean, so the child count never
##   turns into a sum). The composite already carries the children's weights, so its blend into the
##   enclosing map only asks WHERE it holds a value -- the coverage map is a presence mask (1/0).
## - Global-space units run afterwards on the whole-terrain composite, in scene order.
##
## Group composites and the own maps of additive fields are deltas over the enclosing composite,
## while a flatten modifier's [member ModifierSnapshot.target_height] is an absolute world height
## (the plane its gizmo draws). [param datum] threads the enclosing absolute map down so the
## flatten can subtract it, keeping the composed terrain on the plane the editor shows.
##
## Per-field evaluations are cached by their own signature: an edit only re-evaluates the field
## that changed, every other unit replays its cached maps.
##
## The weight this class records for a unit ([member unit_weights]) carries the ONE number the unit's
## own blend did not apply: the factor every enclosing group puts on top of it. A delta group spends
## its `strength` when it blends the composite, a target-mode group spends `min(strength, 1)` (the
## lerp factor its mode can express), and the factors of nested groups multiply. The factor is
## published in the map's [constant HMap.WEIGHT_SCALE_META] meta, so stage 6 derives the weight the
## height pass really used from what this class did instead of recomputing it from the tree -- two
## places that clamp drift apart (that is what IX01 was).

const HMap = preload("res://addons/terrainy/gen/eval/hmap.gd")
const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const BandTask = preload("res://addons/terrainy/gen/eval/band_task.gd")
const HeightRange = preload("res://addons/terrainy/gen/eval/height_range.gd")

var grid = null
## Worker pool budget for the passes inside this compose (1 = everything inline on the caller).
## The compose itself already runs on a worker task, so the passes nest a group task into it.
var worker_threads: int = 1
## True when a banded pass did not finish, i.e. the composite this composer produced is not
## trustworthy. [method RebuildController.run_compose_job] then drops the whole compose (and retries
## once inline), so no half-written map reaches the terrain or the next rebuild's evaluation cache.
var failed: bool = false
## signature -> {"h": HMap, "w": HMap}; read from the previous compose, written for this one.
var previous_cache: Dictionary = {}
var cache: Dictionary = {}
## node_id -> HMap of the weight the unit was blended with (surface contributions, queries).
var unit_weights: Dictionary = {}
## FIELD units this compose produced a map for, prefetched or not. Every applied field counts exactly
## once here or in [member reused].
var evaluated: int = 0
## Signatures filled by [method _prefetch_fields] that no apply has counted yet.
var fresh: Dictionary = {}
## Set once per compose when a unit asked for a weight its blend mode cannot express
## (`strength > 1` on a target mode): the diagnostic belongs to the plan, not to every sample.
var _warned_clamped_strength: bool = false
## Set once per compose when the generator's own `[min_height, max_height]` clamp read a swapped
## pair: the typo belongs to the author, not to every compose of every worker.
var _warned_inverted_range: bool = false
## Leave the author-facing warnings out. A query compose ([BelowSampler]) replays units the rebuild
## already reported on, once per point it samples.
var quiet: bool = false
## Wall time of each compose stage (ms). The compose runs on a worker, so it cannot use the main
## thread's diagnostics registry; the caller merges this into the rebuild report instead.
var phase_ms: Dictionary = {}
var reused: int = 0

## Dirty-rect compose ([DirtyRect]): when set, the composite covers only this rect of the grid and
## every pass is clipped to it -- fields blend their window part, group composites and modifiers
## cover their span inside it. Every sample keeps the arithmetic of the full compose, so the result
## equals the full composite wherever no pass read past the window (the caller takes only that
## part, the "exact" rect). Empty = the whole grid.
var window: Rect2i = Rect2i()
## Window compose only: node_id -> the rect the FULL compose records that unit's weight map over (a
## field's evaluation rect, a group's whole span), so the caller can splice the window part of
## [member unit_weights] into the previous full maps without guessing their shape.
var full_rects: Dictionary = {}

## The part of the grid this compose covers.
func _domain() -> Rect2i:
	return window if window.has_area() else grid.full_rect()

## Compose [param plan]. Returns the terrain composite as a full-grid HMap.
func compose(plan, p_grid, base_height: float, min_height: float = -INF, max_height: float = INF) -> RefCounted:
	grid = p_grid
	cache = {}
	unit_weights = {}
	evaluated = 0
	reused = 0
	phase_ms = {}
	fresh = {}
	failed = false
	_warned_clamped_strength = false
	_warned_inverted_range = false
	full_rects = {}
	var composite := HMap.new(_domain(), base_height)
	var t0 := Time.get_ticks_usec()
	_prefetch_fields(plan)
	phase_ms["prefetch"] = float(Time.get_ticks_usec() - t0) / 1000.0
	var t1 := Time.get_ticks_usec()
	_compose_children(plan.root.children, composite, composite, composite, -1)
	phase_ms["tree"] = float(Time.get_ticks_usec() - t1) / 1000.0
	var t2 := Time.get_ticks_usec()
	for unit in plan.post:
		_apply_unit(unit, composite, composite, composite, -1)
	phase_ms["post"] = float(Time.get_ticks_usec() - t2) / 1000.0
	if window.has_area():
		# A unit outside the window is never applied, so its field never reached the cache. Keep its
		# previous evaluation: this cache is the next compose's, and a dropped entry is a re-evaluation.
		for unit in plan.all_units():
			if unit.kind == CompositionPlan.UnitKind.FIELD:
				var sig: String = unit.snap.signature
				if not cache.has(sig) and previous_cache.has(sig):
					cache[sig] = previous_cache[sig]
	if min_height > -INF or max_height < INF:
		var full: Rect2i = composite.rect
		var t3 := Time.get_ticks_usec()
		# `min_height > max_height` is read as the interval the author meant, by the same helper the
		# clamp modifier's row pass uses ([HeightRange]): feeding a swapped pair to `clampf(v, hi, lo)`
		# is non-monotonic and puts every sample OUTSIDE the range the author typed (both bounds end up
		# in the result). Two clamps in one project must never read one typo in opposite ways.
		var band: Vector2 = HeightRange.normalised(min_height, max_height)
		if HeightRange.is_inverted(min_height, max_height) and not _warned_inverted_range and not quiet:
			_warned_inverted_range = true
			push_warning(HeightRange.warning_text("the generator's height range", min_height, max_height))
		var clamped := _clamp_rows(composite.data, full.size.x, full.size.y, band.x, band.y)
		if not clamped.is_empty():
			composite.data = clamped
		phase_ms["clamp"] = float(Time.get_ticks_usec() - t3) / 1000.0
	return composite

## Clamp a full-width buffer of [param rows] rows, in bands. Returns the clamped buffer, or an EMPTY
## array when a band did not finish -- the caller must then fail closed.
##
## Every band clamps a copy of its own rows: [param d] belongs to the composite, and a buffer that
## several threads write is a copy-on-write target whose bookkeeping the engine does not synchronise
## between them (see [BandTask]).
func _clamp_rows(d: PackedFloat32Array, width: int, rows: int, lo: float, hi: float) -> PackedFloat32Array:
	if rows <= 0 or width <= 0:
		return PackedFloat32Array()
	var slots := BandTask.run_slots(worker_threads, rows, func(y0: int, y1: int) -> PackedFloat32Array:
		var block := BandTask.slice_block(d, width, y0, y1)
		var i := 0
		var last := block.size()
		while i < last:
			block[i] = clampf(block[i], lo, hi)
			i += 1
		return block)
	var out := BandTask.stitch_blocks(slots, rows * width)
	if out.is_empty():
		failed = true
		push_error("[Terrainy] clamp bands did not all finish")
	return out

## Evaluate every field the compose will need up front, on the pool: the fields are independent
## snapshots, so the whole stage-2 evaluation of a compose is one group task instead of a
## per-unit serial walk inside the (order dependent) blend. Every unit that a band writes is
## registered in [member cache] first, so [method evaluate_field] finds it and does no work.
func _prefetch_fields(plan) -> void:
	var pending: Array = []
	var seen: Dictionary = {}
	for unit in plan.all_units():
		if unit.kind != CompositionPlan.UnitKind.FIELD:
			continue
		var sig: String = unit.snap.signature
		if cache.has(sig) or previous_cache.has(sig) or seen.has(sig):
			continue
		seen[sig] = true
		pending.append(unit)
	if pending.is_empty():
		return
	var jobs: Array = []
	var rects: Dictionary = {}
	var index := 0
	for unit in pending:
		var snap = unit.snap
		var rect: Rect2i = snap.pixel_rect(grid)
		# Per-field accounting: a full-grid noise field costs two orders of magnitude more than a local
		# one, and the total alone cannot tell them apart.
		phase_ms["field_%d_px" % index] = float(rect.size.x * rect.size.y) / 1000000.0
		index += 1
		var ev := {"h": HMap.new(rect), "w": HMap.new(rect)}
		cache[unit.snap.signature] = ev
		fresh[unit.snap.signature] = true
		if rect.size.x <= 0 or rect.size.y <= 0:
			continue
		rects[unit.snap.signature] = rect
		var count := BandTask.band_count(rect.size.y, worker_threads, BandTask.MIN_ROWS_PER_BAND)
		for b in count:
			var rng := BandTask.band_range(rect.size.y, count, b)
			jobs.append({
				"snap": snap, "rect": rect, "y0": rng.x, "y1": rng.y,
				"sig": unit.snap.signature,
			})
	if jobs.is_empty():
		return
	# Each job evaluates one band of one field into blocks it owns and hands them back; the stitch
	# into the field's map happens here, on this thread. Writing the map's own buffer from several
	# bands is the copy-on-write race described in [BandTask] -- it is silent on a good day (the rows
	# land) and drops a band's rows or reports a bogus index on a bad one.
	# All bands of all fields share `worker_threads`. Measured A/B at 4096 (2026-11-07): 4 or 6 threads
	# make each noise band faster (less engine call contention) but the prefetch slower overall
	# (8.3-9.4 s vs 4.9-5.8 s at 8), so the field pass does not get its own smaller budget.
	var slots := BandTask.run_item_slots(worker_threads, jobs.size(), func(i: int) -> Array:
		var job: Dictionary = jobs[i]
		var rect: Rect2i = job["rect"]
		var y0: int = job["y0"]
		var rows: int = job["y1"] - y0
		var hblock := BandTask.blank_block(rect.size.x, rows)
		var wblock := BandTask.blank_block(rect.size.x, rows)
		# The band rect is passed with y0 = 0: its world coordinates still come from the rect's
		# absolute position, while the row indices start at zero inside the blocks.
		var band := Rect2i(rect.position + Vector2i(0, y0), Vector2i(rect.size.x, rows))
		job["snap"].evaluate_band(grid, band, 0, rows, hblock, wblock)
		return [job["sig"], hblock, wblock])
	var hblocks: Dictionary = {}
	var wblocks: Dictionary = {}
	var complete := true
	for res in slots:
		if not (res is Array) or (res as Array).size() != 3:
			complete = false
			continue
		var sig: String = res[0]
		if not hblocks.has(sig):
			hblocks[sig] = []
			wblocks[sig] = []
		hblocks[sig].append(res[1])
		wblocks[sig].append(res[2])
	if complete:
		for sig in rects.keys():
			var rect: Rect2i = rects[sig]
			var expected: int = rect.size.x * rect.size.y
			var hdata := BandTask.stitch_blocks(hblocks.get(sig, []), expected)
			var wdata := BandTask.stitch_blocks(wblocks.get(sig, []), expected)
			if hdata.is_empty() or wdata.is_empty():
				complete = false
				break
			cache[sig]["h"].data = hdata
			cache[sig]["w"].data = wdata
	if complete:
		return
	# Fail closed: a field whose bands did not all finish holds a half-filled map. Drop those cache
	# entries so the unit is evaluated again, serially, when the tree walk reaches it -- the compose
	# still gets correct data, and nothing half-filled can become the next compose's _eval_cache.
	push_error("[Terrainy] field evaluation bands did not all finish: re-evaluating serially")
	for sig in rects.keys():
		cache.erase(sig)
		fresh.erase(sig)

func _compose_children(children: Array, own, group, datum, datum_mode: int, weight_scale: float = 1.0) -> void:
	for child in children:
		var target = own if child.space == 0 else group
		_apply_unit(child, target, group, datum, datum_mode, weight_scale)

## [param datum] is the absolute (generator-local) map that [param target]'s delta is measured
## against; [param datum_mode] is the blend mode of that relationship (ADD/SUBTRACT need the
## rebase, target modes are already absolute levels). [param weight_scale] is what every enclosing
## group will still put on top of this unit's own weight (see the class doc).
func _apply_unit(unit, target, group, datum = null, datum_mode: int = -1, weight_scale: float = 1.0) -> void:
	match unit.kind:
		CompositionPlan.UnitKind.MODIFIER:
			_apply_modifier(unit.snap, target, datum, datum_mode)
		CompositionPlan.UnitKind.FIELD:
			_apply_field(unit, target, group, datum, datum_mode, weight_scale)
		CompositionPlan.UnitKind.GROUP:
			_apply_group(unit, target, datum, weight_scale)

func _apply_modifier(snap, target, datum, datum_mode: int) -> void:
	var offset := 0.0
	var scale := 1.0
	if datum != null and snap.uses_target_height():
		var gp: Vector2 = grid.sample_of(snap.center)
		var level: float = datum.sample_bilinear(gp.x, gp.y)
		match datum_mode:
			TerrainTypes.BlendMode.ADD:
				offset = -level
			TerrainTypes.BlendMode.SUBTRACT:
				offset = level
				scale = -1.0
	if not snap.apply(target, grid, offset, scale, worker_threads):
		# The modifier left the target untouched; the compose cannot be published as-is.
		failed = true
		push_error("[Terrainy] modifier pass did not finish: the compose will not be applied")

func evaluate_field(unit) -> Dictionary:
	var sig: String = unit.snap.signature
	if cache.has(sig):
		# A prefetched field counts as evaluated when it is first applied, not when it was filled.
		if fresh.erase(sig):
			evaluated += 1
		else:
			reused += 1
		return cache[sig]
	var ev = previous_cache.get(sig)
	if ev != null:
		reused += 1
	if ev == null:
		ev = unit.snap.evaluate(grid)
		evaluated += 1
	cache[sig] = ev
	return ev

func _apply_field(unit, target, group, datum, datum_mode: int = -1, weight_scale: float = 1.0) -> void:
	var ev := evaluate_field(unit)
	var h = ev["h"]
	var w = ev["w"]
	if h.is_empty():
		return
	var clipped := false
	if window.has_area():
		full_rects[unit.node_id] = w.rect
		var clip: Rect2i = w.rect.intersection(window)
		if clip.size.x <= 0 or clip.size.y <= 0:
			# Nothing of this field reaches the window. Its weight map keeps its previous values (the
			# caller splices nothing into it); its non-local children still compose into the window.
			var none := HMap.new(Rect2i())
			none.set_meta(HMap.WEIGHT_SCALE_META, weight_scale)
			unit_weights[unit.node_id] = none
			for child in unit.children:
				if child.space != 0:
					_apply_unit(child, group, group, datum, datum_mode, weight_scale)
			return
		if clip != w.rect:
			h = h.extract(clip)
			w = w.extract(clip)
			clipped = true
	var has_local := false
	for child in unit.children:
		if child.space == 0:
			has_local = true
			break
	if has_local:
		if not clipped:
			h = h.duplicate_map()
		# An additive field's own map is a delta over the composite it blends into; a target-mode
		# field's map already holds absolute levels.
		var delta := TerrainTypes.is_delta_blend(unit.blend_mode)
		var local_datum = (datum if datum != null else target) if delta else h
		var local_mode: int = unit.blend_mode if delta else -1
		for child in unit.children:
			if child.space == 0:
				_apply_unit(child, h, group, local_datum, local_mode, weight_scale)
	var weights: PackedFloat32Array = w.data
	if unit.mask != null:
		weights = weights.duplicate()
		var m: PackedFloat32Array = unit.mask.weights(grid, w.rect, target, worker_threads)
		if m.size() != weights.size():
			# The mask pass was abandoned: blending with what is not there would apply the field at
			# full strength (or at an inverted full strength). Leave the field out instead.
			failed = true
			push_error("[Terrainy] field mask did not finish: the compose will not be applied")
			return
		for i in weights.size():
			weights[i] *= m[i]
	_blend(target, h, weights, unit.blend_mode, 1.0)
	if _clamps_weight(unit.blend_mode):
		# Every target mode turns its weight into a LERP FACTOR and applies `minf(ws, 1)`, so a
		# strength above 1 composes exactly like 1. Record the weight the height pass used, not the
		# raw one: a claim mirrored from this map must not paint a weight the surface never got.
		weights = weights.duplicate()
		for i in weights.size():
			weights[i] = minf(weights[i], 1.0)
		if unit.strength > 1.0:
			_warn_clamped_strength(unit.node_name, unit.strength, unit.blend_mode)
	var wmap := HMap.new(Rect2i())
	wmap.rect = w.rect
	wmap.data = weights
	# What the enclosing groups still put on top of this unit's own weight. Stage 6 multiplies it in,
	# so the claim plane and the height cannot disagree about the weight (IX01).
	wmap.set_meta(HMap.WEIGHT_SCALE_META, weight_scale)
	unit_weights[unit.node_id] = wmap
	for child in unit.children:
		if child.space != 0:
			_apply_unit(child, group, group, datum, datum_mode, weight_scale)

func _apply_group(unit, target, datum, weight_scale: float = 1.0) -> void:
	# A group composites only the part of the grid its subtree can reach. The span is also the
	# "no work" signal: a hole-only / scatter-only / empty group cannot write a single sample, so it
	# allocates no composite, no coverage map (2 x 134 MB of zeroes at 4096 cells) and blends
	# nothing at all.
	var span := _group_span(unit)
	if window.has_area():
		# The rect the full compose records this group's weights over: its whole span.
		var saved := window
		window = Rect2i()
		var whole := _group_span(unit)
		window = saved
		full_rects[unit.node_id] = whole["rect"] if bool(whole["work"]) else Rect2i()
	if not bool(span["work"]):
		unit_weights[unit.node_id] = HMap.new(Rect2i())
		return
	var rect: Rect2i = span["rect"]
	if window.has_area() and (rect.size.x <= 0 or rect.size.y <= 0):
		# The group writes, but nowhere inside the window: its weights keep their previous values, and
		# so do its children's (the caller carries them over, see [method RebuildController.splice_weights]).
		var none := HMap.new(Rect2i())
		none.set_meta(HMap.WEIGHT_SCALE_META, weight_scale * _group_weight_factor(unit.blend_mode, unit.strength))
		unit_weights[unit.node_id] = none
		return
	var gmap := HMap.new(rect)
	var cov := HMap.new(rect)
	gmap.set_meta("coverage", cov)
	var mode: int = unit.blend_mode
	if _clamps_weight(mode) and unit.strength > 1.0:
		_warn_clamped_strength(unit.node_name, unit.strength, mode)
	# The factor this group puts on the weight of every child it composites, i.e. the part of the
	# height blend that happens AFTER the child's own weight map was recorded.
	var child_scale: float = weight_scale * _group_weight_factor(mode, unit.strength)
	if TerrainTypes.is_delta_blend(mode) or mode == TerrainTypes.BlendMode.MULTIPLY:
		# A delta group ADDS its children's deltas: each child composes with its OWN weight and
		# mode, one at a time, so `profile * w * group_strength` lands exactly once per child.
		var child_datum = (datum if datum != null else target) if TerrainTypes.is_delta_blend(mode) else gmap
		var child_mode: int = mode if TerrainTypes.is_delta_blend(mode) else -1
		_compose_children(unit.children, gmap, gmap, child_datum, child_mode, child_scale)
	else:
		# A target-mode group holds LEVELS: the group's own rule combines the children's levels
		# (AVERAGE is their mean, MAX/MIN the extreme, REPLACE the last one), so the child count
		# never turns into a sum and a child keeps its absolute meaning. This group's own factor still
		# lands on the child's contribution (the composite below is lerped from the target by
		# `min(strength, 1)`), so the children carry `child_scale` like a delta group's do.
		if mode == TerrainTypes.BlendMode.AVERAGE:
			_compose_average(unit.children, gmap, cov, datum, child_scale)
		else:
			_compose_levels(unit.children, gmap, cov, datum, mode, child_scale)
	# The composite already carries the children's weights; the blend below only asks WHERE it holds
	# a value (coverage = presence, never the weight a second time). A group mask multiplies that
	# presence: it is the same mask gate a field carries (`MaskSnapshot.weights`, i.e. the mask types,
	# `invert`, `strength`), evaluated against `target` -- the height state this group is about to
	# modify -- and it is what the group's own weight map records, so a group-owned contribution
	# claims exactly the ground the group covered (IX23).
	var weights: PackedFloat32Array = cov.data
	if unit.mask != null:
		var m: PackedFloat32Array = unit.mask.weights(grid, cov.rect, target, worker_threads)
		if m.size() != weights.size():
			# The mask pass was abandoned: blending with what is not there would apply the group at
			# full strength (or at a full inverted strength). Leave the group out instead.
			failed = true
			push_error("[Terrainy] group mask did not finish: the compose will not be applied")
			return
		weights = weights.duplicate()
		for i in weights.size():
			weights[i] *= m[i]
	_blend(target, gmap, weights, mode, unit.strength)
	var wmap := HMap.new(Rect2i())
	wmap.rect = cov.rect
	wmap.data = weights
	wmap.set_meta(HMap.WEIGHT_SCALE_META, child_scale)
	unit_weights[unit.node_id] = wmap

## The factor [param mode] at [param strength] puts on a composite's weight. A delta blend spends the
## strength as it is (ADD: `td += h * ws`); a target mode turns it into a LERP FACTOR and applies
## `minf(ws, 1)`, so nothing above 1 can be expressed there and the factor saturates.
static func _group_weight_factor(mode: int, strength: float) -> float:
	return minf(strength, 1.0) if _clamps_weight(mode) else strength

## Footprint a group composite has to cover, scanned over every unit that writes into it:
## `work` (false when no descendant can write a sample at all), `full` (a descendant writes beyond
## any union: a whole-terrain field, a blur that reads neighbours) and `rect` (the union, clipped to
## the grid, when it is not full).
func _group_span(unit) -> Dictionary:
	var span := {"work": false, "full": false, "rect": Rect2i()}
	for child in unit.children:
		_scan_into(child, span)
	if not bool(span["work"]):
		return span
	if not bool(span["full"]) and unit.bounds.size != Vector2.ZERO:
		# The group's own influence footprint (the rect the editor draws) is covered as well.
		_merge_span(span, grid.rect_for_world(unit.bounds, 1))
	if bool(span["full"]):
		span["rect"] = _domain()
	else:
		span["rect"] = (span["rect"] as Rect2i).intersection(_domain())
	return span

## The footprint of ONE child, i.e. of everything it writes into its enclosing composite.
func _child_span(unit) -> Dictionary:
	var span := {"work": false, "full": false, "rect": Rect2i()}
	_scan_into(unit, span)
	if not bool(span["work"]):
		return span
	if bool(span["full"]):
		span["rect"] = _domain()
	else:
		span["rect"] = (span["rect"] as Rect2i).intersection(_domain())
	return span

## Merge the footprint of [param unit] -- and of every descendant that writes into the SAME
## composite -- into [param span]. A field hands its non-LOCAL children to the enclosing composite
## (`_apply_field`), so those widen it; a LOCAL child only shapes the field's own map and is clipped
## to it.
func _scan_into(unit, span: Dictionary) -> void:
	match unit.kind:
		CompositionPlan.UnitKind.FIELD:
			var rect: Rect2i = unit.snap.pixel_rect(grid)
			if rect.size.x <= 0 or rect.size.y <= 0:
				return
			_merge_span(span, rect)
			for child in unit.children:
				if child.space == 0:
					continue
				_scan_into(child, span)
		CompositionPlan.UnitKind.MODIFIER:
			# A blur reads a margin from the whole map; clipped to the group rect it would clamp at
			# that edge instead of reading the zeros outside it.
			if not unit.snap.has_bounds or unit.snap.reads_neighbours():
				span["work"] = true
				span["full"] = true
				return
			_merge_span(span, grid.rect_for_world(unit.snap.bounds, 1))
		CompositionPlan.UnitKind.GROUP:
			var inner := _group_span(unit)
			if not bool(inner["work"]):
				return
			if bool(inner["full"]):
				span["work"] = true
				span["full"] = true
				return
			_merge_span(span, inner["rect"])

func _merge_span(span: Dictionary, rect: Rect2i) -> void:
	if rect.size.x <= 0 or rect.size.y <= 0:
		return
	span["rect"] = rect if not bool(span["work"]) else (span["rect"] as Rect2i).merge(rect)
	span["work"] = true

## Target-mode group, MAX / MIN / REPLACE: every child composes its own LEVEL from the group's zero
## plane (its own mode and weight, spent once) and the group's rule combines the levels into
## [param acc] -- the extreme for MAX/MIN, the last child for REPLACE. Never their sum, so the child
## count cannot move the level.
##
## The combine has to know WHERE the composite already holds a level: MIN/MAX cannot be lerped from
## the empty 0 (`min(0, 14)` would swallow every positive level of a disjoint sibling). So each child
## splits into `held` (the composite has a level: the group's rule combines) and `fresh` (it has
## none: the child's level IS the level). Both masks are built in one pass and the two blends stay on
## the native banded path -- the alternative, a per-sample `blend_value` loop, costs an interpreter
## call per sample.
func _compose_levels(children: Array, acc, cov, datum, mode: int, weight_scale: float = 1.0) -> void:
	var aw: int = acc.rect.size.x
	for child in children:
		var span := _child_span(child)
		if not bool(span["work"]):
			continue
		var rect: Rect2i = (span["rect"] as Rect2i).intersection(acc.rect)
		if rect.size.x <= 0 or rect.size.y <= 0:
			continue
		var vmap := HMap.new(rect)
		var vcov := HMap.new(rect)
		vmap.set_meta("coverage", vcov)
		_apply_unit(child, vmap, vmap, datum, -1, weight_scale)
		var vw: int = rect.size.x
		var held := PackedFloat32Array()
		var fresh := PackedFloat32Array()
		held.resize(vw * rect.size.y)
		fresh.resize(vw * rect.size.y)
		for y in rect.size.y:
			var ai: int = (rect.position.y + y - acc.rect.position.y) * aw + (rect.position.x - acc.rect.position.x)
			var vi: int = y * vw
			for x in vw:
				if vcov.data[vi + x] <= 0.0:
					continue
				var level: float = cov.data[ai + x]
				held[vi + x] = level
				fresh[vi + x] = 1.0 - level
		_blend(acc, vmap, held, mode, 1.0)
		_blend(acc, vmap, fresh, TerrainTypes.BlendMode.REPLACE, 1.0)

## AVERAGE group: `Σ(level) / Σ(count)` per sample -- the children's mean, so N identical children
## compose the level of one instead of N times it. The one target mode that is not a sequence of
## blends (it needs the running sum and the number of children holding a sample), so it is the
## single per-sample pass in this file.
func _compose_average(children: Array, acc, cov, datum, weight_scale: float = 1.0) -> void:
	var aw: int = acc.rect.size.x
	for child in children:
		var span := _child_span(child)
		if not bool(span["work"]):
			continue
		var rect: Rect2i = (span["rect"] as Rect2i).intersection(acc.rect)
		if rect.size.x <= 0 or rect.size.y <= 0:
			continue
		var vmap := HMap.new(rect)
		var vcov := HMap.new(rect)
		vmap.set_meta("coverage", vcov)
		_apply_unit(child, vmap, vmap, datum, -1, weight_scale)
		var vw: int = rect.size.x
		for y in rect.size.y:
			var ai: int = (rect.position.y + y - acc.rect.position.y) * aw + (rect.position.x - acc.rect.position.x)
			var vi: int = y * vw
			for x in vw:
				if vcov.data[vi + x] <= 0.0:
					continue
				acc.data[ai + x] += vmap.data[vi + x]
				cov.data[ai + x] += 1.0
	for i in acc.data.size():
		var n: float = cov.data[i]
		if n > 0.0:
			acc.data[i] /= n
			cov.data[i] = 1.0

## True when a blend mode turns its weight into a lerp factor, i.e. clamps it to 1. Nothing above 1
## can be expressed by it (`@export_range(0, 2)` on a strength is a hint, not a promise).
static func _clamps_weight(mode: int) -> bool:
	return mode == TerrainTypes.BlendMode.MAX or mode == TerrainTypes.BlendMode.MIN \
		or mode == TerrainTypes.BlendMode.AVERAGE or mode == TerrainTypes.BlendMode.REPLACE

## One diagnostic per compose: a strength above 1 meets a blend mode that cannot express it.
func _warn_clamped_strength(node_name: String, strength: float, mode: int) -> void:
	if _warned_clamped_strength or quiet:
		return
	_warned_clamped_strength = true
	push_warning("[Terrainy] '%s': strength %.2f has no effect on a %s blend -- its weight is a lerp factor, so it is clamped to 1" % [
		node_name, strength, _blend_mode_name(mode)])

static func _blend_mode_name(mode: int) -> String:
	match mode:
		TerrainTypes.BlendMode.ADD: return "ADD"
		TerrainTypes.BlendMode.SUBTRACT: return "SUBTRACT"
		TerrainTypes.BlendMode.MAX: return "MAX"
		TerrainTypes.BlendMode.MIN: return "MIN"
		TerrainTypes.BlendMode.MULTIPLY: return "MULTIPLY"
		TerrainTypes.BlendMode.AVERAGE: return "AVERAGE"
		TerrainTypes.BlendMode.REPLACE: return "REPLACE"
	return "mode %d" % mode

## How many times the written rows may exceed their share of the target before a banded blend pays
## for its write-back. See [method _blend].
const BLEND_BAND_MIN_SHARE: int = 4

func _blend(target, src, weights: PackedFloat32Array, mode: int, scale: float) -> void:
	var rect: Rect2i = target.rect.intersection(src.rect)
	if rect.size.x <= 0 or rect.size.y <= 0:
		return
	var count := BandTask.band_count(rect.size.y, worker_threads, BandTask.MIN_ROWS_PER_BAND)
	# A banded pass writes its rows back through a copy of whole target rows, so the join costs
	# `rows * target width` samples while the blend itself only costs the field's own columns. When
	# the field covers a small part of a large target that copy dominates (measured on the 4097
	# grid: a 1025-row field banded plus write-back is ~5x the inline pass), so narrow fields blend
	# inline on this thread instead -- correct, just not banded.
	var span: int = rect.size.y * target.rect.size.x
	if count <= 1 or span * BLEND_BAND_MIN_SHARE < target.data.size():
		blend(target, src, weights, mode, scale)
		return
	# Bands blend into blocks of their own and this thread splices them back. They must not share the
	# write target: `target.data` (and the coverage map) is a packed array with more than one owner,
	# so writing it from N threads is a copy-on-write race on the engine's bookkeeping -- a band then
	# reads a size no live buffer has ("Out of bounds get index <the band's first row>") or writes
	# into a detached copy and silently loses its rows. See [BandTask].
	#
	# Blocks hold whole rows of the target, so a block list is one contiguous row span and the
	# splice is native. The coverage map is laid out like the target (a group composite allocates
	# both over the same rect), which is what lets the row body index it with the target's index.
	var has_cov: bool = target.has_meta("coverage")
	var tw: int = target.rect.size.x
	var cd: PackedFloat32Array = PackedFloat32Array()
	if has_cov:
		cd = target.get_meta("coverage").data
	var row_from: int = rect.position.y - target.rect.position.y
	var row_to: int = rect.end.y - target.rect.position.y
	var slots := BandTask.run_slots(worker_threads, rect.size.y, func(b0: int, b1: int) -> Array:
		var y0 := row_from + b0
		var y1 := row_from + b1
		var tblock := BandTask.slice_block(target.data, tw, y0, y1)
		var cblock := PackedFloat32Array()
		if has_cov:
			cblock = BandTask.slice_block(cd, tw, y0, y1)
		_blend_rows(tblock, cblock, has_cov, target, src, weights, mode, scale, rect,
			rect.position.y + b0, rect.position.y + b0, rect.position.y + b1)
		return [tblock, cblock])
	var out_t := BandTask.stitch_blocks(_slot_column(slots, 0), rect.size.y * tw)
	var out_c := PackedFloat32Array()
	if has_cov:
		out_c = BandTask.stitch_blocks(_slot_column(slots, 1), rect.size.y * tw)
	if out_t.is_empty() or (has_cov and out_c.is_empty()):
		failed = true
		push_error("[Terrainy] blend bands did not all finish: the compose will not be applied")
		return
	target.data = _write_back(target.data, out_t, row_from * tw, row_to * tw)
	if has_cov:
		target.get_meta("coverage").data = _write_back(cd, out_c, row_from * tw, row_to * tw)

## Column [param column] of every band's result from [method BandTask.run_slots]: one value per band,
## a null where a band was abandoned (so [method BandTask.stitch_blocks] refuses the set).
static func _slot_column(slots: Array, column: int) -> Array:
	var out: Array = []
	out.resize(slots.size())
	for i in slots.size():
		var res = slots[i]
		out[i] = res[column] if res is Array and res.size() > column else null
	return out

## [param buf] with its sample span `[from, to)` replaced by [param block] -- the array the caller
## should assign. A span that is the whole buffer returns [param block] as it is; anything else is
## spliced with native slice copies (storing the span sample by sample was measured at ~18 M
## samples/s, i.e. 3x slower than copying the untouched head and tail along with it).
func _write_back(buf: PackedFloat32Array, block: PackedFloat32Array, from: int, to: int) -> PackedFloat32Array:
	var head := clampi(from, 0, buf.size())
	var tail := clampi(to, head, buf.size())
	if head == 0 and tail == buf.size():
		return block
	if block.size() != tail - head:
		# The stitch and the span disagree: refuse rather than shift every row after the gap.
		failed = true
		push_error("[Terrainy] blend write-back span does not match its block")
		return buf
	var out := PackedFloat32Array()
	out.append_array(buf.slice(0, head))
	out.append_array(block)
	out.append_array(buf.slice(tail, buf.size()))
	return out

## Blend [param src] into [param target] over their overlap. [param weights] is laid out like
## src. When the target carries a coverage map (group composites), it records PRESENCE: 1 where the
## unit wrote a sample, 0 elsewhere. The weight is spent by the blend itself, never again by the
## group's own blend into its parent (that is what squared a soft field's falloff).
##
## Rows `[y_from, y_to)` (absolute grid rows, -1 = the whole overlap) are the unit of parallel
## work. This entry point writes [param target] in place, so it belongs to ONE thread; banded
## callers go through [method _blend] (blocks) instead. See [method _blend_rows].
static func blend(target, src, weights: PackedFloat32Array, mode: int, scale: float,
		y_from: int = -1, y_to: int = -1) -> void:
	var rect: Rect2i = target.rect.intersection(src.rect)
	if rect.size.x <= 0 or rect.size.y <= 0:
		return
	var y0: int = rect.position.y if y_from < 0 else maxi(rect.position.y, y_from)
	var y1: int = rect.end.y if y_to < 0 else mini(rect.end.y, y_to)
	if y1 <= y0:
		return
	var has_cov: bool = target.has_meta("coverage")
	var cd: PackedFloat32Array = PackedFloat32Array()
	if has_cov:
		cd = target.get_meta("coverage").data
	_blend_rows(target.data, cd, has_cov, target, src, weights, mode, scale, rect,
		target.rect.position.y, y0, y1)

## The blend rows: blend rows `[y0, y1)` (absolute grid rows) of the overlap [param rect] into
## [param td], which holds the rows of [param target] that start at absolute row [param t_row0] --
## the target's own buffer for the in-place pass, a band's private block for the banded one. Same
## loop for both, same arithmetic: [param td] is the target's buffer as seen from row [param t_row0].
##
## [param cd] (coverage, laid out exactly like the target) is written the same way, as a presence
## mask.
##
## [param has_cov] is passed in rather than tested here: the coverage test is a Variant comparison,
## and a Variant comparison inside a 16.8 M sample loop destroys the band scaling (measured on the
## full 4097x4097 grid: 4837 ms unthreaded / 4370 ms on 8 bands with the test inline, 4423 ms
## unthreaded / 768 ms on 8 bands with it hoisted into this bool). Never move it back into the loop.
static func _blend_rows(td: PackedFloat32Array, cd: PackedFloat32Array, has_cov: bool, target, src,
		weights: PackedFloat32Array, mode: int, scale: float, rect: Rect2i,
		t_row0: int, y0: int, y1: int) -> void:
	var sd: PackedFloat32Array = src.data
	var tw: int = target.rect.size.x
	var sw: int = src.rect.size.x
	var x_off: int = rect.position.x - target.rect.position.x
	var sx_off: int = rect.position.x - src.rect.position.x
	# ADD is what a plain terrain field blends with, i.e. most of the pixels: inline it rather than
	# calling blend_value() per sample.
	var is_add := mode == TerrainTypes.BlendMode.ADD
	for gy in range(y0, y1):
		var trow: int = (gy - t_row0) * tw + x_off
		var srow: int = (gy - src.rect.position.y) * sw + sx_off
		for x in rect.size.x:
			var si := srow + x
			var ws := weights[si] * scale
			if ws <= 0.0:
				continue
			var ti := trow + x
			if is_add:
				td[ti] = td[ti] + sd[si] * ws
			else:
				td[ti] = blend_value(td[ti], sd[si], ws, mode)
			if has_cov:
				# Presence, not the weight: the weight is already in the value this unit wrote.
				cd[ti] = 1.0

## Single-sample blend.
## ADD/SUBTRACT/MULTIPLY/REPLACE keep the 0.7 formulas; MAX/MIN/AVERAGE are lerped by the
## weight so they stay continuous at the domain edge.
static func blend_value(t: float, h: float, ws: float, mode: int) -> float:
	match mode:
		TerrainTypes.BlendMode.ADD:
			return t + h * ws
		TerrainTypes.BlendMode.SUBTRACT:
			return t - h * ws
		TerrainTypes.BlendMode.MAX:
			return t + (maxf(t, h) - t) * minf(ws, 1.0)
		TerrainTypes.BlendMode.MIN:
			return t + (minf(t, h) - t) * minf(ws, 1.0)
		TerrainTypes.BlendMode.MULTIPLY:
			return t * (1.0 + h * ws)
		TerrainTypes.BlendMode.AVERAGE:
			return t + ((t + h) * 0.5 - t) * minf(ws, 1.0)
		TerrainTypes.BlendMode.REPLACE:
			return t + (h - t) * minf(ws, 1.0)
	return t + h * ws
