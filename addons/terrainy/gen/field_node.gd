@tool
@icon("res://addons/terrainy/icons/field.svg")
class_name TerrainFieldNode
extends TerrainComposableNode

## THE height contributor of Terrainy 2: a domain (where it acts) x a profile (cross-section)
## x a relief stack (noise on top) x a blend.
##
## Every 0.x landform (mountain, canyon, volcano, island, dunes, roads, rivers...) is a
## configuration of this node; see docs/terrainy2/recipes.md. Children compose in tree order:
## a Local-space child field or modifier shapes only this field's own output.

const FieldSnapshot = preload("res://addons/terrainy/gen/eval/field_snapshot.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")
const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const Signature = preload("res://addons/terrainy/gen/eval/signature.gd")

@export_group("Domain")
## Region: a footprint around the node. Corridor: a Path3D child supplies the route.
## Global: the whole terrain.
@export var domain_kind: TerrainTypes.DomainKind = TerrainTypes.DomainKind.REGION:
	set(value):
		# An int outside the enum used to compose an EMPTY field: `field_snapshot`'s match falls through
		# to `_: pass`, so the weight stays 0 everywhere while the node still reports a footprint. An
		# unknown kind falls back to the declared default (REGION) - clamping instead would invent
		# WHOLE_TERRAIN for any value above the enum, which repaints the whole map.
		var kind := int(value)
		if kind < 0 or kind >= TerrainTypes.DomainKind.size():
			push_warning("[Terrainy] domain_kind %d is outside the enum; using REGION" % kind)
			kind = TerrainTypes.DomainKind.REGION
		domain_kind = kind as TerrainTypes.DomainKind
		notify_property_list_changed()
		_commit()

@export var region_shape: TerrainTypes.RegionShape = TerrainTypes.RegionShape.CIRCLE:
	set(value):
		region_shape = value
		_commit()

## Full footprint size in meters (X, Z) of a Region domain. Node rotation/scale apply.
@export var region_size: Vector2 = Vector2(64, 64):
	set(value):
		region_size = value.max(Vector2(0.1, 0.1))
		_commit()

## Path3D supplying the corridor route. Empty = first Path3D child.
@export var domain_path: NodePath:
	set(value):
		domain_path = value
		_rebind_path()
		_commit()

## Full corridor width in meters.
@export var domain_width: float = 12.0:
	set(value):
		domain_width = maxf(value, 0.1)
		_commit()

## Weight from the domain edge (x = 0) to full weight. The fresh curve reproduces the 0.7
## analytic falloff. Null = hard edge.
@export var domain_falloff: Curve = CurveLut.default_falloff():
	set(value):
		_track_resource(domain_falloff, value)
		domain_falloff = value
		_domain_falloff_cleared = value == null
		_commit()

## Persists an explicit null (hard edge): Godot does not serialize a null Object property
## because it equals the typed default, so the cleared state is stored separately.
@export_storage var _domain_falloff_cleared: bool = false:
	set(value):
		_domain_falloff_cleared = value
		if value and domain_falloff != null:
			domain_falloff = null

@export_group("Profile")
## Cross-section: x = edge (0) -> center (1), y = multiplier. Null = flat (1.0).
## For corridors x runs across the width.
@export var profile: Curve:
	set(value):
		_track_resource(profile, value)
		profile = value
		_commit()

## Amplitude in meters (gizmo height handle). Negative values carve.
@export var profile_height: float = 10.0:
	set(value):
		profile_height = value
		_commit()

@export var profile_offset: float = 0.0:
	set(value):
		profile_offset = value
		_commit()

## Local: the field sits at the node's height (+ offset). Curve: follow the corridor curve's
## own elevation (roads/rivers). World: pin to the absolute elevation profile_offset.
@export var elevation_origin: TerrainTypes.ElevationOrigin = TerrainTypes.ElevationOrigin.LOCAL:
	set(value):
		elevation_origin = value
		_commit()

@export_group("Relief")
@export var relief_layers: Array[TerrainReliefSource] = []:
	set(value):
		for r in relief_layers:
			_track_resource(r, null)
		relief_layers = value
		for r in relief_layers:
			_track_resource(null, r)
		_commit()

