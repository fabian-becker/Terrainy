![Terrainy Logo](logo.png)

**Draw landforms in Godot and keep them editable.** Drag out a mountain, trace a road
across it, then move the mountain or reroute the road without sculpting the level again.
Keep the editable scene or bake a standalone scene with meshes and collision.

![Juniper Pass: a winding mountain trail and meltwater river above a small wooded island](docs/terrainy2/juniper_pass.png)

> **Next:** [Terrainy Live](addons/terrainy_live/README.md) is being built beside it in `addons/terrainy_live`: a
> smaller node model that runs on the GPU on every edit. **F5** opens its version of Juniper Pass.

> This README describes **Terrainy 2** (`addons/terrainy`, 2.0.0-dev). Terrainy 0.x scenes do not
> load in 2.0; see [migrating from 0.x](docs/terrainy2/coexistence.md).

## Installation

1. From a checkout, run `python tools/package_plugin.py` and extract `dist/terrainy.zip` into
   your Godot project root. This packages the plugin and presets without the demo or tests.
   For a manual install, copy `addons/terrainy` and omit its `demo/` and `tests/` folders.
2. Enable **Terrainy** in *Project Settings → Plugins*.

The development project and CI use Godot 4.8; earlier versions are not covered by CI.

## Explore Juniper Pass

Open [demo.tscn](addons/terrainy/demo/demo.tscn) in this checkout and press **F6**. Use **1 / 2 / 3** for the island overview,
pass road and river gorge. Drag with the left mouse button to orbit, scroll to zoom, and
press **H** to toggle the controls hint.

Open [demo.tscn](addons/terrainy/demo/demo.tscn) to edit the 320 m landscape.
Try widening **Pass road**, moving **Pine island**, or reshaping **West summit**. All six
landforms are ordinary editable fields. The lake is a separate demo mesh and shader, not a
water system required by the plugin.

The seven [Juniper Pass materials](addons/terrainy/demo/juniper/) each include their
Textura source (`material.tex`) and seamless 512 × 512 albedo, normal and roughness maps.
The trail material belongs to **Pass road**, so the texture follows edits to its route.

## Your first terrain in five minutes

1. Open a 3D scene and choose **Terrainy → Create Terrain** in the 3D toolbar.
   This adds a flat 256 m × 256 m terrain with 1 m cells. **Create Terrain with Base** starts it
   on *Gentle*, *Rolling* or *Rocky* ground or on a *Heightmap…* instead: one more node, **Base**,
   that covers the whole terrain. It is selected, so its **Noise stack** is in the Inspector.
2. Choose **Draw… → Hill** (or press **Shift+1**). Drag from the centre outwards: the hill
   rises under the pointer as real terrain. Hold **Shift** and scroll to adjust the height.
   Release to place it, then drag out the next one; the tool stays active.
3. Press **Shift+4** for **Road**. Click points on the ground, use **Shift+wheel** to adjust the
   width, then **double-click** or **right-click** to finish. Right-click again to put the tool away.
4. Point at a landform and drag it to move it. **Shift+wheel** changes its height,
   **Ctrl+wheel** its size. Click it to select it and reshape it with its handles.
   Save this scene to keep editing. **Bake to Scene** writes a separate static copy for use
   without Terrainy.

### Draw in the viewport

Select the generator or any of its children to show **Draw…**, **Bake to Scene** and **More…**.
If something else is selected, the **Terrainy** menu lists the terrains in your scene.
Each placement adds an editable node under the generator. **Undo** removes the finished
feature in one step.

A tool stays active after each placement, so several hills or roads need one trip to the
menu. **Shift+1 … Shift+6** pick Hill, Mountain, Island, Road, River and Canyon; the key of
the active tool puts it away. **Esc** or a **right-click** drops the shape in progress, and
with nothing in progress leaves the tool. A right-drag is still the editor's free look.

**Draw…** is one list, sorted by what a tool is for: **Landform** (Hill, Mountain, Island),
**Path** (Road, River, Canyon), **Sculpt** (Smooth, Roughen, Flatten) and **Cut/Place** (Hole, Scatter). Hover an item for a one-line description.

A landform or path is real terrain while you draw it, not an outline: a landform is
composed while you drag, a route from its second point on. The other tools show their
outline. Nothing enters the scene or the undo history until you finish.

A new node goes into its place in the stack, not to the end of it, so the order of drawing does
not change the result: above the Base (if the terrain has one) come the landforms, then the
Sculpt modifiers, then paths, then Flatten pads, then holes and scatter. A hill drawn after a
road leaves the road alone, a Smooth does not blur it, and a pad stays flat when a road is drawn
across it later. The hint line says so (*placed below Road*). This only decides where a new node
starts: nodes already in the scene never move,
and the scene tree stays the order of composition, so drag a node in the Scene dock to change it.

