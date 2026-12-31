extends RefCounted

## What every test file shares: small builders and a way to wait for the ground.

var t

func terrain(size := 128.0, cell := 1.0) -> Terrain:
	var out := Terrain.new()
	out.name = "Terrain"
	out.size = size
	out.cell_size = cell
	return out

func area(parent: Node, at: Vector3, size: Vector2, softness := 0.0, shape := TerrainArea.Shape.RECTANGLE) -> TerrainArea:
	var out := TerrainArea.new()
	out.position = at
	out.size = size
	out.softness = softness
	out.shape = shape
	parent.add_child(out)
	return out

func path(parent: Node, points: PackedVector3Array, width: float, softness := 0.0) -> TerrainPath:
	var out := TerrainPath.new()
	out.curve = Curve3D.new()
	for p in points:
		out.curve.add_point(p)
	out.width = width
	out.softness = softness
	parent.add_child(out)
	return out

func effect(parent: Node, type: GDScript, values := {}) -> TerrainEffect:
	var out: TerrainEffect = type.new()
	for key in values:
		out.set(key, values[key])
	parent.add_child(out)
	return out

func flat(parent: Node, height: float) -> TerrainRaise:
	return effect(parent, TerrainRaise, {"height": height, "form": TerrainRaise.Form.FLAT})

## Put [param node] in the tree if it is not, and wait until its ground is on the CPU too.
func settle(node: Terrain) -> void:
	if not node.is_inside_tree():
		t.root.add_child(node)
	var until := Time.get_ticks_msec() + 5000
	await t.process_frame
	while node.is_busy() and Time.get_ticks_msec() < until:
		await t.process_frame
	t.check("the terrain settles", not node.is_busy())

func h(node: Terrain, x: float, z: float) -> float:
	return node.height_at(node.to_global(Vector3(x, 0, z)))
