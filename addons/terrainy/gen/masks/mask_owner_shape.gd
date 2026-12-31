@tool
@icon("res://addons/terrainy/icons/mask.svg")
class_name TerrainMaskOwnerShape
extends TerrainMaskResource

## Keeps the scatter instances inside the domain of the shape node that owns the scatter node.
##
## Parenting a scatter node to a shape reads as "only there" - the tree says the trees belong to the
## dunes - but the hierarchy carries no placement meaning: a child of a shape is simply part of the
## composition, and the scatter keeps placing over the whole terrain. This mask makes the intent
## explicit. It reads the owner's parent at snapshot time instead of copying its numbers, so moving,
## rotating or resizing the feature moves the instances with it.

const Raster = preload("res://addons/terrainy/gen/eval/raster.gd")
const CurveLut = preload("res://addons/terrainy/gen/eval/curve_lut.gd")

## Follow the shape's own domain falloff instead of cutting instances off at a hard edge.
@export var use_shape_falloff: bool = true:
	set(value):
		use_shape_falloff = value
		emit_changed()

## Owners whose footprint could not be resolved, so the "kept everything" fallback warns once per owner
## instead of once per chunk per mask.
static var _warned: Dictionary = {}

## Footprint of a shape node's *domain*: the area the nodes it owns may place in. Every domain kind has
## one, and it is expressed in world XZ like every other mask snapshot:
## [br]- [code]REGION[/code]        -> its region (rectangle, ellipse, ...) through its own transform
## [br]- [code]CORRIDOR[/code]      -> the band around its path, `domain_width / 2` either side, with
##   the field's own falloff curve available to callers that want the gradient
## [br]- [code]WHOLE_TERRAIN[/code] -> the terrain rect itself, said out loud
##
## Null means the node has no domain to give - it is not a shape node, a corridor without a path, or
## there is no grid yet. Callers must read that as "no owner", never as "no limit": a scope that cannot
## be resolved is not the same answer as a scope that was never asked for (register IX04).
##
## [param context] carries `grid` and `generator_xform`: a corridor samples its curve at the grid's cell
## size and needs the generator's Y as the elevation reference, and the whole-terrain footprint is the
## grid's world rect.
static func footprint_snapshot(shape, context: Dictionary, use_falloff: bool) -> RefCounted:
	if shape == null or not ("domain_kind" in shape):
		return null
	match int(shape.get("domain_kind")):
		TerrainTypes.DomainKind.CORRIDOR:
			return _corridor_snapshot(shape, context, use_falloff)
		TerrainTypes.DomainKind.WHOLE_TERRAIN:
			return terrain_snapshot(context)
	return _region_snapshot(shape, use_falloff)

## The whole terrain as a scope: a rectangle over the grid's world rect.
##
## This used to be spelled "null", which made "places over everything" and "the owner has no footprint"
## the same value. The two are opposite answers - one is a domain, the other is the absence of one - so
## the whole terrain now has a shape of its own.
static func terrain_snapshot(context: Dictionary) -> RefCounted:
	var grid = context.get("grid")
	if grid == null:
		return null
	var rect: Rect2 = grid.world_rect()
	if rect.size.x <= 0.0 or rect.size.y <= 0.0:
		return null
	var snap := MaskSnapshot.new()
	snap.kind = MaskSnapshot.Kind.REGION
	snap.invert = false
	snap.strength = 1.0
	snap.shape = TerrainTypes.RegionShape.RECTANGLE
	snap.half = rect.size * 0.5
	snap.bounds = rect
	snap.falloff_lut = PackedFloat32Array()
	# `value_at` works in world XZ around the snapshot's transform, so the rectangle is centred on the
	# terrain instead of being reached through a node transform.
	var c: Vector2 = rect.get_center()
	snap.inv_xform = Transform3D(Basis.IDENTITY, Vector3(-c.x, 0.0, -c.y))
	return snap

