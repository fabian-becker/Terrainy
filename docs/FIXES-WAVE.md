# FIXES-WAVE — what the ten fix cards closed, and what the gate measured

> Two copies, byte-identical: this file is the canonical one at
> `D:/Repos/Terrainy-audit/interactions/FIXES-WAVE.md`, and it is version-controlled as
> `docs/FIXES-WAVE.md` in the plugin repo — the audit tree is not a git repository, so nothing can be
> committed there.

Card **F11** (`t_685528e3`, the gate of the fix wave F1–F10). Repo `D:/Repos/Terrainy`, branch
`dev`. The gate verified; it changed **one** line of product-repo text (a skip label, `f0b680c`) and
nothing else. Every number below was produced by a command in §8, on this machine (Windows 10,
16 logical cores), Godot `4.7.2.stable.mono`.

Two trees are used throughout:

| tree | commit | what it is |
|---|---|---|
| `D:/Repos/Terrainy` | `f0b680c` (= `4d62a33` + the skip label) | after the wave |
| `D:/Repos/Terrainy-audit/wt-pre` | `7f6d5c9` | the register's own snapshot, pre-wave |

The probes live **outside** the repo in `D:/Repos/Terrainy-benchmarks` (which is symlinked into the
project as `res://benchmarks/`, so `--script` reaches them without writing into `addons/terrainy/`).

---

## 1. The register audit — 35 rows, 35 commits, script-checked

`audit_register.py` parses `00-GAP-REGISTER.md` (both the `###` sections IX01–IX17 and the two tables
IX18–IX35), pulls every `FIXED (<commit>)`, resolves the commit with `git rev-parse`, lists the files
it touches with `git show --name-only`, and compares that list with the `.gd`/`.glsl` paths the row
names.

**Result: 35 rows · 35 `FIXED` · 35 commits exist on `dev` · every row's commit touches at least one
file that row names (the 8 rows that also name a file the commit does not touch are explained
below) · 1 row (IX17) was `BROKEN` and is now `FIXED (2ecbc9b)`** — its fix landed before the wave,
in card X14. No row is `BROKEN`, `DEAD` or `GAP` any more.

