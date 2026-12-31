extends "res://addons/terrainy/tests/framework/test_case.gd"

## Scene-tree configuration warnings: every setup that silently does nothing (or does something the
## tree does not suggest) names itself, and a sound setup stays quiet.

func _warnings(node: Node) -> PackedStringArray:
	return node._get_configuration_warnings()

func _has(node: Node, fragment: String) -> bool:
	for w in _warnings(node):
		if fragment in w:
			return true
	return false

func _gen_with(children: Array) -> TerrainGenerator:
	var gen := make_generator()
	gen.auto_update = false
	for child in children:
		gen.add_child(child)
	spawn(gen)
	return gen

func test_a_plain_field_and_generator_have_no_warnings() -> void:
	var field := make_field()
	var gen := _gen_with([field])
	t.check_eq(_warnings(field), PackedStringArray(), "a default field is fine")
	t.check_eq(_warnings(gen), PackedStringArray(), "a default generator is fine")

func test_a_node_outside_any_generator_says_it_has_no_effect() -> void:
	var holder := Node3D.new()
	var field := make_field()
	holder.add_child(field)
	spawn(holder)
	t.check(_has(field, "Not below a TerrainGenerator"), "orphan field warns")

func test_a_corridor_without_a_route_warns_until_it_has_one() -> void:
	var field := make_field()
	field.domain_kind = TerrainTypes.DomainKind.CORRIDOR
	_gen_with([field])
	t.check(_has(field, "needs a route"), "no Path3D child")
	var path := Path3D.new()
	path.curve = Curve3D.new()
	path.curve.add_point(Vector3(-10, 0, 0))
	field.add_child(path)
	t.check(_has(field, "at least two curve points"), "a one-point route")
	path.curve.add_point(Vector3(10, 0, 0))
	t.check_eq(_warnings(field), PackedStringArray(), "a two-point route is fine")

func test_a_field_that_adds_nothing_says_so() -> void:
	var field := make_field(0.0)
	_gen_with([field])
	t.check(_has(field, "adds nothing"), "zero height, no relief")
	field.relief_layers = [TerrainReliefSource.new()] as Array[TerrainReliefSource]
	t.check(not _has(field, "adds nothing"), "relief gives it content")
	field.strength = 0.0
	t.check(_has(field, "Strength is 0"), "zero strength")

func test_a_group_space_modifier_under_a_field_points_at_local_space() -> void:
	var field := make_field()
	var smooth := TerrainSmoothModifier.new()
	smooth.space = TerrainTypes.Space.GROUP
	field.add_child(smooth)
	var flatten := TerrainFlattenModifier.new()
	flatten.space = TerrainTypes.Space.GROUP
	field.add_child(flatten)
	var group := TerrainFieldGroup.new()
	group.add_child(make_field())
	var group_smooth := TerrainSmoothModifier.new()
	group.add_child(group_smooth)
	_gen_with([field, group])
	t.check(_has(smooth, "Set Space to Local"), "Group space under a field acts on the whole terrain")
	t.check(_has(smooth, "whole terrain"), "and names what it acts on")
	smooth.space = TerrainTypes.Space.LOCAL
	t.check_eq(_warnings(smooth), PackedStringArray(), "Local space is what the tree suggests")
	smooth.space = TerrainTypes.Space.GROUP
	smooth.mask = TerrainMaskRegion.new()
	t.check(not _has(smooth, "Set Space to Local"), "a masked modifier is bounded by its mask")
	t.check_eq(_warnings(flatten), PackedStringArray(), "a flatten only acts in its footprint")
	t.check_eq(_warnings(group_smooth), PackedStringArray(), "Group space directly under a group is the point")

func test_a_node_under_a_modifier_is_unreachable() -> void:
	var smooth := TerrainSmoothModifier.new()
	var field := make_field()
	smooth.add_child(field)
	_gen_with([smooth])
	t.check(_has(field, "never composes children"), "a field under a modifier")

func test_group_scope_and_emptiness() -> void:
	var empty := TerrainFieldGroup.new()
	var independent := TerrainFieldGroup.new()
	independent.scope = TerrainTypes.Scope.INDEPENDENT
	var folder := Node3D.new()
	folder.add_child(make_field())
	independent.add_child(folder)
	_gen_with([empty, independent])
	t.check(_has(empty, "has no fields"), "empty group")
	t.check(_has(independent, "Independent"), "independent group")
	t.check(not _has(independent, "has no fields"), "a field inside a plain folder counts")

func test_scatter_and_paint_layer_misconfiguration() -> void:
	var scatter := TerrainScatterNode.new()
	var gen := _gen_with([scatter])
	t.check(_has(scatter, "No Mesh"), "no mesh")
	scatter.mesh = BoxMesh.new()
	t.check_eq(_warnings(scatter), PackedStringArray(), "with a mesh the defaults are fine")
	scatter.slope_min = 50.0
	scatter.slope_max = 10.0
	t.check(_has(scatter, "slope filter"), "inverted slope range")
	var paint_mask := TerrainMaskPaint.new()
	paint_mask.layer_name = "Nope"
	scatter.masks = [paint_mask] as Array[TerrainMaskResource]
	t.check(_has(scatter, "no paint layer named 'Nope'"), "a paint mask naming a missing layer")
	var path_mask := TerrainMaskPath.new()
	path_mask.path_node = NodePath("Missing")
	scatter.masks = [path_mask] as Array[TerrainMaskResource]
	t.check(_has(scatter, "does not point at a Path3D"), "a path mask naming a missing node")

	var layer := gen.add_paint_layer(TerrainPaintLayer.PaintKind.TEXTURE, "Tex")
	layer.texture_layer_index = 3
	t.check(_has(layer, "outside the generator's palette"), "texture index beyond an empty palette")
	var stray := TerrainPaintLayer.new()
	var holder := Node3D.new()
	holder.add_child(stray)
	gen.add_child(holder)
	t.check(_has(stray, "direct child of a TerrainGenerator"), "a paint layer below a folder")

func test_a_nested_generator_warns_and_is_skipped_by_the_outer_one() -> void:
	var inner := make_generator()
	inner.auto_update = false
	inner.add_child(make_field(5.0))
	var outer := _gen_with([inner])
	outer.rebuild_now()
	t.check(_has(inner, "Nested inside the TerrainGenerator"), "nested generator warns")
	t.check_eq(outer.get_plan().unit_count, 0, "the outer plan does not compose the inner field")
	t.check(absf(h_at(outer, 0, 0)) < 0.001, "the outer terrain stays flat (%.3f)" % h_at(outer, 0, 0))
