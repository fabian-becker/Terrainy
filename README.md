![Terrainy Logo](logo.png)

**Draw landforms in Godot and keep them editable.** Drag out a mountain and it becomes a node in the scene
tree. Trace a road across it, then move the mountain: the road follows. The whole terrain is computed on the
GPU on every edit, so what you drag is what you see.

![An alpine valley with a river, a lake and a road, made with Terrainy](demo.png)

> **Coming from 0.7 or earlier?** Terrainy 1.0 is a new node model, and scenes made with older versions do not open in it.
> Stay on [0.7.0](https://github.com/fabian-becker/Terrainy/releases/tag/0.7.0) for those, or delete `addons/terrainy`
> before you install 1.0 and build the terrain again.
> See [what is not there yet](#not-there-yet).

## See it work

**Move the hill, and the road follows.**

![Dragging a hill across an island in the Godot editor while the road stays on the ground](docs/media/move_hill_road_follows.gif)

**Every shape is a node.** Select it in the tree or click the ground, then drag it or pull its handles.

![A road selected in the Godot editor, with its points and its width on the ground](docs/media/editor_road.png)

**Pick the relief by its picture.** Six styles, and as many of them on top of each other as you like.

![The styles of a Roughen node as pictures in the Inspector](docs/media/editor_relief_styles.png)

The pictures use CC0 textures and a sky from [Poly Haven](https://polyhaven.com). They and the water are not part of
the plugin.

## Installation

1. Download `terrainy_<version>.zip` from the [latest release](https://github.com/fabian-becker/Terrainy/releases/latest) and extract
   it into your Godot project. It holds the plugin without the demo and the tests. From a checkout,
   `python tools/package_plugin.py` builds the same file as `dist/terrainy.zip`.
2. Enable **Terrainy** in *Project Settings → Plugins*.

It is developed and tested with Godot 4.8. Editing a terrain needs the Forward+ or Mobile renderer; games run
with any of them, because they start from the saved ground.

## Your first terrain

1. Open a 3D scene and choose **Terrain → Create Terrain** in the 3D toolbar.
2. Press **Shift+1** and drag on the ground: a hill rises under the mouse. **Shift+wheel** changes its height.
   The tool stays active, so drag out the next one. **Esc** puts it away.
3. Press **Shift+4** and click along a route for a road. **Double-click** finishes it.
4. Click the hill, then drag it. The road stays on the ground.
5. With the hill selected, press **Alt+3** for more relief or **Alt+5** to cover it with a material.
6. Save the scene. The finished ground is saved next to it, and the game starts from that.

Everything you draw is an area or a path with a few effects below it, to change as you like:

```
Terrain
├─ Hill     (TerrainArea)
│  ├─ Raise                  a dome, 20 m
│  └─ Roughen                some relief
└─ Road     (TerrainPath)
   ├─ Level                  follows the ground, bumps evened out
   └─ Surface                gravel
```

**A node acts only inside its parent, top to bottom.** That is the whole model. All nodes, tools, shortcuts and
handles are in the [manual](addons/terrainy/README.md).

## Juniper Pass

![Juniper Pass: a mountain trail above a river gorge on a small island](docs/juniper_pass.png)

Press **F5** in this checkout to walk and fly through the demo, or open
[juniper_pass.tscn](addons/terrainy/demo/juniper_pass.tscn) to edit it. Try to drag *West summit*, widen
*Pass road* or move *Pine island*. The lake is a mesh with its own shader and not part of the plugin.

## From code

```gdscript
var ground := terrain.height_at(player.global_position)
var up := terrain.normal_at(player.global_position)
var hit := terrain.raycast(from, direction)     # Vector3.INF when it misses

hill.position.x += 10.0                         # nodes can be changed at any time
await terrain.settled                           # until queries and collision have followed
```

## Not there yet

Earlier versions had these, Terrainy 1.0 does not: painting with a brush, holes, scattering, navigation meshes, distant chunks
loading on demand, heightmaps as input, presets, and baking to a scene without the plugin.

## Tests

```bash
# everything; needs a window and a GPU
godot --path . --rendering-method forward_plus --script res://addons/terrainy/tests/run_tests.gd
# what has to work without one, as in CI
godot --headless --path . --script res://addons/terrainy/tests/run_tests.gd
```

## License

MIT, see [LICENSE](LICENSE). Author: LuckyTeapot.