| id | sev | fix commit | what changed |
|---|---|---|---|
| IX01 | S1 | `782e717` | the group's own un-applied factor travels on the weight map (`HMap.WEIGHT_SCALE_META`) and `control_maps` multiplies it in — the claim is the weight the height pass spent |
| IX02 | S1 | `8ecf200` | `_apply_group` blends children one at a time with their own weight and mode; the coverage is a presence mask, so a weight lands once instead of twice |
| IX03 | S1 | `cf78a81` | `ClipmapRenderer.upload(…, preview)` gives the preview its own slot and invalidates the committed one, so the commit always uploads the composed map |
| IX04 | S1 | `e061e6b` | `OwnerShapeMask.footprint_snapshot()` has a shape for every domain kind (region rect, corridor band, whole-terrain rect); null now means "no owner" and says so |
| IX05 | S1 | `9e23264` | the range pass remembers the value it last ran for and arms the bake on **any** grow, whatever the camera cell key says; `0` is a grow to infinity |
| IX06 | S2 | `8ecf200` | the group's rect is the union of everything its subtree writes, not only its direct children, so a GROUP-space grandchild is no longer clipped |
| IX07 | S2 | `da1e6fa` | TEXTURE paint follows the layer resource (uid + range check), not the palette index |
| IX08 | S2 | `da1e6fa` | `texture_array_size` is part of the compose signature, so a smaller cap re-plans the planes on the next rebuild |
| IX09 | S2 | `da1e6fa` | a bundle save re-reads the file, replaces only its own section and writes the rest back; a corrupt file aborts instead of being overwritten |
| IX10 | S2 | `da1e6fa` | the `.tpaint` record carries the footprint it was authored at, so a later grid change resamples instead of guessing |
| IX11 | S2 | `038cab0` | a debounced save that cannot write reports **once**, keeps a sticky `unsaved` flag and drops the due stamp (no retry loop) |
| IX12 | S2 | `038cab0` | an open stroke re-anchors when the canvas is resampled under it instead of committing the captured rect |
| IX13 | S2 | `4d62a33` | "Bake to Scene" bakes a real mesh in clipmap mode (hole mask cut, 1024-cell cap) instead of reporting success over nothing |
| IX14 | S2 | `5acf6b6` | one normalised height-range reading (`gen/eval/height_range.gd`) shared by author, clamp and snapshot, so the clamp pair cannot invert |
| IX15 | S2 | `e061e6b` | a chunk over the candidate ceiling says "nothing placed" and counts it, instead of claiming it clamped |
| IX16 | S2 | `e061e6b` | the generator seed is in the chunk refresh key, so a reseed refreshes scatter the heights cannot see |
| IX17 | S2 | `2ecbc9b` | (card X14, pre-wave) banded passes write per-band blocks joined once, instead of N threads racing one copy-on-write buffer |
| IX18 | S3 | `9e23264` | the nav in-flight cap is read once before the claim loop, so a cap of 6 claims 6 of 16 dirty tiles, not 3 |
| IX19 | S3 | `9e23264` | a same-class re-enqueue keeps its wait frame, so the starvation guard sees the wait and promotes the old unit |
| IX20 | S3 | `cf78a81` | a fitted-down mesh step is recorded once per (size, requested step) and warned about, naming the closest achievable step |
| IX21 | S3 | `bfa4037` | hiding a folder still mutes its subtree (kept, deliberately), but now names the container and every enabled node it drops and counts `plan_hidden_container` |
| IX22 | S3 | `bfa4037` | a composable node under a modifier or a hole is named with the parent kind that made it unreachable and counted `plan_unreachable_node` |
| IX23 | S3 | `bfa4037` | `TerrainFieldGroup` carries `mask` and `surface_contributions`; the mask multiplies the group's coverage, the contribution claims from the group's recorded weight |
| IX24 | S3 | `cf78a81` | `cast_shadows` reaches the clipmap node and its near tier, mirrored from the generator, instead of being hard-wired ON |
| IX25 | S3 | `bfa4037` | an enabled contribution with no `texture_layer` is named (slot, mode, strength) and counted, instead of being dropped silently |
| IX26 | S3 | `8ecf200` | `strength > 1` meeting a target mode keeps its clamp but records the effective `min(w, 1)` and warns once per compose |
| IX27 | S3 | `5acf6b6` | a negative `scale` axis keeps its sign through the snapshot lookup, so `(-1,1)` is the exact mirror of `(1,1)` |
| IX28 | S3 | `038cab0` | below 3 px of radius the stamp's falloff is the mean over the paint pixel's footprint (CPU stamper + shader twin), so the smallest brush is not a lottery |
| IX29 | S3 | `038cab0` | a resample prompt keeps the sizing of its **first** change, so Cancel restores the state before the dialog, not before the last change |
| IX30 | S3 | `8ecf200` | a group with nothing that can write a sample allocates no composite and no coverage (empty weight map), instead of a full-grid pair |
| IX31 | S4 | `4d62a33` | a collision budget that cannot bind on a coarse grid is recorded and warned about once, naming the preset, the budget and the soup |
| IX32 | S4 | `9e23264` | a thread count above 1 meeting a single-threaded pipeline is recorded as inert and warned about once; the property doc names the dependency |
| IX33 | S4 | `4d62a33` | `TerrainySurfaceContribution` is tracked through `contribution_changed` — one subscription path per resource, never both signals |
| IX34 | S4 | `bfa4037` | the group's setters validate like `domain_kind`: an out-of-enum `blend_mode` falls back to ADD, a negative/NaN `strength` to 1.0, each noted once |
| IX35 | S4 | `038cab0` | the paint dock exposes "Layer opacity" next to a renamed "Strength (per stamp)", so the control that halves the surface is visible |

### Where a row names a file its commit does not touch (8 rows, all explained)