@export_group("Blend")
@export var blend_mode: TerrainTypes.BlendMode = TerrainTypes.BlendMode.ADD:
	set(value):
		blend_mode = value
		_commit()

@export_range(0.0, 2.0, 0.001) var strength: float = 1.0:
	set(value):
		strength = value
		_commit()

@export_group("Mask")
@export var mask: TerrainMaskResource:
	set(value):
		_track_resource(mask, value)
		mask = value
		_commit()

@export_group("Surface")
@export var surface_contributions: Array[TerrainySurfaceContribution] = []:
	set(value):
		for c in surface_contributions:
			_track_resource(c, null)
		surface_contributions = value
		for c in surface_contributions:
			_track_resource(null, c)
		_commit()

## How far (m) the terrain under a point of a laid route may move before the route counts as
## having been left behind by it (see [method update_route_stale]).
const ROUTE_TOLERANCE := 0.5
## Two places closer together than this (m, in XZ) are the same route point.
const ROUTE_PLACE := 0.01

## The ground a laid route was laid on: per route point, its place and the height of the terrain
## BELOW this field there, in the generator's space. Kept by [method update_route_stale] and saved
## with the scene, so ground that moved while the scene was closed is still found. Not shown in
## the Inspector, and it requests no rebuild: it describes the route, it does not shape it.
@export_storage var route_ground: PackedVector3Array = PackedVector3Array()
## True while the terrain under a point of this field's laid route has moved by more than
## [constant ROUTE_TOLERANCE] since the point was laid. The scene dock shows it as a warning and
## the gizmo in another colour. A finding, not a setting: nothing moves the route for it.
var route_stale: bool = false
## The farthest (m) the terrain has moved under a route point, as of the last
## [method update_route_stale].
var route_drift: float = 0.0

var _bound_path: Path3D = null
var _last_path_xform: Transform3D = Transform3D.IDENTITY

## Defaults that are objects use non-constant initializers instead of _init(): Godot then
## always serializes the property, so an explicit null (hard edge) survives save / load.
func _init() -> void:
	super._init()
	_track_resource(null, domain_falloff)

func _ready() -> void:
	_rebind_path()
	set_process(Engine.is_editor_hint())

func _process(_delta: float) -> void:
	# Path3D nodes do not notify their parent when moved; poll cheaply in the editor.
	if domain_kind != TerrainTypes.DomainKind.CORRIDOR:
		return
	var path := get_domain_path_node()
	if path != _bound_path:
		_rebind_path()
		_commit()
	elif path and path.is_inside_tree() and not path.global_transform.is_equal_approx(_last_path_xform):
		_last_path_xform = path.global_transform
		_commit()

func _notification(what: int) -> void:
	super._notification(what)
	if what == NOTIFICATION_CHILD_ORDER_CHANGED and is_inside_tree():
		_rebind_path()
		if Engine.is_editor_hint():
			update_configuration_warnings()

func _append_warnings(out: PackedStringArray) -> void:
	if domain_kind == TerrainTypes.DomainKind.CORRIDOR:
		var path := get_domain_path_node()
		if not domain_path.is_empty() and not (get_node_or_null(domain_path) is Path3D):
			out.append("Domain Path '%s' does not point at a Path3D." % domain_path)
		if path == null:
			out.append("A Corridor needs a route: add a Path3D child (or set Domain Path).")
		elif path.curve == null or path.curve.point_count < 2:
			out.append("The route '%s' needs at least two curve points." % path.name)
		elif route_stale and has_laid_route():
			out.append("The terrain under this route has moved by up to %.1f m since the route was laid, so the route no longer follows it. Right-click the node: \"Drape Route on Terrain\" lays every point on the ground as it is now, \"Keep Route as Laid\" accepts the route where it is." % route_drift)
	if is_zero_approx(strength):
		out.append("Strength is 0, so this field has no effect.")
	_append_shape_warnings(out)
	out.append_array(mask_warnings(mask, self))