- **Hill, Mountain, Island:** drag a footprint, then release. Once placed, pull the peak,
  resize the footprint or drag the inner edge to adjust falloff.
- **Road, River, Canyon:** click to extend a path. **Backspace** removes the last point;
  **double-click**, **right-click**, **Enter** or **Finish** commits it. Drag either edge at the midpoint to resize the whole
  route. Roads and rivers follow the clicked elevations: lift the raised pins in an angled
  view to change grade. Pull the canyon's middle handle down to deepen the cut. Select the
  **Route** child to edit bends. These tools shape the ground, not asphalt or water meshes.

### Grab a landform

With no tool active, the terrain itself is the handle. You do not need the scene tree:

- **Point** at a landform to outline it. Where footprints overlap, the smaller one wins, so
  a road across a mountain or a hill on its flank can be picked.
- **Click** selects it. **Drag** slides it across the terrain; **Esc** during the drag puts it back.
- **Shift+wheel** changes its height (a river's depth, a road's width), **Ctrl+wheel** its size.

The same works for what you draw on top of landforms: a **Flatten** pad, a **Smooth**, **Roughen**,
**Terrace**, **Clamp** or **Remap** area, a **Hole** and a **Scatter** patch (one that has a single region mask
that follows its node). **Ctrl+wheel** sizes the area. **Shift+wheel** changes the one number that
says how much the node does:

| Node | Shift+wheel |
| --- | --- |
| Flatten | the height it flattens to, 0.25 m per notch |
| Smooth | strength (the blur radius stays in the Inspector) |
| Roughen | roughness: the amount of every noise layer, 6 % per notch |
| Terrace | step height |
| Clamp | the ceiling, or the floor when *Use Max* is off |
| Remap | relief: the output range grows or shrinks around its middle |
| Hole, Scatter | nothing: the wheel stays the editor's |

A pad lies on a hill, so both are under the pointer. A click always selects the smaller one, the
pad. A drag or the wheel also goes to the smaller one, except that a modifier, hole or scatter
patch never takes them from the node you have selected: select the hill and you can drag it from
anywhere inside its outline, even under a Smooth that covers nearly all of it. The outline shows
what a drag would move, and the hint line says so when a click would select something else.

Each gesture is one undo step. No keys are taken: **R**, **Del** and **Ctrl+D** stay Godot's.
The editor's transform gizmo and Terrainy's handles keep priority: a press on either works as
before. Grabbing pauses while a draw tool or the paint brush is active, and while you edit a
**Route** path point by point.

### Edit a route on the terrain

Select a **Road**, **River** or any other corridor (the field, not its **Route** child). Every
route point has a handle on the route itself, next to the raised grade pin:

- **Drag a point** and it slides along the terrain. The terrain is the ground *below* the road,
  not the cut the road makes, so a point does not sink into its own road.
- **Ctrl+click** on the route adds a point there; **Ctrl+Shift+click** on a point removes it. A
  route keeps at least two points.
- The grade pin still moves a point straight up and down. For bends and tilt, select the
  **Route** child: Godot's own path editor works as before.

A road or a river holds the heights it was laid with. When the terrain under it moves later (a
hill is dragged below it, the base noise changes), the route stays where it was and becomes a
cutting or an embankment. Terrainy tells you: the node gets a scene-tree warning and its outline
turns orange. Nothing is moved for you. Right-click the node:

- **Drape Route on Terrain** (also a button in the Inspector) lays every point on the ground as it
  is now. Grades you set by hand are given up for the ground's.
- **Keep Route as Laid** accepts the route where it is and clears the warning.

Only moving ground counts. A river you graded deep into a hillside, a point you moved, or a road
you slid somewhere else is your decision and is never flagged.

A terrain without texture layers is shown as plain clay, darker on steep ground, so shapes
read before you have set up any materials.

### Edit a landform

Select a newly drawn feature or an inserted built-in preset. Its Inspector shows controls
for that landform: a hill has **Height** and **Radius**, a river has **Width** and **Depth**,
and a road has **Grade offset** and **Shoulder**. Softness and shoulder percentages measure
how far the edge blends towards the centre. **Surface** takes a Terrainy texture layer.

**Noise stack** is what makes the shape interesting. Every field has one, and each layer in
it is a noise you can swap and tune:

- **Style** picks the backing noise: Rolling, Ridged, Banded, Lumpy, Cracked or Plateaus.
- **Amount** is how far the layer moves the surface, **Size** the distance between features.
- **Detail** folds in finer copies of the pattern, **Warp** bends it so it looks less regular.
- **Seed** and the dice button give a different pattern with the same character.
- **Adds / Scales** chooses whether the layer offsets the surface or exaggerates what is
  above it in the stack.