| row | file named but untouched | why that is correct |
|---|---|---|
| IX03 | `benchmarks/probe_preview_sharpness.gd`, `probe_image_diff.gd` | probe scripts from the audit, outside the repo — not product files |
| IX09 | `plugin_terrainy.gd` | that is the *second* save site (two generators saved one after another); the merge in `save()` is what makes sequential saves safe, so the site needed no change |
| IX10 | `gen/paint/paint_stage.gd` | the consumer of the footprint; the defect was the record, which is `paint_bundle.gd` + `paint_controller.gd` |
| IX17 | `terrain_generator.gd`, `benchmarks/probe_cow_race.gd` (+ this gate's `probe_band_race.gd`) | the generator is named for the `min_height`/`max_height` defaults that reach the band pass, not as a fix site; the probes are audit scripts (X14's COW probe lives in `D:/Repos/Terrainy-benchmarks`, symlinked into the project) |
| IX20 | `lod_controller.gd` | `step_for()` duplicates the fit-down; the fix records/warns in `mesh_step()`. Both compute the same number, so nothing diverges — see §7, follow-up 2 |
| IX27 | `gen/eval/relief_source.gd` | **a path typo in this register**: the file is `gen/relief_source.gd`, which the commit does touch. Corrected in the register by this gate. `gpu_field_evaluator.gd` is the GPU path that excludes relief by design and was deliberately not touched |
| IX34 | `field_node.gd` | named as the *pattern* the group's setters now imitate (`domain_kind`'s validate-and-fall-back) |
| IX35 | `gen/paint/paint_stage.gd` | whose semantics (mask × opacity) the UI must expose — deliberately untouched, the row is UI-only |

---

## 2. The skip audit — 35 `t.skip` calls down to 13, and all of them UNTESTABLE

`audit_skips.py` extracts every `t.skip(` call from the eleven `addons/terrainy/tests/cases/test_interaction_*.gd`
files; `audit_exec_skips.py` reads the runner's own `skipped reasons:` block so that a *source*
occurrence is not confused with a skip that **executed**.

| | before the wave | after the wave |
|---|---|---|
| `t.skip(` **calls** in the eleven files | 35 | **13** |
| skip *reasons* printed by the runner, eleven files | 48 | **11** (11 tests) |
| skip reasons in the whole suite | 73 (71 tests) | 33 (32 tests) |
| of those, `KNOWN GAP:` about an open register row | 38 (the register's own count of skip-encoded rows) | **0** |

The 11 executed skips in the interaction files are, all with the manual check named in the text:

1. `test_interaction_holes::test_x7_02_…` — UNTESTABLE headless (rendered pixels); the windowed two-shot command is in the skip text.
2. `test_interaction_streaming::test_x9_08_…` — UNTESTABLE (editor move floor; `Engine.is_editor_hint()` cannot be set headless); the editor drag check is named.
3. `test_interaction_async::test_x11_10_…` — UNTESTABLE (no `RenderingDevice` headless); the renderer-build check is named.
4–10. `test_interaction_editor::test_x10_02 / x10_03 / x10_10 / x10_11 / x10_12 / x10_15 / x10_21` — the editor-only list (plugin/gizmo/undo/docks/dialog), each naming its manual check; x10_21 lists all eleven editor-only items in one place.
11. `test_interaction_async::test_x11_01_…` — **relabelled by this gate** (`f0b680c`): the product defect it exposed is IX17, fixed in `2ecbc9b`; what remains is the *runner's* attribution of a detached band's script error, which a case cannot observe from inside. It now reads `UNTESTABLE (harness attribution, not a product gap …)` and names the harness change that would decide it, instead of reading as an open `GAP`.

Two more `t.skip(` calls are **guards, not gaps**, and never fire in a green run (both were
confirmed absent from the executed list):

- `test_interaction_holes::test_x7_18_…` — `t.skip("KNOWN GAP: no skirt surface …")` sits *after*
  `t.check_eq(surfaces, 2)`, so it can only be reached once the case has already failed. It cannot
  hide anything.
- `test_interaction_paint::test_x4_11_…` — skips only if the fixture *does* resolve a bundle path, in
  which case the scene-less case is unreachable. It does not skip today: the case runs and passes.

Outside the eleven files the suite still carries 21 skipped tests (22 reason lines: 9 `KNOWN GAP`,
4 `UNTESTABLE`, 1 untagged `GAP`, 8 environment — 7 of them "no RenderingDevice"). All of them are the
pre-existing regression suite's own debt (`test_regression_editor_api`, `test_regression_modes`,
`test_regression_hierarchy`, …), none is a row of this register, and the wave did not touch them:
pre-wave 25 reason lines outside the interaction files, now 22.

