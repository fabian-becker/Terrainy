# Terrainy Live

Terrain made of nodes, inside the Godot editor. The scene tree is the recipe: draw a hill, it becomes
a node; move it, and everything after it in the tree follows.

**A node acts only inside its parent, top to bottom.** That is the whole model.

| Where | What |
|---|---|
| `Terrain`: everywhere | `TerrainRaise`: lift the ground or dig into it |
| `TerrainArea`: an ellipse or a rectangle | `TerrainLevel`: bring it to one height, or along a route |
| `TerrainPath`: a strip along a route | `TerrainRoughen`: add relief, as much up as down |
| | `TerrainSmooth`: soften what is there so far |
| | `TerrainSurface`: cover it with a `TerrainMaterial` |

```
Terrain
├─ Granite        (Surface)     rock everywhere
├─ Grass          (Surface)     where it is flat enough
├─ West summit    (Area)
│  ├─ Raise                     a peak, 30 m
│  └─ Roughen                   ridges
└─ Pass road      (Path)
   ├─ Level                     follows the ground, bumps evened out
   └─ Surface                   gravel
```

Areas and paths can be put inside each other (the inner one is clipped to the outer one), and plain
`Node3D`s are folders. A hidden node, or an effect with *Enabled* off, does nothing. Surfaces lie on top
of each other in tree order and look at the finished ground, so start with one that covers everything.

## In the editor

The **Terrain** menu in the 3D toolbar creates a terrain, starts a draw tool and adds effects to the
selected area, path or terrain.

| | |
|---|---|
| **Shift+1** Hill | Drag from the middle outward. Shift+wheel changes the height; below zero it digs a hollow. |
| **Shift+2** Mountain | The same, with a peak and ridges. |
| **Shift+3** Pad | Drag from corner to corner: flat ground at the height of its middle. Shift+wheel raises or lowers it. |
| **Shift+4** Road | Click along the route. Double-click, right-click or Enter finishes, Backspace takes a point back, Shift+wheel changes the width. |
| **Shift+5** River | The same. The bed only ever goes down, from whichever end is higher. Ctrl+Shift+wheel changes the depth. |
| **Shift+6** Ridge | The same, for a mountain chain or a dam. Ctrl+Shift+wheel changes the height. |
| **Alt+1** to **Alt+5** | Adds a Raise, Level, Roughen, Smooth or Surface to the selected area, path or terrain. With an effect selected, it goes next to it. |
| **Esc** | Drops the shape in progress, then leaves the tool. |
| Style of a Roughen | Pick it by its picture in the Inspector. |
| Click on the ground | Selects the area or path that shapes it most there. Its outline shows before you click. |
| Drag on what is selected | Slides it across the ground; Esc puts it back. Anywhere else a drag is Godot's box selection. The arrows and rings in the middle stay Godot's: press **V** (Select) to hide them. |
| Handles | Size of an area (Shift keeps the proportions), width of a path, size of a terrain. On the inner line: softness. Standing up: height of its Raise, offset of its Level. |

Bend a path with Godot's own path tools: a `TerrainPath` is a `Path3D`.

The tools are recipes, not kinds of nodes: each makes an area or a path with the effects above in it, to
change as you like. A new shape goes where it makes sense in the tree: landforms first, then pads, then
roads and rivers. A river is the bed only; the water is up to you.

## How it works

Every edit turns the tree into a list of steps and runs the whole list on the GPU, once per frame.
There are no caches and no partial updates, so the ground on screen is always the result of the tree.
About 0.1 s after the last edit the heights are read back for collision and queries.

Saving the scene writes the finished ground next to it (`<scene>.<node>.res`). A game starts from that
file: nothing is computed, and collision is there from the first frame.

```gdscript
terrain.height_at(position)          # global height below or above a point
terrain.normal_at(position)
terrain.raycast(from, direction)     # Vector3.INF when it misses
await terrain.settled                # after changing nodes from code
```

## Needs

- **Editing** needs Forward+ or Mobile. Compatibility and headless show and collide with the saved ground.
- At most 4096 × 4096 cells and 256 materials per terrain. In metres that is 4096 with a Cell Size of 1 m,
  8192 with 2 m. A point of the ground takes one byte for each
  material in use; the textures take far more, about 50 MB for a material at 2048 px.

## Tests

```bash
# everything, in a window
godot --path . --rendering-method forward_plus --script res://addons/terrainy_live/tests/run_tests.gd
# only what has to work without a GPU
godot --headless --path . --script res://addons/terrainy_live/tests/run_tests.gd
```

The noise is [FastNoise Lite](https://github.com/Auburn/FastNoiseLite) (MIT, licence in
`shaders/fast_noise_lite.glslinc`).