## Warnings about what the field puts into the terrain (a heightmap reads its source instead).
func _append_shape_warnings(out: PackedStringArray) -> void:
	var additive := blend_mode == TerrainTypes.BlendMode.ADD or blend_mode == TerrainTypes.BlendMode.SUBTRACT
	if not additive or not is_zero_approx(profile_height) or not surface_contributions.is_empty():
		return
	for r in relief_layers:
		if r != null and r.enabled and not is_zero_approx(r.weight):
			return
	out.append("Profile Height is 0 and no relief layer is active, so this field adds nothing. Set Profile Height or add a relief layer.")

func _validate_property(property: Dictionary) -> void:
	var pname: String = property["name"]
	var region_only := ["region_shape", "region_size"]
	var corridor_only := ["domain_path", "domain_width"]
	if pname in region_only and domain_kind != TerrainTypes.DomainKind.REGION:
		property["usage"] = PROPERTY_USAGE_NO_EDITOR | PROPERTY_USAGE_STORAGE
	if pname in corridor_only and domain_kind != TerrainTypes.DomainKind.CORRIDOR:
		property["usage"] = PROPERTY_USAGE_NO_EDITOR | PROPERTY_USAGE_STORAGE

func get_unit_kind() -> int:
	return 0  # CompositionPlan.UnitKind.FIELD

## The Path3D driving a Corridor domain (explicit path or first Path3D child).
func get_domain_path_node() -> Path3D:
	if not domain_path.is_empty() and is_inside_tree():
		var node := get_node_or_null(domain_path)
		if node is Path3D:
			return node
	for child in get_children():
		if child is Path3D:
			return child
	return null

# --- Laid routes ----------------------------------------------------------------------------------
# A corridor that takes its height from its route (a road, a river) is LAID on the terrain: its
# points hold heights that were chosen against the ground as it was. Those heights are plain
# numbers in the curve, so the route stays where it is when the ground below it moves, and turns
# into a cutting or an embankment without a word. The functions below read the ground and say so.
#
# What is compared is the ground then and the ground now, not the route and the ground: a river
# graded 30 m into a hillside is not a finding, a hill pushed under a road is.

## True for a corridor that takes its height from its route.
func has_laid_route() -> bool:
	return domain_kind == TerrainTypes.DomainKind.CORRIDOR and elevation_origin == TerrainTypes.ElevationOrigin.CURVE

## The control points of the route in world space. Empty without a route.
func route_points() -> PackedVector3Array:
	var points := PackedVector3Array()
	var path := get_domain_path_node()
	if path == null or path.curve == null:
		return points
	var xform := path.global_transform if path.is_inside_tree() else world_transform() * path.transform
	for i in path.curve.point_count:
		points.append(xform * path.curve.get_point_position(i))
	return points

## [method route_points] with each point's height taken from the terrain BELOW this field
## ([method TerrainGenerator.get_heights_below]): the composed terrain holds the route itself, so
## a route laid on that would follow its own cut. The points come back as they are while the
## generator has no ground to report.
func route_points_on_ground() -> PackedVector3Array:
	var points := route_points()
	var generator := get_generator() as TerrainGenerator
	if generator == null or points.is_empty() or not generator.knows_ground_below():
		return points
	var ground: PackedFloat32Array = generator.get_heights_below(self, points)
	for i in points.size():
		points[i] = Vector3(points[i].x, ground[i], points[i].z)
	return points

## The ground under the route as it is now, in the form of [member route_ground]. Empty while the
## generator has no ground to report.
func route_ground_now() -> PackedVector3Array:
	var generator := get_generator() as TerrainGenerator
	if generator == null or not generator.knows_ground_below():
		return PackedVector3Array()
	var to_generator := generator.global_transform.affine_inverse()
	var ground := route_points_on_ground()
	for i in ground.size():
		ground[i] = to_generator * ground[i]
	return ground