---

## 3. The five S1s, re-measured independently, before vs after

Each probe is its own fixture — a second scene, a different size, a different profile — and was run
**unchanged** against both trees. The registered case is never used. Commands in §8.

### IX01 — the surface claim weight vs the weight the height pass used
`probe_s1_ix01.gd`: 80 cells over 160 m (2 m cells), `profile_height 8`, a 60 m hard-edged field with
one REPLACE contribution, and a group **nested twice** (0.5 over 0.4) — the delivered case never nests.
`claim` is read from the claim plane at the same sample as the height.

| fixture | before (7f6d5c9) | after (f0b680c) |
|---|---|---|
| solo (no group) | 8.0000 m / claim **1.0000** | 8.0000 m / claim **1.0000** |
| one group at 0.5 | 4.0000 m / claim **1.0000** | 4.0000 m / claim **0.4980** |
| groups 0.5 × 0.4 | 1.6000 m / claim **1.0000** | 1.6000 m / claim **0.2000** |
| field `strength 1.5` in a group at 0.5 | 6.0000 m / claim **1.0000** | 6.0000 m / claim **0.7490** |
| soft field in a group at 0.5, 20 m off centre | 0.4444 m / claim **0.3294** | 1.3333 m / claim **0.1647** |

After: `claim == height / profile` at every sample (0.4980 and 0.7490 are the R8 quantisation of 0.5
and 0.75). Before: the claim said "full coverage" wherever the group had reduced the surface by 2×,
5× or 4×. **Real, not test-shaped.**

### IX02 — a group blended a pre-weighted composite, so every child weight landed twice
`probe_s1_ix02.gd`: 128 cells over 128 m, `profile_height 9`, a 48 m field with a **three-point**
falloff curve (0 → 0, 0.5 → 0.55, 1 → 1) — a double weight changes the *shape*, not just the scale —
plus an AVERAGE group whose child count is varied.

| fixture | before | after |
|---|---|---|
| solo, x = 0 / 6 / 12 / 20 m | 9.0000 / 6.9750 / 4.9482 / 1.6500 | unchanged |
| the same field as the one child of an ADD group | 9.0000 / **5.4056 / 2.7206 / 0.3025** | **9.0000 / 6.9750 / 4.9482 / 1.6500** (bit-identical to solo) |
| that group at `strength 0.5` | 4.5000 / 2.7028 / 1.3603 / 0.1513 | 4.5000 / 3.4875 / 2.4741 / 0.8250 (= half of solo) |
| AVERAGE, 1 child vs 3 identical children | 4.5 vs **13.5** | **4.5 vs 4.5** |
| MAX 9 m child inside an ADD group over a 6 m base | 15.0 | 15.0 (the contract F1 chose — see §6) |

The `w²` shape is gone: grouping a field no longer changes its shape or volume, and AVERAGE no longer
scales with the child count. **Real.**

### IX03 — the coarse preview stamped the rebuild id the commit then reused
`probe_s1_ix03.gd`: 160 cells over 320 m (2 m cells), `preview_divisor 2`, `clipmap_resolution 160`,
`progressive_build = true`, `use_multithreading = true`, relief seed 977. The comparison is
model-free: the committed texture against the **same state uploaded again**, plus a stride across the
whole texture against `local_height_at()`.

