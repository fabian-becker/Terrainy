@tool
extends RefCounted

## Dirty-rect compose planning (design §4.1): which part of the grid an edit can change, and how
## large a window a compose must cover to reproduce that part exactly.
##
## Three rects, nested:
## - **dirty** `D`: the union of the footprints of every unit that was added, removed or changed
##   (old and new footprint both), found by diffing the previous plan against the new one;
## - **exact** `E`: `D` grown by the halo `H`. A neighbour-reading pass (a blur, a slope mask)
##   carries a change up to its reach, so this is every sample whose value may differ. It also
##   grows to take in the centre of any flatten whose plane is read from the composite there;
## - **window** `W`: `E` grown by `H` again. The compose runs over `W` only; every sample within
##   `H` of the window's border may read past it, so only `E` is taken from the window result.
##
## The halo is about the operation, not the space: remap, clamp, terrace, flatten-to-level and every
## blend are pointwise and need none. Only [method ModifierSnapshot.reads_neighbours] passes and
## slope masks do.
##
## A window result is byte-identical to the full compose over `E`: every pass is per sample in
## absolute grid coordinates (the blur included, see [method HMap.blurred]), and the only reads
## across samples are the ones the halo pays for.

const CompositionPlan = preload("res://addons/terrainy/gen/eval/composition_plan.gd")
const HMap = preload("res://addons/terrainy/gen/eval/hmap.gd")
const MaskSnapshot = preload("res://addons/terrainy/gen/eval/mask_snapshot.gd")

## Above this share of the grid, a window compose saves too little to be worth its splice.
const MAX_WINDOW_SHARE: float = 0.5

## Plan the window for going from [param prev_plan] to [param plan] on [param grid]. Returns an
## empty Dictionary when the edit needs a full compose (a footprint reaches the whole grid, units
## were reordered, nothing locatable changed, or the window would cover most of the grid anyway),
## otherwise `{"dirty": D, "exact": E, "window": W, "halo": H}`.
##
## [param extra] joins the dirty rect as it is: strokes since the last commit, which change the
## painted map there rather than the composite, but must be recomputed downstream all the same.
static func plan_window(prev_plan, plan, grid, max_share: float = MAX_WINDOW_SHARE,
		extra: Rect2i = Rect2i()) -> Dictionary:
	if prev_plan == null or plan == null or grid == null:
		return {}
	var full: Rect2i = grid.full_rect()
	var acc := {"rect": Rect2i(), "any": false, "full": false}
	_diff(prev_plan.root.children, plan.root.children, full, acc, grid)
	if not bool(acc["full"]):
		_diff(prev_plan.post, plan.post, full, acc, grid)
	if extra.has_area() and not bool(acc["full"]):
		_mark(acc, extra.intersection(full), grid)
	if bool(acc["full"]) or not bool(acc["any"]):
		return {}
	var dirty: Rect2i = acc["rect"]
	var halo := halo_of(prev_plan, grid, plan)
	var exact := dirty.grow(halo).intersection(full)
	exact = _take_in_flatten_centres(plan, grid, exact, full)
	var window := exact.grow(halo).intersection(full)
	if window.size.x <= 0 or window.size.y <= 0:
		return {}
	var share := float(window.size.x) * float(window.size.y) / (float(full.size.x) * float(full.size.y))
	if share > max_share:
		return {}
	return {"dirty": dirty, "exact": exact, "window": window, "halo": halo}