**Add noise** appends a layer. Each new one starts finer and weaker than the finest layer
already there, so a broad Rolling base plus a Ridged layer plus a small Cracked one reads as
form, structure and detail. Layers apply top to bottom; reorder them with the arrows, untick
one to mute it, and use **More…** for the full noise resource, stretch, rotation and
**Save as preset…**.

Switch on **Advanced** to edit the underlying field, curves, masks and layered effects.
Both views edit the same data as the viewport handles. Custom curves without a
simple equivalent stay in Advanced. Generic fields and older scenes keep the full Inspector;
renaming a node never changes its type.

### Sculpt, cut and place

These are in the **Draw…** menu too. Drag an area; adjust it with its handles once placed.

- **Hole / Scatter:** resize the cut or placement area. Replace the scatter placeholder mesh in the Inspector.
- **Flatten:** a level rectangle (a pad for a building, say) at the height you start on. **Drag** from its centre:
  the pad's length follows the drag, so drag along a road to line the pad up with it. **Ctrl**
  holds the direction to 15° steps, **Shift+wheel** changes the width. A plain **click** places a
  12 × 8 m pad facing north, or a copy of the last pad you dragged: handy for a row of houses.
  The outline shows the whole footprint and, inside it, the part that ends up level; the strip
  between them is the embankment down to the ground. Pads
  are stacked above the paths, so they stay flat.
  Its Inspector shows **Height**, **Width**, **Length** and **Edge softness** (the embankment,
  as a percentage of the way to the centre); a round Flatten shows **Radius** instead. Turn a
  placed pad with the editor's rotate gizmo. **Advanced** shows the target mode, shape and curve.
- **Roughen:** drag a patch: rocky relief is added to whatever is below it, fading out toward the
  edge. It is a `TerrainNoiseModifier` with a region mask. Its Inspector shows the same **Noise
  stack** as a landform (amount in metres, feature size, style, seed, relief presets); the
  noise moves and turns with the node. **Strength** (0 to 1) fades the whole effect.
- **Smooth:** drag a patch, then adjust the blur radius with the extra handle.

**Terrace**, **Clamp**, **Remap** and placed **heightmaps** are nodes without a Draw tool: add them with
Godot's **Add Child Node** dialog. Give a modifier a region mask to limit it to a patch; it then has the
same viewport handles.

### Optional tools

**More…** opens the **Paint and brush** dock; choose it again to close the dock. The menu also has
**Rebuild Terrain**, **Add Group**, the plain Region and Corridor fields under **Advanced**, and your
own presets.

- **Materials and paint:** add `texture_layers` on the generator for height/slope blending.
  Pick a brush operation in the paint dock for manual edits. Save the scene to write
  `res://<scene>_terrainy.tpaint` next to it.

### Presets

A preset is a file you start from. Using one always gives you a copy, so editing it never changes
the preset, and changing a preset never changes terrains that already use it.

**Field presets.** Hill, Mountain, Island, Road, River and Canyon are the built-in ones: the Draw
tools place them. To make your own, right-click a field, group or modifier in the scene tree and choose
**Save as Terrainy Preset…**. It and its children are saved to
`res://terrainy_presets/fields/<name>.tscn` and listed under **More… → Project presets**, which adds a
copy as one undo step. Delete the file to remove a preset. Configurations saved with an older version in
`res://terrainy_configs/` are listed too.

**Relief presets.** A field's **Add noise** menu lists ready-made layers below the styles:
- **Gentle**: soft rolling ground.
- **Rocky**: a ridged network that fades toward the field's edge.
- **Dunes**: long crests along the field's local X; rotate the field to turn them.

Each pick adds a copy, which you can then edit freely. To make your own, click **More…** on a layer,
then **Save as preset…** and give it a name. It is written to `res://terrainy_presets/relief/<name>.tres`,
so it lands in your project and in version control, and it appears in the menu for every field.
From code: `TerrainReliefSource.from_preset("rocky")`.

## How composition works

**The scene tree is the composition.** Siblings blend top to bottom, and plain `Node3D`s are
transparent folders. Every node's **`space`** decides what it acts on:

| `space` | Acts on | Typical use |
|---|---|---|
| **Local** | its parent field's own map, before that field blends in | a terrace that strata only *this* mountain |
| **Group** | the composite of the nearest `TerrainFieldGroup`, or the whole terrain at the root | a smooth over everything composed so far |
| **Global** | the finished terrain, after everything else, in scene order | "nothing goes below sea level" |

New modifiers start **Local** under a field or heightmap, also when added from Godot’s
Add Node dialog. Under a group or the generator they start **Group**. Moving a modifier
later keeps its scope. Change **Space** in the Inspector to target a different map.