| measurement | before | after |
|---|---|---|
| committed texture vs. re-uploading the same state | **25 236 of 25 921 texels differ**, worst **1.576 m** | **0 of 25 921** differ |
| committed texture vs. the composed surface (`local_height_at`) | worst **1.727 m** | worst **0.854 m** (the sampling floor of a 161-texel grid) |
| forcing a real upload on the pre-fix tree | worst drops to **0.854 m** | — |

That last line is the proof of the mechanism: on the old tree a forced upload fixes exactly what the
fix fixes, so the committed texture really was the upscaled preview. **Real.**

### IX04 — `placement_scope = LOCAL` under a corridor owner scattered over the whole terrain
`probe_s1_ix04.gd`: 128 cells over 128 m, a **diagonal** three-waypoint route, a 24 m corridor,
density 9. The observable is the distance from every instance to the route curve, not a band in z. A
REGION owner of the same width is the control.

| fixture | before | after |
|---|---|---|
| corridor owner (24 m wide), LOCAL | `scope_null = true`, **1 431 placed, 1 110 off band (78 %)**, 463 further than 40 m, worst **100.1 m** | `scope = Kind.PATH`, **321 placed, 0 off band**, worst **11.1 m** |
| REGION owner (control) | 237 placed, 0 off band | 237 placed, 0 off band |

The control is identical on both trees, so the probe isolates the corridor binding. **Real.**

### IX05 — growing `navigation_range` did not arm the bake
`probe_s1_ix05.gd`: 128 cells over 256 m (2 m cells), **two-chunk tiles = 128 m, 4 tiles**, a corner
camera, fully baked start, then ONE assignment `navigation_range = 5000` from an idle queue.

| step | before | after |
|---|---|---|
| fully baked start | 4/4 regions, 0 dirty | 4/4 regions, 0 dirty |
| after shrink to 10 m | 1/4 regions, 12 dirty, `nav_due 1664` | 1/4 regions, 12 dirty, `nav_due 1780` |
| idle before the grow | 1/4, 12 dirty, `nav_due 0` | 1/4, 12 dirty, `nav_due 0` |
| after ONE grow assignment | **`nav_due 0`** | **`nav_due 1811`** |
| after 40 pumped frames | **still 1/4, 12 dirty**, queue idle | **4/4, 0 dirty, 0 in flight, 1 frame** |

The old tree leaves a navigation hole where the old radius ended, permanently, until a commit or a
camera-cell change. **Real.**

---

## 4. The full suite, twice, sequentially

```
GODOT=/e/Godot/v4.7.2/Godot_v4.7.2-stable_mono_win64.exe
$GODOT --headless --path D:/Repos/Terrainy --script res://addons/terrainy/tests/run_tests.gd
```

| run | passed | failed | skipped | checks | script errors | result | exit | wall |
|---|---|---|---|---|---|---|---|---|
| 1 (final tree `f0b680c`) | **755** | **0** | **32** | **8 709** | **0** | **PASS** | 139 (teardown segfault) | 149 s |
| 2 (final tree `f0b680c`) | **755** | **0** | **32** | **8 709** | **0** | **PASS** | 139 (teardown segfault) | 149 s |
| pre-wave reference (card) | 714 | 0 | 71 | 8 362 | — | PASS | 139 | 98 s |
| pre-wave tree here (`7f6d5c9`) | 713 | **1** | 71 | 8 346 | 0 | **FAIL** | 139 | 123 s |

The two final runs are counter-identical; their `skipped reasons:` blocks differ in exactly one
number — the timing inside X11-01's skip text (`2 usec` / the task alive `33 ms` vs `3 usec` / `42 ms`).
That is the measured mechanism, not a state difference; the counters, the verdict and the counters
list are identical. Both runs executed the tree at `f0b680c`; the only commit after it is the
documentation commit that carries this file, which cannot reach the runner.