static func _region_snapshot(shape, use_falloff: bool) -> RefCounted:
	if not ("region_shape" in shape) or not ("region_size" in shape):
		return null
	var snap := MaskSnapshot.new()
	snap.kind = MaskSnapshot.Kind.REGION
	snap.invert = false
	snap.strength = 1.0
	var xform: Transform3D = shape.world_transform()
	snap.inv_xform = xform.affine_inverse()
	snap.shape = int(shape.region_shape)
	snap.half = Raster.shape_half_extents(int(shape.region_shape), shape.region_size)
	var curve: Curve = shape.domain_falloff if use_falloff else null
	snap.falloff_lut = CurveLut.bake(curve) if curve != null else PackedFloat32Array()
	snap.bounds = Raster.shape_bounds(xform, snap.half)
	return snap

## The band around a corridor's route, with the field's own width and (optionally) its own falloff.
##
## A corridor without a path has no band at all: there is nothing to be near, so it reports null rather
## than a rectangle around the whole route - that rectangle is what an unscoped placement used to look
## like while wearing a scope's name.
static func _corridor_snapshot(shape, context: Dictionary, use_falloff: bool) -> RefCounted:
	if not ("domain_width" in shape):
		return null
	var grid = context.get("grid")
	var path = shape.get_domain_path_node() if shape.has_method("get_domain_path_node") else null
	if path == null or path.curve == null:
		return null
	var gen_xform: Transform3D = context.get("generator_xform", Transform3D.IDENTITY)
	var step: float = grid.cell if grid != null else 1.0
	var polyline: PackedVector3Array = Raster.polyline_from_curve(path.curve,
		path.global_transform if path.is_inside_tree() else path.transform, step, gen_xform.origin.y)
	if polyline.size() < 2:
		return null
	var snap := MaskSnapshot.new()
	snap.kind = MaskSnapshot.Kind.PATH
	snap.invert = false
	snap.strength = 1.0
	snap.polyline = polyline
	snap.half_width = maxf(float(shape.domain_width) * 0.5, 0.0001)
	var falloff: Curve = shape.domain_falloff if use_falloff else null
	snap.falloff_lut = CurveLut.bake(falloff) if falloff != null else PackedFloat32Array()
	snap.bounds = Raster.polyline_bounds(polyline, snap.half_width)
	return snap

func make_snapshot(context: Dictionary) -> RefCounted:
	var snap := MaskSnapshot.new()
	_fill_common(snap, context)
	snap.kind = MaskSnapshot.Kind.REGION
	var owner_node = context.get("owner_node")
	var shape = owner_node.get_parent() if owner_node != null else null
	var region = footprint_snapshot(shape, context, use_shape_falloff)
	if region == null:
		# Nothing to inherit (detached node, a corridor with no route): keep every instance. A mask that
		# silently removed all of them would be indistinguishable from a placement bug - so it says so,
		# once per owner, instead of deciding for the author.
		_warn_no_footprint(owner_node, shape)
		snap.shape = 2
		snap.half = Vector2(1.0e7, 1.0e7)
		snap.bounds = Rect2(-1.0e7, -1.0e7, 2.0e7, 2.0e7)
		snap.falloff_lut = PackedFloat32Array()
		return snap
	# Keep the mask's own strength/invert from `_fill_common`, take the geometry from the shape.
	snap.kind = region.kind
	snap.inv_xform = region.inv_xform
	snap.shape = region.shape
	snap.half = region.half
	snap.polyline = region.polyline
	snap.half_width = region.half_width
	snap.falloff_lut = region.falloff_lut
	snap.bounds = region.bounds
	return snap

## One warning per (owner, reason): `make_snapshot` runs once per chunk per mask, and the message is
## about the author's scene, not about the chunk.
static func _warn_no_footprint(owner_node, shape) -> void:
	var key: int = owner_node.get_instance_id() if owner_node != null else 0
	var why := "is not parented to a shape node" if shape == null else ("'%s' has no band to give (no Path3D route)"
		% shape.name)
	if str(_warned.get(key, "")) == why:
		return
	_warned[key] = why
	push_warning("[terrainy] TerrainMaskOwnerShape: '%s' %s - every instance is kept. Parent the scatter node to a shape, or drop the mask." % [
		owner_node.name if owner_node != null else "<no owner>", why])