**Scene-tree warnings** flag setups that silently do nothing:
- a corridor without a `Path3D`;
- a node outside any generator, or under a modifier;
- a scatter node without a mesh;
- a mask pointing at a missing path or paint layer;
- an Independent group, and similar.

If the terrain does not react, look for the ⚠ icon first.

## Nodes

| Node | Role |
|---|---|
| `TerrainGenerator` | The terrain root: size, cell size, chunks, collision, navigation, material, paint |
| `TerrainFieldNode` | The height contributor. Domain (Region / Corridor / Global) × profile × relief × blend |
| `TerrainHeightmapNode` | An external heightmap (EXR, 16-bit PNG, texture) as a base or blend layer |
| `TerrainFieldGroup` | Composes its children into one unit that blends in as a whole |
| `TerrainSmoothModifier`, `TerrainNoiseModifier`, `TerrainTerraceModifier`, `TerrainClampModifier`, `TerrainRemapModifier`, `TerrainFlattenModifier` | Modifiers, applied in scene order |
| `TerrainHoleNode` | Cuts mesh and collision (cave mouths), optionally navigation |
| `TerrainScatterNode` | Mask-driven instance placement, one `MultiMeshInstance3D` per chunk |
| `TerrainPaintLayer` | One layer of the paint stack: height delta / absolute / smooth / texture / mask |

Masks (`TerrainMaskRegion`, `…Texture`, `…Path`, `…Slope`, `…Elevation`, `…Paint`) are resources
you assign to a field's, modifier's, paint layer's or scatter node's `mask`.

## Settings you will actually touch

| Setting | What it does |
|---|---|
| `terrain_size` | metres per side |
| `cell_size` | metres per height sample, the quality knob (`terrain_resolution` follows from it; 4096 cells max) |
| *Advanced*: `chunk_size` | cells per chunk, the unit that gets rebuilt |
| `texture_layers` | the auto material's layers |
| `collision_quality` | Exact / Balanced / Fast for chunks with holes |
| `navigation_enabled` + `navigation_mesh_template` | baked navigation per chunk |
| `quality` | Low / Balanced / High: how early distant chunks get coarser, and the texture size limit |
| *Advanced*: `view_distance`, `collision_range`, `navigation_range` | streaming for large worlds |

The Inspector shows about a dozen settings. **Show Advanced** adds the rest; one that is not at its
default stays visible without it. Threads, frame budgets, LOD tuning and debug output are script-only
properties of the generator with working defaults and are not saved with the scene; see [performance](docs/terrainy2/README.md#pipeline--performance-contract).

## Using the terrain from gameplay code

```gdscript
var terrain := TerrainyAPI.find_terrain_at(player.global_position)
await TerrainyAPI.wait_for_settle(terrain)
var ground := TerrainyAPI.get_height_at(terrain, player.global_position)
var in_hole := TerrainyAPI.get_hole_at(terrain, player.global_position)
if not terrain.is_ready():
	await terrain.terrain_ready   # collision is in place, safe to drop bodies in
```

Change node properties from code and the terrain rebuilds; `rebuild_now()` builds synchronously.
*Bake to Scene* (toolbar) or `bake_to_scene(path)` writes static meshes, collision and navigation
with no Terrainy dependency. Full reference: [api.md](docs/terrainy2/api.md).

## Documentation

- [Terrainy 2 overview](docs/terrainy2/README.md): field model, spaces, pipeline, LOD, streaming
- [Recipes](docs/terrainy2/recipes.md): the settings behind mountains, canyons, rivers, roads, islands…
- [Paint layers](docs/terrainy2/paint.md): brush ops, layer kinds, persistence
- [TerrainyAPI](docs/terrainy2/api.md): queries, readiness, water interop, custom materials
- [Migrating from 0.x](docs/terrainy2/coexistence.md)
- [Design document](docs/terrainy2-design.md) and [CHANGELOG](CHANGELOG.md)

## Known limitations

- Texture projection is top-down (planar): textures stretch on near-vertical cliffs.
- Terrain is composed on the CPU; only brush strokes use the GPU.
- One generator covers up to 4096 × 4096 height samples, but uploading that many chunk meshes stalls
  the frame for seconds. Stay near 2048 (raise `cell_size` for larger worlds) or set `view_distance`.
- No water rendering: use your own water and `TerrainyAPI.get_height_at()`.

## Tests

A dependency-free headless suite (also run in CI):

```bash
godot --headless --path . --script res://addons/terrainy/tests/run_tests.gd
# optional: -- --verbose | -- --filter=modifier
```

GPU parity cases skip without a `RenderingDevice`; see
[addons/terrainy/tests/README.md](addons/terrainy/tests/README.md).

## License

MIT, see [LICENSE](LICENSE). Author: LuckyTeapot.