The pre-wave tree's single failure is **not** the band race: it is
`test_demo::test_demo_builds_and_covers_every_node` failing to load
`res://addons/terrainy/demo/terrainy_demo.tscn` in the throwaway worktree (the demo's resources are
untracked in the main checkout). It is an artefact of the worktree, and it means the pre-tree ran one
case *less* than the suite — so the 123 s above is, if anything, generous to the old tree.

IX17's own status: two clean full runs with **0 script errors in either log**, against the pre-wave
tree's 2-red-in-5 record (X12) and 1-in-16 (X13). My own 30-round threaded probe at 512 cells
(`benchmarks/probe_band_race.gd`) reproduced the race on **neither** tree — so the evidence for IX17
is X14's isolated COW probe (3–9 out-of-bounds in 4 of 5 runs on the old in-place shape, 0 on the
per-band shape) plus these clean runs, and the register now says so in those words.

---

## 5. The performance delta — how much work the wave added

`tests/perf/benchmark.gd --quick` runs headless here. Both trees were measured three times each in the
same session, minutes apart, same binary; the number is the **median of the per-run best-of-3**.

| scale | measurement | before | after | delta |
|---|---|---|---|---|
| 256 cells / 256 m | `force_rebuild + rebuild_now` | 157.3 ms | 163.8 ms | +6.5 ms (+4.1 %) |
| 256 cells / 256 m | one field edit + rebuild | 110.5 ms | 108.6 ms | −1.9 ms (−1.7 %) |
| 256 cells / 256 m | `paint_stamps` (24 m brush) | 79.2 ms | **122.0 ms** | **+42.8 ms (+54.0 %)** |
| 256 cells / 256 m | cached rebuild (nothing changed) | 2.1 ms | 1.8 ms | ≈0 |
| 512 cells / 512 m | `force_rebuild + rebuild_now` | 535.6 ms | 540.0 ms | +4.4 ms (+0.8 %) |
| 512 cells / 512 m | one field edit + rebuild | 141.1 ms | 140.8 ms | −0.3 ms (−0.2 %) |
| 512 cells / 512 m | `paint_stamps` (24 m brush) | 29.2 ms | **37.4 ms** | **+8.2 ms (+28.1 %)** |
| 512 cells / 512 m | cached rebuild | 2.1 ms | 2.0 ms | ≈0 |

**Read this table with the machine's spread in mind.** A single pre-wave run on this box measured the
256-cell full rebuild at 497.6 ms and the 512-cell one at 641.5 ms (3.2× and 1.2× its median) — an
externally loaded moment. With three runs on both sides the full rebuild and the one-field edit are
inside that noise: the wave's added plan/blend work **does not show up in a whole-grid rebuild** here
(±4 % at 256 cells, ±1 % at 512). The one delta that survives every run is the **paint stroke**, and it
is consistent: +54 % at 256 cells and +28 % at 512.

**Where the paint delta comes from** (`benchmarks/probe_paint_split.gd`, same fixture, 7 strokes,
median): a 0.6 m brush touches almost no pixels, so it measures the fixed per-stroke cost, and the
24 m brush adds the rect work on top.

| scale | fixed per-stroke cost | rect work (stamp + local recompose) |
|---|---|---|
| 256 cells | 0.5 → 1.6 ms | **83.7 → 124.9 ms (+49 %)** |
| 512 cells | 1.3 → 1.5 ms | **26.8 → 37.4 ms (+40 %)** |

So the controller/layer bookkeeping the wave added is ~1 ms per stroke; **the whole regression is in
the stroke-rect recompose** — the same per-rebuild work F1 (group blend per child), F2 (claim weight)
and F6/F8 (plan work) added. A *rect* recompose pays it proportionally harder than a whole rebuild
does, which is exactly why the full-rebuild columns moved by ~1–4 % and this one by 28–54 %: the
per-unit plan and per-child blend cost is per-compose overhead, not per-sample work.

`tests/perf/benchmark_frame_budget.gd` also runs headless, and the frame contract is **not** breached:

