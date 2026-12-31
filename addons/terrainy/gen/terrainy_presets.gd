@tool
class_name TerrainyPresets
extends RefCounted

## Built-in and project presets: ready-made resources and node setups a user starts from.
##
## A preset is a plain file. Built-ins ship read-only with the addon; project presets live in the
## project (and so in version control) and are created from the editor with "Save as preset…".
## Using a preset always hands out a deep copy, so editing what you got never changes the preset
## (and a changed preset never changes terrains that already use it).
##
## Kinds (one sub-folder each):
## - `relief`: [TerrainReliefSource] `.tres` files.
## - `fields`: `.tscn` node setups (a field, group or modifier with its children), inserted into
##   the edited scene as local copies. Files in the pre-preset folder `res://terrainy_configs/`
##   are listed with the project presets.

const BUILTIN_DIR := "res://addons/terrainy/presets"
const KIND_RELIEF := "relief"
const KIND_FIELDS := "fields"
## Presentation hint only: never infer a field's semantics from its editable scene name.
const LANDFORM_META := &"_terrainy_landform"
## Where "Save Terrainy Configuration" wrote node setups before presets existed. Its files still
## list and insert; new saves go to the project preset folder.
const LEGACY_FIELDS_DIR := "res://terrainy_configs"

## Where project presets are written and read. A static var so tests can point it elsewhere.
static var project_dir: String = "res://terrainy_presets"
## The legacy folder, as a static var for the same reason.
static var legacy_fields_dir: String = LEGACY_FIELDS_DIR

## One-line descriptions of the built-ins (tooltips). Project presets have none.
const BUILTIN_DESCRIPTIONS := {
	"relief/gentle": "Soft, wide undulation: up to 3 m, features about 125 m across. Meadows, plains, a base for anything.",
	"relief/rocky": "A network of sharp ridges about 40 m apart, up to 5 m, fading toward the field's edge. Mountain flanks.",
	"relief/dunes": "Parallel crests about 50 m apart and four times longer along the field's local X, up to 3 m. Rotate the field to turn them.",
	"fields/hill": "A round hill, 80 m across and 10 m high, with soft rolling relief.",
	"fields/mountain": "A mountain 160 m across and 45 m high: a steep middle and rocky ridges that fade toward its foot.",
	"fields/canyon": "A canyon cut 22 m deep and 44 m wide with steep walls. Edit its Route path to steer it.",
	"fields/river": "An 18 m wide river bed 3 m below its Route path. Min blend: it only ever lowers the ground, so raise the path to cut less.",
	"fields/road": "A flat 7 m road at the height of its Route path (Replace blend). Draw the path over the terrain.",
	"fields/island": "An island 220 x 160 m rising 20 m, with gentle beaches. Place it on a terrain that lies below your sea level.",
}

## Every preset of [param kind]: `{name, path, builtin, description}`, built-ins first, each group
## by name. A legacy configuration whose name a project preset already uses is left out.
static func list(kind: String) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var dirs := [[_dir(kind, true), true], [_dir(kind, false), false]]
	if kind == KIND_FIELDS:
		dirs.append([legacy_fields_dir, false])
	var seen := {}
	for d in dirs:
		var dir: String = d[0]
		var builtin: bool = d[1]
		var names: Array[String] = []
		# A project without presets has no folder; get_files_at() would log an error for it.
		if not DirAccess.dir_exists_absolute(dir):
			continue
		for f in DirAccess.get_files_at(dir):
			# Exported builds list remapped files; the loader resolves `.remap` back to the resource.
			f = f.trim_suffix(".remap")
			if _extensions(kind).has("." + f.get_extension()):
				names.append(f)
		names.sort()
		for f in names:
			var preset_name := f.get_basename()
			var key := preset_name.to_lower()
			if seen.has(key):
				continue
			seen[key] = true
			out.append({
				"name": preset_name,
				"path": dir.path_join(f),
				"builtin": builtin,
				"description": BUILTIN_DESCRIPTIONS.get("%s/%s" % [kind, preset_name], "") if builtin else "",
			})
	return out

## The file of the preset named [param preset_name], or "" when there is none. Project presets win
## over legacy files; [method save] refuses built-in names, so a name is never both.
static func find(kind: String, preset_name: String) -> String:
	var dirs := [_dir(kind, false)]
	if kind == KIND_FIELDS:
		dirs.append(legacy_fields_dir)
	dirs.append(_dir(kind, true))
	for dir in dirs:
		for ext in _extensions(kind):
			var path: String = String(dir).path_join(preset_name + ext)
			if ResourceLoader.exists(path):
				return path
	return ""