## The height [member route_ground] holds for the place [param at], or NAN when the route was
## never laid there. Point [param index] is looked at first: it is the one, unless points were
## added or removed.
func _laid_ground(at: Vector3, index: int) -> float:
	var flat := Vector2(at.x, at.z)
	if index < route_ground.size() and flat.distance_to(Vector2(route_ground[index].x, route_ground[index].z)) < ROUTE_PLACE:
		return route_ground[index].y
	for laid in route_ground:
		if flat.distance_to(Vector2(laid.x, laid.z)) < ROUTE_PLACE:
			return laid.y
	return NAN

## Compare the ground under the route with the ground it was laid on, and set
## [member route_stale] and [member route_drift].
## [br]- Only the control points are looked at: between them a route spans the ground on purpose.
## [br]- A point at a place the route was never laid on is new there (the route was just drawn, the
## point moved, the scene is from before this check existed): the ground it finds becomes the
## ground it was laid on. So moving a point, or the whole road, is never a finding; what the author
## places is the author's.
## [br]- Nothing is measured, and nothing changes, while the generator has no ground to report.
##
## Cheap enough to run after every rebuild (a few samples per point); it requests none itself.
## Returns [member route_stale].
func update_route_stale() -> bool:
	var drift := 0.0
	if has_laid_route():
		var now := route_ground_now()
		if now.is_empty():
			return route_stale
		var laid := PackedVector3Array()
		for i in now.size():
			var known := _laid_ground(now[i], i)
			if is_nan(known):
				known = now[i].y
			laid.append(Vector3(now[i].x, known, now[i].z))
			drift = maxf(drift, absf(now[i].y - known))
		if laid != route_ground:
			route_ground = laid
	var stale := drift > ROUTE_TOLERANCE
	var changed := stale != route_stale or (stale and not is_equal_approx(drift, route_drift))
	route_stale = stale
	route_drift = drift
	if changed:
		update_gizmos()
		if Engine.is_editor_hint() and is_inside_tree():
			update_configuration_warnings()
	return route_stale

func _rebind_path() -> void:
	var path := get_domain_path_node() if is_inside_tree() or get_child_count() > 0 else null
	if _bound_path == path:
		return
	if _bound_path and is_instance_valid(_bound_path) and _bound_path.curve_changed.is_connected(_commit):
		_bound_path.curve_changed.disconnect(_commit)
	_bound_path = path
	if _bound_path:
		_bound_path.curve_changed.connect(_commit)
		if _bound_path.is_inside_tree():
			_last_path_xform = _bound_path.global_transform

## Worker-safe snapshot. [param context] keys: `grid`, `generator_xform`, `noise_seed`.
func make_snapshot(context: Dictionary) -> RefCounted:
	var snap := FieldSnapshot.new()
	_fill_snapshot(snap, context)
	return snap

func _fill_snapshot(snap, context: Dictionary) -> void:
	var gen_xform: Transform3D = context.get("generator_xform", Transform3D.IDENTITY)
	var grid = context.get("grid")
	snap.domain_kind = domain_kind
	snap.xform = world_transform()
	snap.inv_xform = world_transform().affine_inverse()
	snap.shape = region_shape
	snap.half = Raster.shape_half_extents(region_shape, region_size)
	snap.has_falloff = domain_falloff != null
	snap.falloff_lut = CurveLut.bake(domain_falloff, 1.0) if domain_falloff else PackedFloat32Array()
	snap.profile_lut = CurveLut.bake(profile, 1.0)
	snap.profile_height = profile_height
	snap.profile_offset = profile_offset
	snap.elevation_origin = elevation_origin
	snap.node_rel_y = world_transform().origin.y - gen_xform.origin.y
	snap.generator_y = gen_xform.origin.y
	snap.strength = strength
	match domain_kind:
		TerrainTypes.DomainKind.WHOLE_TERRAIN:
			snap.bounds = grid.world_rect() if grid else Rect2()
		TerrainTypes.DomainKind.CORRIDOR:
			snap.half_width = domain_width * 0.5
			var path := get_domain_path_node()
			if path and path.curve:
				var step: float = grid.cell if grid else 1.0
				snap.polyline = Raster.polyline_from_curve(path.curve, (path.global_transform if path.is_inside_tree() else path.transform), step, gen_xform.origin.y)
			snap.bounds = Raster.polyline_bounds(snap.polyline, snap.half_width)
		_:
			snap.bounds = Raster.shape_bounds(world_transform(), snap.half)
	var seed_base: int = context.get("noise_seed", 0)
	# Flattened relief stack: parallel arrays instead of one Dictionary per layer, so the pixel loop
	# reads a packed index instead of a String-keyed Dictionary entry (eight per layer per sample).
	snap.relief_noise.clear()
	snap.relief_cos.clear()
	snap.relief_sin.clear()
	snap.relief_sx.clear()
	snap.relief_sy.clear()
	snap.relief_mx.clear()
	snap.relief_my.clear()
	snap.relief_weight.clear()
	snap.relief_offset.clear()
	snap.relief_follow.clear()
	snap.relief_mul.clear()
	for r in relief_layers:
		if r == null or not r.enabled or r.noise == null:
			continue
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
		snap.relief_follow.append(1 if r.follow_profile else 0)
		snap.relief_mul.append(1 if int(r.blend) == 1 else 0)
	snap.signature = _own_signature(snap, seed_base)