| | before | after |
|---|---|---|
| 512 cells, 16 chunks | 30 frames, 494.8 ms wall | 36 frames, 594.4 ms wall |
| per-frame step: best / median / mean | 0.02 / 0.03 / 0.36 ms | 0.03 / 0.04 / 0.30 ms |
| **worst frame** | **9.43 ms** | **9.14 ms** |
| frames over the 8 ms budget | 1 of 30 (3.3 %) | 1 of 36 (2.8 %) |

Full-suite wall clock, same machine, same binary, back to back: **123 s (pre-wave) → 149 / 149 s
(final)**; the first pair measured before the skip relabel came in at 165 / 169 s, so the honest range
is **+21 % … +37 %**. Part of that is not slowdown at all: the after-tree runs **41 more tests and 39
more un-skipped labels** (755 vs 713 passed). The card's 98 s pre-wave figure is from a different day
and is not reproducible here — the pre-wave tree takes 123 s on this box now — so it is the 123 s that
the delta is against.

---

## 6. What this wave deliberately did NOT do

Four design decisions were taken knowingly, and a reader should be able to disagree with them
without having to rediscover them:

- **IX21 — keep the drop, add the warning.** Hiding an organisational `Node3D` still mutes its whole
  subtree. Making `visible = false` a no-op would invent an editor-only channel the engine does not
  have (an invisible node is not drawn, and a folder has no other mute). The fix names the hidden
  container and every enabled composable node inside it, records it in `CompositionPlan.notes` and
  counts `plan_hidden_container`.
- **IX26 — clamp plus warning.** `strength > 1` under MAX/MIN/AVERAGE/REPLACE keeps its clamp: a
  target mode cannot express an overshoot, and inventing one would make four of five modes mean
  something they never meant. What changed is honesty — the recorded weight is the effective
  `min(w, 1)` the height pass used, and the mismatch warns once per compose. ADD still spends 2.0.
- **IX22 — warn instead of compose.** A composable node under a modifier or a hole is still *not*
  composed (a modifier has no children by design; that is a separate feature, not a defect in this
  row). The silence is what was fixed: the node is named with the parent kind that made it
  unreachable and counted `plan_unreachable_node`.
- **IX13 — the branch taken.** "Bake to Scene" now bakes a **real mesh** in clipmap mode
  (`BakeExporter.export_terrain(..., surface)`) rather than returning `ERR_UNAVAILABLE` with a
  message. Two things travel with that: the hole mask is cut (a surface from heights alone refills
  holes) and the bake is capped at 1024 cells (the demo's 4096 cells would be 16.7 M vertices, ~1 GB,
  on the main thread).

Also **not** done, and worth knowing:

- IX20's duplicate — `LodController.step_for()` still fits the step down silently. It computes the
  same number as `mesh_step()` (which now records and warns), so nothing diverges; collapsing the
  duplicate is a refactor, not a fix (§7, follow-up 2).
- A bake still has **no terrain LOD**: one uniform grid, coarser than the clipmap at 4096 cells.
- The X11-01 harness **attribution** is still per-case (the runner bills a detached band's script
  error to whichever case is current). The case now says so as UNTESTABLE with the fix direction
  named, instead of carrying it as an open GAP.
- No **windowed/editor** run was made by this gate. The rendered-pixel question (x7_02), the editor
  move floor (x9_08) and the ten editor-only items (x10_21) remain UNTESTABLE headless, with their
  manual checks in the skip text and in `interactions/editor.md`; a gate that ran an editor to look
  at pixels would be a different card.
