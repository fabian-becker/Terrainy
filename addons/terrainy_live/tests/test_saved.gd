extends "res://addons/terrainy_live/tests/case.gd"

## The demo as a game loads it: from the saved ground. Runs with every renderer and headless.

const DEMO := "res://addons/terrainy_live/demo/juniper_pass.tscn"

func test_the_demo_starts_from_its_saved_ground() -> void:
	var scene: Node = load(DEMO).instantiate()
	var g: Terrain = scene.get_node("Terrain")
	t.check("the demo has its ground saved", g.data != null)
	# The visitor hangs in the air, where a ray for the ground would hit it.
	scene.get_node("Visitor").free()
	t.root.add_child(scene)
	t.check("ready at once", not g.is_busy())
	t.check("nothing computed", g._gpu == null)
	t.check("there are mountains", h(g, 42, -91) > 40.0, h(g, 42, -91))
	t.check("and a lake", h(g, 0, 150) < 0.0, h(g, 0, 150))
	await t.physics_frame
	await t.physics_frame
	var space := g.get_world_3d().direct_space_state
	var missed := 0
	var worst := 0.0
	for i in 300:
		var from := Vector3(-150.0 + (i * 37) % 300 + 0.31, 200, -150.0 + (i * 53) % 300 + 0.17)
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * 400))
		if hit.is_empty():
			missed += 1
		else:
			worst = maxf(worst, absf(hit["position"].y - g.height_at(from)))
	t.check("collision everywhere", missed == 0, missed)
	t.check("at the right height", worst < 0.01, worst)

func test_the_saved_ground_belongs_to_the_scene() -> void:
	var g: Terrain = load(DEMO).instantiate().get_node("Terrain")
	t.root.add_child(g.owner)
	t.check("the demo was saved after its last edit", g._stack.signature == g.data.signature)