func _own_signature(snap, seed_base: int) -> String:
	var parts := PackedStringArray([
		get_script().resource_path, var_to_str(snap.xform), str(domain_kind), str(region_shape),
		var_to_str(region_size), var_to_str(domain_width), Signature.of_value(snap.polyline),
		Signature.of_value(snap.falloff_lut), Signature.of_value(snap.profile_lut),
		var_to_str(profile_height), var_to_str(profile_offset), str(elevation_origin),
		var_to_str(snap.generator_y), var_to_str(strength), str(seed_base),
	])
	for r in relief_layers:
		parts.append(Signature.of_object(r) if r else "null")
	return "|".join(parts)

func get_influence_bounds() -> Rect2:
	if not is_inside_tree():
		return Rect2()
	var generator := get_generator()
	match domain_kind:
		TerrainTypes.DomainKind.WHOLE_TERRAIN:
			return generator.get_terrain_world_rect() if generator else Rect2()
		TerrainTypes.DomainKind.CORRIDOR:
			var path := get_domain_path_node()
			if path == null or path.curve == null:
				return Rect2()
			return Raster.polyline_bounds(Raster.polyline_from_curve(path.curve, path.global_transform, 2.0), domain_width * 0.5)
		_:
			return Raster.shape_bounds(global_transform, Raster.shape_half_extents(region_shape, region_size))

## Profile value (0..1 multiplier) at normalized domain coordinate e (edge 0 -> center 1).
func sample_profile(e: float) -> float:
	return profile.sample(lerpf(profile.min_domain, profile.max_domain, e)) if profile else 1.0

## World Y of this field's profile datum, i.e. where `profile * profile_height` starts.
##
## Additive blends (ADD/SUBTRACT) add on top of the composite's `base_height`, so their datum
## moves with it; target blends (MAX/MIN/AVERAGE/REPLACE) set an absolute level and ignore it.
## `Curve` corridors use the route's own elevation at [param along] (0 = start, 1 = end);
## region/global domains fall back to the node height. The editor gizmos draw the footprint and
## cross-section here instead of at node-local y = 0.
func elevation_anchor_world_y(along: float = 0.5) -> float:
	var base := 0.0
	if TerrainTypes.is_delta_blend(blend_mode):
		var generator := get_generator()
		if generator is TerrainGenerator:
			base = generator.base_height
	if elevation_origin == TerrainTypes.ElevationOrigin.WORLD:
		return base + profile_offset
	if elevation_origin == TerrainTypes.ElevationOrigin.CURVE and domain_kind == TerrainTypes.DomainKind.CORRIDOR:
		var path := get_domain_path_node()
		if path != null and path.curve != null and path.curve.point_count >= 2:
			var path_xf: Transform3D = path.global_transform if path.is_inside_tree() else path.transform
			var length := path.curve.get_baked_length()
			var p := path.curve.sample_baked(length * clampf(along, 0.0, 1.0))
			return (path_xf * p).y + base + profile_offset
	return world_transform().origin.y + base + profile_offset
