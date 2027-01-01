@tool
extends RefCounted

## One drag that slides areas and paths across the ground. Knows nothing about the editor or undo.

const Picking = preload("res://addons/terrainy_live/editor/picking.gd")

## Pixels the mouse travels before a press is a drag.
const THRESHOLD := 5.0

var places: Array = []
var terrain: Terrain
## Where the press was: on screen, and on the ground.
var press := Vector2.ZERO
var grab := Vector3.ZERO
var moving := false
var _from := PackedVector3Array()

func _init(p_places: Array, p_terrain: Terrain, p_grab: Vector3, p_press: Vector2) -> void:
	places = p_places
	terrain = p_terrain
	grab = p_grab
	press = p_press
	for place: Node3D in places:
		_from.append(place.position)

## Those of [param nodes] a drag moves: nothing locked, and nothing that moves with its parent anyway.
static func movable(nodes: Array) -> Array:
	return nodes.filter(func(node: Node) -> bool:
		return (node is TerrainArea or node is TerrainPath) and not node.has_meta(&"_edit_lock_") \
			and not nodes.any(func(other: Node) -> bool: return other != node and not other is Terrain and other.is_ancestor_of(node)))

## True when a global point lies on one of [param nodes].
static func on_one_of(nodes: Array, at: Vector3) -> bool:
	return nodes.any(func(node: Node3D) -> bool: return node.is_visible_in_tree() and Picking.middle_of(node, at) > 0.0)

## Follow the mouse. Measured on the level of the press: the ground itself changes under the mouse.
## The height of the places stays, and with it that of a pad that does not follow the ground.
func to(at: Vector2, from: Vector3, direction: Vector3) -> void:
	if not moving and at.distance_to(press) < THRESHOLD:
		return
	moving = true
	var hit = Plane(Vector3.UP, grab.y).intersects_ray(from, direction)
	# Near the horizon a pixel is a kilometre.
	if hit == null or hit.distance_to(grab) > terrain.size * 1.5:
		return
	cancel()
	for place: Node3D in places:
		if is_instance_valid(place):
			place.global_position += Vector3(hit.x - grab.x, 0.0, hit.z - grab.z)

## Everything back to where it was.
func cancel() -> void:
	for i in places.size():
		if is_instance_valid(places[i]):
			places[i].position = _from[i]

## Each place with its position before and now. Empty when nothing moved.
func moves() -> Array:
	var out := []
	for i in places.size():
		if is_instance_valid(places[i]) and not places[i].position.is_equal_approx(_from[i]):
			out.append([places[i], _from[i], places[i].position])
	return out