## A deep copy of the resource preset named [param preset_name], or null when there is none.
static func instantiate(kind: String, preset_name: String) -> Resource:
	var path := find(kind, preset_name)
	if path.is_empty():
		return null
	var res := load(path)
	if res == null:
		return null
	var copy := res.duplicate(true)
	copy.resource_name = ""
	return copy

## A fresh node tree from the field preset named [param preset_name], or null. It is a plain local
## copy with no link to the preset file, so it is edited and saved with the scene like any node.
static func instantiate_node(preset_name: String) -> Node:
	return _instantiate_field(find(KIND_FIELDS, preset_name))

## Drawing always uses the shipped recipe, even if a legacy preset shadows its name.
static func instantiate_builtin_field(preset_name: String) -> TerrainFieldNode:
	var path := _dir(KIND_FIELDS, true).path_join(preset_name + ".tscn")
	return _instantiate_field(path) as TerrainFieldNode

static func _instantiate_field(path: String) -> Node:
	if path.is_empty():
		return null
	var packed := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	if packed == null:
		return null
	var node := packed.instantiate()
	if node != null:
		node.scene_file_path = ""
		if path.get_base_dir() == _dir(KIND_FIELDS, true):
			node.set_meta(LANDFORM_META, path.get_file().get_basename())
	return node

## Why [param preset_name] cannot be saved as a project preset of [param kind], or "" when it can.
static func name_problem(kind: String, preset_name: String) -> String:
	var clean := preset_name.strip_edges()
	if clean.is_empty():
		return "Enter a name."
	if not clean.is_valid_filename():
		return "The name cannot contain : / \\ ? * \" | % < >."
	for entry in list(kind):
		if entry["builtin"] and String(entry["name"]).nocasecmp_to(clean) == 0:
			return "'%s' is a built-in preset; pick another name." % clean
	return ""

## True when a project preset with that name already exists (saving replaces it).
static func project_preset_exists(kind: String, preset_name: String) -> bool:
	return FileAccess.file_exists(project_path(kind, preset_name))

static func project_path(kind: String, preset_name: String) -> String:
	return _dir(kind, false).path_join(preset_name.strip_edges() + String(_extensions(kind)[0]))

## Save a deep copy of [param resource] as the project preset [param preset_name]. The resource you
## are editing stays embedded where it is; only the copy is written.
static func save(kind: String, preset_name: String, resource: Resource) -> Error:
	if resource == null or not name_problem(kind, preset_name).is_empty():
		return ERR_INVALID_PARAMETER
	var err := DirAccess.make_dir_recursive_absolute(_dir(kind, false))
	if err != OK:
		return err
	var copy := resource.duplicate(true)
	copy.resource_name = preset_name.strip_edges()
	return ResourceSaver.save(copy, project_path(kind, preset_name))

## Save [param node] and its children as the field preset [param preset_name]. See [method pack_node].
static func save_node(preset_name: String, node: Node) -> Error:
	if node == null or not name_problem(KIND_FIELDS, preset_name).is_empty():
		return ERR_INVALID_PARAMETER
	var err := DirAccess.make_dir_recursive_absolute(_dir(KIND_FIELDS, false))
	if err != OK:
		return err
	var packed := pack_node(node)
	if packed == null:
		return ERR_CANT_CREATE
	return ResourceSaver.save(packed, project_path(KIND_FIELDS, preset_name))

## A self-contained [PackedScene] of [param node] and its children. The copy is moved to the origin
## (position only: rotation and scale are part of the shape) and owns all its children.
static func pack_node(node: Node) -> PackedScene:
	var copy := node.duplicate()
	if copy is Node3D:
		copy.transform = Transform3D(copy.transform.basis, Vector3.ZERO)
	_own(copy, copy)
	var packed := PackedScene.new()
	var err := packed.pack(copy)
	copy.free()
	return packed if err == OK else null

## Delete the project or legacy preset file at [param path]. Built-ins are never deleted.
static func delete(path: String) -> Error:
	if path.begins_with(BUILTIN_DIR + "/"):
		return ERR_UNAUTHORIZED
	return DirAccess.remove_absolute(path)

static func _own(node: Node, owner_node: Node) -> void:
	for child in node.get_children():
		child.owner = owner_node
		_own(child, owner_node)

static func _extensions(kind: String) -> Array:
	return [".tscn", ".scn"] if kind == KIND_FIELDS else [".tres", ".res"]

static func _dir(kind: String, builtin: bool) -> String:
	return (BUILTIN_DIR if builtin else project_dir).path_join(kind)
