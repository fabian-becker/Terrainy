extends SceneTree

## Regenerates the built-in field presets in res://addons/terrainy/presets/fields/.
##
##   godot --headless --path . --script res://addons/terrainy/presets/build_field_presets.gd
##
## The presets are the recipes of docs/terrainy2/recipes.md as files. Change them here, not in the
## `.tscn` files, so every preset stays reproducible; test_field_presets checks the result.

const OUT := "res://addons/terrainy/presets/fields"

func _init() -> void:
	DirAccess.make_dir_recursive_absolute(OUT)
	var presets := {
		"hill": _hill(),
		"mountain": _mountain(),
		"canyon": _canyon(),
		"river": _river(),
		"road": _road(),
		"island": _island(),
	}
	var failed := 0
	for preset_name in presets:
		var node: Node = presets[preset_name]
		var packed := TerrainyPresets.pack_node(node)
		var err := ResourceSaver.save(packed, OUT.path_join(preset_name + ".tscn")) if packed else ERR_CANT_CREATE
		print("%s: %s" % [preset_name, error_string(err)])
		failed += int(err != OK)
		node.free()
	quit(failed)

## A profile curve through [param points] (x = edge 0 → centre 1); [param slopes] are the tangents
## at each point (0 = level there).
static func _curve(points: Array, slopes: Array) -> Curve:
	var c := Curve.new()
	c.min_value = -1.0
	c.max_value = 1.0
	for i in points.size():
		var p: Vector2 = points[i]
		c.add_point(p, slopes[i], slopes[i])
	return c

static func _relief(preset: String, weight: float, follow: bool) -> Array[TerrainReliefSource]:
	var r := TerrainReliefSource.from_preset(preset)
	r.weight = weight
	r.follow_profile = follow
	return [r] as Array[TerrainReliefSource]

static func _region(node_name: String, shape: TerrainTypes.RegionShape, size: Vector2, height: float) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = node_name
	f.domain_kind = TerrainTypes.DomainKind.REGION
	f.region_shape = shape
	f.region_size = size
	f.profile_height = height
	return f

static func _corridor(node_name: String, width: float, height: float, route: Array) -> TerrainFieldNode:
	var f := TerrainFieldNode.new()
	f.name = node_name
	f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	f.domain_width = width
	f.profile_height = height
	var path := Path3D.new()
	path.name = "Route"
	path.curve = Curve3D.new()
	# Smooth bends: each point's handles point along the neighbours' chord, a third of the way.
	for i in route.size():
		var p: Vector3 = route[i]
		var prev: Vector3 = route[maxi(i - 1, 0)]
		var next: Vector3 = route[mini(i + 1, route.size() - 1)]
		var handle := (next - prev) / 6.0
		path.curve.add_point(p, -handle, handle)
	f.add_child(path)
	return f

func _hill() -> Node:
	var f := _region("Hill", TerrainTypes.RegionShape.CIRCLE, Vector2(80, 80), 10.0)
	f.profile = _curve([Vector2(0, 0), Vector2(1, 1)], [0.0, 0.0])
	f.relief_layers = _relief("gentle", 1.5, true)
	return f

func _mountain() -> Node:
	var f := _region("Mountain", TerrainTypes.RegionShape.CIRCLE, Vector2(160, 160), 45.0)
	f.profile = _curve([Vector2(0, 0), Vector2(0.55, 0.45), Vector2(1, 1)], [0.2, 1.6, 0.4])
	f.relief_layers = _relief("rocky", 9.0, true)
	return f

func _canyon() -> Node:
	var f := _corridor("Canyon", 44.0, 22.0,
		[Vector3(-90, 0, 10), Vector3(-30, 0, -12), Vector3(30, 0, 12), Vector3(90, 0, -6)])
	f.blend_mode = TerrainTypes.BlendMode.SUBTRACT
	f.profile = _curve([Vector2(0, 0), Vector2(0.3, 1), Vector2(1, 1)], [0.0, 0.0, 0.0])
	f.relief_layers = _relief("gentle", 3.0, true)
	return f

func _river() -> Node:
	var f := _corridor("River", 18.0, -3.0,
		[Vector3(-90, 0, 0), Vector3(-30, 0, 20), Vector3(30, 0, -20), Vector3(90, 0, 0)])
	f.blend_mode = TerrainTypes.BlendMode.MIN
	f.elevation_origin = TerrainTypes.ElevationOrigin.CURVE
	f.profile = _curve([Vector2(0, 0), Vector2(1, 1)], [0.0, 0.0])
	return f

func _road() -> Node:
	var f := _corridor("Road", 7.0, 0.0, [Vector3(-60, 0, 0), Vector3(0, 0, 8), Vector3(60, 0, 0)])
	f.blend_mode = TerrainTypes.BlendMode.REPLACE
	f.elevation_origin = TerrainTypes.ElevationOrigin.CURVE
	return f

func _island() -> Node:
	var f := _region("Island", TerrainTypes.RegionShape.ELLIPSE, Vector2(220, 160), 20.0)
	f.profile = _curve([Vector2(0, -0.2), Vector2(0.3, 0.2), Vector2(1, 1)], [0.0, 1.2, 0.3])
	f.relief_layers = _relief("gentle", 4.0, true)
	return f