## The window a compose of [param plan] must cover for [param rect] to come out exact, as
## `{"exact": E, "window": W}`. For a compose that wants a few samples and not a diff (see
## [BelowSampler]): there is no change to carry, so the halo is not the plan's ([method halo_of])
## but only that of the passes that can reach the rect.
## [br]- `E` is [param rect] grown to take in the flatten centres it depends on.
## [br]- `W` is `E` grown by the reach of every neighbour-reading unit that writes inside `W`, found
## by growing until no further one is touched. A unit whose footprint stays outside `W` writes no
## sample of it, so the compose over `W` is the full compose there but for the reads past its
## border, and those are what the counted reaches pay for.
## [br]- A blur counts with the samples it reads, not with the reach of its rounding (see
## [method _reaches]): `E` matches the full compose to float rounding, not to the bit.
## [br]- A flatten that writes inside `W` has its centre taken in as well: a blur may read the
## plane it levels to.
static func window_around(plan, grid, rect: Rect2i) -> Dictionary:
	var full: Rect2i = grid.full_rect()
	var reach := {}
	_reaches(plan, grid, reach, false)
	var readers: Array = []
	if not reach.is_empty():
		for unit in plan.all_units():
			if reach.has(unit.node_id):
				readers.append([footprint(unit, grid, full), int(reach[unit.node_id])])
	var exact := _take_in_flatten_centres(plan, grid, rect.intersection(full), full)
	var need := exact
	var window := need
	for _round in 8:
		var halo := 0
		var counted := {}
		var grew := true
		while grew:
			grew = false
			window = need.grow(halo).intersection(full)
			for i in readers.size():
				if not counted.has(i) and (readers[i][0] as Rect2i).intersects(window):
					counted[i] = true
					halo += int(readers[i][1])
					grew = true
		var wider := _take_in_flatten_centres(plan, grid, window, full)
		if window.encloses(wider):
			break
		need = wider
		window = wider
	return {"exact": exact, "window": window}

## Samples a change can travel through the passes that read neighbours: the sum of every such
## unit's reach, each unit counted once with the larger of its reaches in [param plan] and
## [param other] (an edited blur may have grown or shrunk).
static func halo_of(plan, grid, other = null) -> int:
	var reach := {}
	_reaches(plan, grid, reach)
	if other != null:
		_reaches(other, grid, reach)
	var h := 0
	for id in reach:
		h += int(reach[id])
	return h

## [param to_the_bit]: count a blur with the reach its ROUNDING has ([method HMap.blur_reach]), as a
## compose that must match the full one byte for byte needs. Without it a blur counts with the
## samples it reads, `radius * iterations`: the values then agree to float rounding, which is all
## a height query asks for, over a window a fraction of the size.
static func _reaches(plan, grid, reach: Dictionary, to_the_bit: bool = true) -> void:
	for unit in plan.all_units():
		var r := 0
		if unit.mask != null and int(unit.mask.kind) == MaskSnapshot.Kind.SLOPE:
			r += 2
		if unit.kind == CompositionPlan.UnitKind.MODIFIER:
			var snap = unit.snap
			if snap.mask != null and int(snap.mask.kind) == MaskSnapshot.Kind.SLOPE:
				r += 2
			if snap.reads_neighbours():
				if to_the_bit:
					r += HMap.blur_reach(snap.radius, grid.cell, snap.iterations)
				else:
					r += HMap.blur_cells(snap.radius, grid.cell) * maxi(snap.iterations, 1) + 1
		if r > 0:
			reach[unit.node_id] = maxi(int(reach.get(unit.node_id, 0)), r)

## Diff two sibling lists. Same ids in the same relative order, or the whole of both lists is dirty
## (a reorder changes every overlap between the moved units). [param clip] bounds what a child can
## write: a LOCAL child of a field only shapes that field's own map.
static func _diff(prev_list: Array, new_list: Array, clip: Rect2i, acc: Dictionary, grid) -> void:
	var prev_by_id := {}
	for u in prev_list:
		prev_by_id[u.node_id] = u
	var new_by_id := {}
	for u in new_list:
		new_by_id[u.node_id] = u
	var common_prev: Array = []
	for u in prev_list:
		if new_by_id.has(u.node_id):
			common_prev.append(u.node_id)
	var common_new: Array = []
	for u in new_list:
		if prev_by_id.has(u.node_id):
			common_new.append(u.node_id)
	if common_prev != common_new:
		for u in prev_list:
			_mark(acc, footprint(u, grid, clip), grid)
		for u in new_list:
			_mark(acc, footprint(u, grid, clip), grid)
		return
	for u in prev_list:
		if not new_by_id.has(u.node_id):
			_mark(acc, footprint(u, grid, clip), grid)
	for u in new_list:
		if bool(acc["full"]):
			return
		var p = prev_by_id.get(u.node_id)
		if p == null:
			_mark(acc, footprint(u, grid, clip), grid)
		elif p.own_signature != u.own_signature:
			_mark(acc, footprint(p, grid, clip), grid)
			_mark(acc, footprint(u, grid, clip), grid)
		else:
			_diff_children(p, u, clip, acc, grid)

