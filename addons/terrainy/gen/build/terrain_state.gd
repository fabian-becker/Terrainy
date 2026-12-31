@tool
extends RefCounted

## The committed terrain of one generator: the maps, planes, palette and signatures of the last
## compose. [CompositionCommit] replaces it as a whole, [PaintPatcher] edits it in place under a
## brush stroke, everything else reads it. Main thread only, except for the buffers a compose job
## was handed (those are never written in place while it runs).

var grid = null
var plan = null
var procedural = null
var final = null
var final_image: Image = null
var holes = null
var nav_holes = null
var planes: Dictionary = {}
var planes_revision: int = 0
var unit_weights: Dictionary = {}
var palette: Array = []
var owned: Array = []
var palette_capture: Array = []
var eval_cache: Dictionary = {}
## Grid signature the evaluated field maps in [member eval_cache] belong to. Field snapshot signatures
## do not include the grid, so maps evaluated on another grid must not be reused.
var eval_grid_signature: String = ""
## Bumped whenever paint data changes while a compose job may be in flight. Jobs carry the epoch
## they were built with; a stale result is dropped instead of overwriting a newer stroke.
var paint_epoch: int = 0
var compose_signature: String = ""
var paint_signature: String = ""
## Paint signature with every layer's data revision taken out: the paint SETUP (layers, kinds,
## settings, holes, palette, grids) of the committed terrain. A rebuild whose paint differs from
## the committed one only by revisions can recompute just the stroked area (dirty-rect compose).
var paint_struct_signature: String = ""
## Grid rect of every stroke since the last commit, and whether that is all that changed in the
## paint (false once anything else reset the paint: a structure edit, a mask stroke, a resample).
var paint_dirty: Rect2i = Rect2i()
var paint_dirty_valid: bool = true
## layer_uid -> data revision a layer announced (`layer_changed`) that no stroke rect has accounted
## for yet. An undo announces and then reports its rect at the same revision; `set_data` / `clear`
## announce and never do, so they keep the dirty-rect path off until a commit includes them.
var paint_unrected: Dictionary = {}
## True while the terrain material still has to follow the palette, the planes or a setting.
var material_dirty: bool = true
## Composition statistics of the last commit, for the diagnostics.
var stats: Dictionary = {}

## Something about the paint changed that no stroke rect covers: the next rebuild runs the paint
## stage over the whole terrain.
func invalidate_paint() -> void:
	paint_signature = ""
	paint_dirty_valid = false

## Forget everything a compose could reuse. The evaluation cache is replaced, not cleared: a worker
## in flight may still read the old dictionary.
func invalidate_all() -> void:
	eval_cache = {}
	eval_grid_signature = ""
	paint_epoch += 1
	compose_signature = ""
	invalidate_paint()
	material_dirty = true

## Put new planes in place, with a revision the material can tell apart from the last one.
func set_planes(value: Dictionary) -> void:
	planes = value
	planes_revision += 1
	planes["revision"] = planes_revision

## Blit a dirty-rect compose's plane patch ([method RebuildController.control_patch]) into the
## committed planes: the claim pixels of its region and the modulation rows it rebuilt. Everything
## outside them is what a full build would produce again.
func patch_planes(patch: Dictionary) -> void:
	var area: Rect2i = patch["region"]
	var claims: Array = planes.get("claims", [])
	var parts: Array = patch["claims"]
	for i in mini(claims.size(), parts.size()):
		(claims[i] as Image).blit_rect(parts[i], Rect2i(Vector2i.ZERO, area.size), area.position)
	var mod: Dictionary = patch["modulation"]
	var rows: int = int(mod.get("rows", 0))
	var mods: Array = planes.get("modulation", [])
	var images: Array = mod.get("images", [])
	for i in mini(mods.size(), images.size()):
		var img = images[i]
		if img == null or rows <= 0:
			continue
		(mods[i] as Image).blit_rect(img, Rect2i(0, 0, img.get_width(), rows),
			Vector2i(int(mod.get("x0", 0)), int(mod["y0"])))
	planes["has_claims"] = patch["has_claims"]
	planes["units"] = patch["units"]