- `addons/terrainy/demo/**` was not touched (the dirty `.tscn`/`.tpaint` and untracked `textures/`
  in `git status` are the user's own), and nothing was pushed.

---

## 7. Honest judgement — which fixes could be satisfying the test rather than the bug

The five S1s are the ones a wrong answer would have been expensive, and all five moved on an
**independent** fixture, in the direction the register predicted, by a large margin (§3). Nothing was
reopened. What I would still keep an eye on:

1. **The "warn/record instead of behave" family — IX21, IX22, IX25, IX31, IX32, IX20.** Their tests
   assert a *message* or a *diagnostic record*, and that record is produced by code that exists only
   for the test to read. The behaviour they describe is deliberately unchanged, so the test cannot
   distinguish "the warning is right" from "the warning exists". That is the shape most likely to
   rot: if a later refactor stops reaching that site, the record silently goes to 0 and the test goes
   red — but if the *cause* moves (a different path drops the node), the record stays 0 and the test
   is green while the silence is back. The mitigation is that each of them names the offending node
   in the text, which a human can check; I did not re-measure any of them on a second fixture.
2. **IX20's duplicate `step_for()`** is the clearest residual: the row's silence is fixed in
   `mesh_step()`, and `step_for()` still fits a step down without a word. They agree numerically
   today, so I did not reopen the row — but the duplication is exactly the kind of thing that drifts.
3. **IX23's group contribution** is the largest new feature in the wave (a group now carries `mask`
   and `surface_contributions`). It is asserted through the same `_resolve_contributions` a field
   uses, which is the right seam, and its numbers (10 m / claim 1.0 → 5 m / claim 0.5) are the F1/F2
   source rather than a re-derivation — so I believe it. It is, however, the one row whose test could
   pass while a *second* consumer (a group contribution under a nested group) misbehaves; nobody
   measured that shape.
4. **The paint-stroke regression (+28…+54 %)** is the one number in this report I would act on next:
   it is real, consistent across runs and in both fixtures, and it is the local recompose paying the
   wave's new per-compose work on a rect-sized grid. It is not a correctness defect, so this gate did
   not fix it, but it is a ~43 ms stall on the most interactive path in the addon at 256 cells.
5. **IX17's evidence is indirect.** My 30-round threaded probe did not reproduce the race on either
   tree, so the claim "fixed" rests on X14's isolated COW probe and on two clean full runs where the
   old tree used to go red ~20 % of the time. Two clean runs do not *prove* the absence of a 1-in-8
   event; they are consistent with it being gone, and the mechanism X14 removed (N threads entering
   one array's copy-on-write path) is gone by construction.

---

## 8. Reproduction commands, verbatim

```bash
GODOT=/e/Godot/v4.7.2/Godot_v4.7.2-stable_mono_win64.exe
AFTER=D:/Repos/Terrainy                       # f0b680c
BEFORE=D:/Repos/Terrainy-audit/wt-pre        # 7f6d5c9   (git worktree add, then --import once)
BENCH=D:/Repos/Terrainy-benchmarks           # outside the repo; symlinked as res://benchmarks/

# the register audit (script, not by eye)
python D:/Hermes/cache/scratch/audit_register2.py
python D:/Hermes/cache/scratch/audit_skips.py          # source occurrences
python D:/Hermes/cache/scratch/audit_exec_skips.py D:/Hermes/cache/scratch/final1.log

# the five S1 probes - identical file, both trees
for p in ix01 ix02 ix03 ix04 ix05; do
  $GODOT --headless --path $BEFORE --script $BENCH/probe_s1_$p.gd
  $GODOT --headless --path $AFTER  --script $BENCH/probe_s1_$p.gd
done

# the full suite, twice, sequentially
$GODOT --headless --path $AFTER --script res://addons/terrainy/tests/run_tests.gd
$GODOT --headless --path $AFTER --script res://addons/terrainy/tests/run_tests.gd

# perf
$GODOT --headless --path $AFTER --script res://tests/perf/benchmark.gd -- --quick
$GODOT --headless --path $AFTER --script res://tests/perf/benchmark_frame_budget.gd
$GODOT --headless --path $AFTER --script $BENCH/probe_paint_split.gd
$GODOT --headless --path $AFTER --script $BENCH/probe_band_race.gd
```

Exit code 139 on the suite is the documented headless teardown segfault; the `result:` line is the
verdict. `--headless` was used only for measurements that do not ask what the screen shows; the
rendered-pixel and editor questions are UNTESTABLE here and say so.