## Children are diffed one list per write target: LOCAL children of a field shape its own map
## (clipped to it), every other child writes into the enclosing composite.
static func _diff_children(p, u, clip: Rect2i, acc: Dictionary, grid) -> void:
	if u.kind != CompositionPlan.UnitKind.FIELD:
		_diff(p.children, u.children, clip, acc, grid)
		return
	var own: Rect2i = u.snap.pixel_rect(grid).intersection(clip)
	_diff(_by_space(p.children, true), _by_space(u.children, true), own, acc, grid)
	_diff(_by_space(p.children, false), _by_space(u.children, false), clip, acc, grid)

static func _by_space(children: Array, local: bool) -> Array:
	var out: Array = []
	for c in children:
		if (c.space == 0) == local:
			out.append(c)
	return out

static func _mark(acc: Dictionary, rect: Rect2i, grid) -> void:
	if rect.size.x <= 0 or rect.size.y <= 0:
		return
	if rect == grid.full_rect():
		acc["full"] = true
	acc["rect"] = rect if not bool(acc["any"]) else (acc["rect"] as Rect2i).merge(rect)
	acc["any"] = true

## Every sample [param unit] (with its subtree) can write, as the composer clips it: a field's
## pixel rect plus its non-local children, a modifier's bounds (or its mask's), a group's children.
## An unbounded modifier reaches everything [param clip] allows.
static func footprint(unit, grid, clip: Rect2i) -> Rect2i:
	var full: Rect2i = grid.full_rect()
	var r := Rect2i()
	match unit.kind:
		CompositionPlan.UnitKind.FIELD:
			r = unit.snap.pixel_rect(grid).intersection(clip)
			for c in unit.children:
				if c.space != 0:
					r = _union(r, footprint(c, grid, clip))
		CompositionPlan.UnitKind.MODIFIER:
			var snap = unit.snap
			if snap.has_bounds:
				r = grid.rect_for_world(snap.bounds, 1)
			elif snap.mask != null and not snap.mask.invert and snap.mask.bounds.size.x > 0.0 \
					and snap.mask.bounds.size.y > 0.0:
				r = grid.rect_for_world(snap.mask.bounds, 1)
			else:
				r = clip
			r = r.intersection(clip)
		CompositionPlan.UnitKind.GROUP:
			for c in unit.children:
				r = _union(r, footprint(c, grid, clip))
	return r.intersection(full)

static func _union(a: Rect2i, b: Rect2i) -> Rect2i:
	if b.size.x <= 0 or b.size.y <= 0:
		return a
	if a.size.x <= 0 or a.size.y <= 0:
		return b
	return a.merge(b)

## A flatten reads its plane from the enclosing composite AT ITS CENTRE (a delta datum), so a
## flatten that writes into [param exact] needs that centre to be exact as well. Grows the rect
## until every such centre is inside it.
static func _take_in_flatten_centres(plan, grid, exact: Rect2i, full: Rect2i) -> Rect2i:
	var flattens: Array = []
	for unit in plan.all_units():
		if unit.kind == CompositionPlan.UnitKind.MODIFIER and unit.snap.uses_target_height():
			flattens.append(unit)
	var changed := true
	var guard := 0
	while changed and guard <= flattens.size():
		changed = false
		guard += 1
		for unit in flattens:
			if not footprint(unit, grid, full).intersects(exact):
				continue
			var gp: Vector2 = grid.sample_of(unit.snap.center)
			var at := Rect2i(Vector2i(gp.floor()), Vector2i(2, 2)).grow(1).intersection(full)
			if at.size.x > 0 and not exact.encloses(at):
				exact = exact.merge(at)
				changed = true
	return exact
