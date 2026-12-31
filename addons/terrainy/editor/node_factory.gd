@tool
extends RefCounted

## New Terrainy nodes with working defaults, by id. The Draw tool, the base picker and the More…
## menu all make their nodes here. Any other setup starts from Godot's Create Node dialog: every
## node type is a global class.

const PresetNameDialog = preload("res://addons/terrainy/editor/preset_name_dialog.gd")

## What a new Roughen starts with: a copy of this relief preset, at this amplitude in metres. The
## preset's own 5 m is sized for a mountain flank; a patch drawn on a hill wants less.
const ROUGHEN_PRESET := "rocky"
const ROUGHEN_AMOUNT := 1.5

static func create_node(kind: String) -> Node:
	match kind:
		"generator":
			var g := TerrainGenerator.new()
			g.name = "TerrainGenerator"
			return g
		"field_region":
			var f := TerrainFieldNode.new()
			f.name = "Field"
			return f
		"field_corridor":
			var f := TerrainFieldNode.new()
			f.name = "Corridor"
			f.domain_kind = TerrainTypes.DomainKind.CORRIDOR
			f.profile_height = -2.0
			var path := Path3D.new()
			path.name = "Route"
			path.curve = Curve3D.new()
			path.curve.add_point(Vector3(-24, 0, 0))
			path.curve.add_point(Vector3(24, 0, 0))
			f.add_child(path)
			return f
		"field_global":
			var f := TerrainFieldNode.new()
			f.name = "GlobalField"
			f.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
			f.profile_height = 0.0
			f.relief_layers = [TerrainReliefSource.new()] as Array[TerrainReliefSource]
			return f
		"heightmap":
			var h := TerrainHeightmapNode.new()
			h.name = "Heightmap"
			# Typical use: terrain base over the whole map.
			h.domain_kind = TerrainTypes.DomainKind.WHOLE_TERRAIN
			h.blend_mode = TerrainTypes.BlendMode.REPLACE
			return h
		"group":
			var g := TerrainFieldGroup.new()
			g.name = "Group"
			return g
		"smooth":
			return _named(TerrainSmoothModifier.new(), "Smooth")
		"roughen":
			var m := TerrainNoiseModifier.new()
			m.name = "Roughen"
			var relief := TerrainReliefSource.from_preset(ROUGHEN_PRESET)
			if relief == null:
				relief = TerrainReliefSource.new()
			relief.weight = ROUGHEN_AMOUNT
			# A modifier has no profile to follow; the mask fades the relief toward the edge.
			relief.follow_profile = false
			m.relief_layers = [relief] as Array[TerrainReliefSource]
			return m
		"terrace":
			return _named(TerrainTerraceModifier.new(), "Terrace")
		"clamp":
			return _named(TerrainClampModifier.new(), "Clamp")
		"remap":
			return _named(TerrainRemapModifier.new(), "Remap")
		"flatten":
			return _named(TerrainFlattenModifier.new(), "Flatten")
		"hole":
			return _named(TerrainHoleNode.new(), "Hole")
		"scatter":
			var s := TerrainScatterNode.new()
			s.name = "Scatter"
			s.mesh = BoxMesh.new()
			return s
		"paint":
			return _named(TerrainPaintLayer.new(), "PaintDelta")
	return null

static func _named(node: Node, n: String) -> Node:
	node.name = n
	return node

## The name prompt for saving [param node] as a field preset (the scene tree context menu).
static func prompt_save(node: Node) -> void:
	PresetNameDialog.popup(TerrainyPresets.KIND_FIELDS, "Save Terrainy preset", String(node.name),
		func(preset_name: String) -> Error: return TerrainyPresets.save_node(preset_name, node))
