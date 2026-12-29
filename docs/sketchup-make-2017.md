# SketchUp Make 2017 compatibility

SketchUp Make 2017 is the last free desktop release of SketchUp, and it remains widely used by hobbyists who won't pay for a subscription. This fork targets it explicitly.

**Status: verified against a real SketchUp Make 2017 install** (`Sketchup.version` → `17.2.2555`, Windows). The findings below are observed behaviour from that machine, not inference. Where something is still unconfirmed, it says so.

Ruby 2.2 compatibility is additionally enforced on every release by `scripts/check_ruby22_compat.py`, which fails the build if post-2.2 syntax appears in the extension. It's a heuristic scanner, not a Ruby 2.2 parser — no Ruby 2.2 build exists for modern CI images — so it catches the constructs people actually reach for, not every conceivable incompatibility.

## What Make 2017 constrains

| Constraint | Detail |
|---|---|
| Ruby version | 2.2.4 (SketchUp 2016 and earlier were 2.0.0; 2021+ moved to 2.7) |
| Extension loading | The Extension Manager has a loading policy that can restrict unsigned extensions |
| Platform | Windows and macOS only — no Linux build, so CI cannot run a real integration test |

## Confirmed working

| Behaviour | Evidence |
|---|---|
| Installs unsigned via Extension Manager | No loading-policy change needed on the test machine |
| Loads and registers its menu | `Extensions > MCP Server > Start Server` |
| TCP listener starts | `Server created on port 9876` |
| MCP client connects | `Client connected`, `ping` round-trips |
| `eval_ruby` | `Sketchup.version` returned `"17.2.2555"` |
| `create_component` | Cube created, entity id returned |
| `get_selection` | Returned an empty selection without error |
| `export` → `obj` | Succeeded under the Pro trial only — after it, it hangs; see below |

## Corrections to earlier assumptions

Two claims previously stated here, based on reading the source rather than running it, turned out to be wrong. Recorded because they shaped the code.

### `Sketchup.is_pro?` returns **true** on Make 2017 — probably a trial

This was assumed `false` on Make: the obvious reading of the name, and what the Pro/Make exporter split implies. On the test machine it returns `true`.

**The likely explanation is the 30-day Pro trial.** SketchUp Make 2017 includes a Pro trial on a fresh install, so a newly-installed copy is effectively Pro for its first month. The test machine was installed on 2026-07-25, putting trial expiry around 2026-08-24.

Either way, `Sketchup.is_pro?` does **not** distinguish Make from Pro — it reports the *current entitlement*, not the edition. That is what matters for Pro-only features, though: they work exactly while it is true. `solid_op` and OBJ export both gate on it.

### OBJ export works on Make 2017 only during the Pro trial

The widely-repeated claim is that OBJ is a Pro-only exporter absent from Make. On the test machine, `export` with `format: "obj"` completed and wrote a real 1720-byte file plus a `.mtl` sidecar. COLLADA (11053 bytes) and PNG (13643 bytes) likewise.

**This was almost certainly observed under an active Pro trial**, and the two facts are consistent: `is_pro?` was `true` at the time. So it does not establish that Make ships the OBJ exporter — only that this install had it while entitled to Pro.

After the trial it does not fail cleanly. Re-tested in December 2026 on the same install, `model.export` for OBJ on an untitled model **never returned**: no file, no dialog, flat CPU. Every later request queued behind it, and Stop/Start Server did not recover it, since the stuck call is still on the stack. Only quitting SketchUp did.

So `export_scene` refuses `obj` unless `is_pro?` is true, before calling the exporter, and points to `dae`. COLLADA exported fine in the same session.

No API can cancel a native call that is already running, and `eval_ruby` can still reach one. While a call is stuck, a request on a new connection is refused with error `-32003`, which names the stuck tool and how long it has run, instead of going unanswered. The client reconnects after a read timeout, so its next call gets that refusal. The Ruby Console logs once when the call passes its time limit. Stop/Start Server keeps answering the same way. Quitting SketchUp is still the only way to end the call itself.

### A modal dialog blocks the server, and from a timer it never stops

A dialog is the commonest stuck call, and it needs a person at SketchUp. On 17.2.2555, `Sketchup.file_new` straight after `model.save` returned true, with `modified?` false, still asked "Save changes to <file>.skp?". The call outlived its 60 s limit until the prompt was clicked.

The save was the cause. `model.save` inside an open operation clears `modified?`, but committing or aborting that operation sets it again, and `eval_ruby` runs inside one by default. A save outside any operation stays clean, and `file_new` then opens the template without a prompt. `Model#close(true)` never prompts at all: on Windows it discards unsaved changes and does File > New, keeping the same `Model` object. The `new_model` tool uses it, saving first when asked.

Moving it into `UI.start_timer(0.1, false) { Sketchup.file_new }` is worse. SketchUp fires a one-shot timer again while that timer's dialog is open, so the prompt came back after every Cancel, about 50 times. It stopped only when `UI.stop_timer` was called on every other timer id. The ids aren't sequential, so that meant sweeping a range, which also stops any other extension's timers.

Re-tested with `UI.messagebox` in the block: 21 fires in 3 s, capped at 50 nested boxes, while the server kept answering. `UI.stop_timer` on the timer's own id stopped it. So the timers that `eval_ruby` and `run_script` code start are tracked by id: a one-shot one stops itself as it fires, and `stop_timers` stops the rest. The boxes already open can be closed from inside SketchUp by posting `WM_CLOSE` to the process's `#32770` windows through Fiddle, which works even when the agent's shell can't see SketchUp's desktop.

So `eval_ruby` and `run_script` refuse code that names `Sketchup.file_new`, `Sketchup.open_file`, `UI.messagebox`, `UI.inputbox`, `UI.savepanel`, `UI.openpanel` or `UI.select_directory`, and run none of it. The check matches the text, so a call reached through `send` still gets through. Opening, closing and saving documents is left to the user.

## Ruby API gaps and traps on 2017

Observed on the same install while driving a long modelling session through `eval_ruby`. Each of these produced a wrong result that looked plausible, so they are worth knowing before you spend a call finding them.

### `Sketchup::DefinitionList#remove` does not exist

```
NoMethodError: undefined method `remove' for #<Sketchup::DefinitionList>
```

It arrived in a later SketchUp. On 2017 the only way to drop a definition is `purge_unused`, which removes **every** unused definition — including ones the user wants to keep, like an unplaced scale figure. To purge selectively, give the definitions you want to keep a temporary instance, purge, then erase the instance.

Wrapping the call in `rescue nil` hides the failure and leaves the definitions in place, which is how they end up accumulating unnoticed.

### `DefinitionList#load` refuses the open model's own file

```
You cannot insert a component or model into itself.
```

Straight after `model.save(path)`, `definitions.load(path)` raises this. It goes by the model's GUID, not the path, so a byte copy of the file is refused as well. The GUID is the 16 bytes straight after the version string in the file's header; `compare_skp` loads a copy with those replaced.

### `pushpull` follows the face normal, so cutting in is always negative

To remove material you pass a **negative** distance regardless of which way the face points. On a downward-facing face a positive distance extrudes a boss *outward* instead of boring a hole. It succeeds, renders convincingly, and only shows up as a bounds check that comes back taller than the part should be.

```ruby
disc.pushpull(-depth.cm)   # bores, whichever way the face looks
```

### `add_face` on a circle drawn over an existing face returns `nil`

Drawing a circle coincident with a face **splits** that face rather than creating a new one, so `add_face` has nothing to return. Find the resulting disc instead:

```ruby
g.entities.add_circle(ctr, Geom::Vector3d.new(0, 0, 1), r, 20)
disc = g.entities.grep(Sketchup::Face).find do |f|
  f.normal.z > 0.9 && f.classify_point(ctr) == Sketchup::Face::PointInside
end
```

### `followme` leaves its profile standing at the start of the path

Drawing a chamfer triangle on the end face of a box edge and calling `profile.followme([edge])` returns `true` and cuts the sweep, but the profile face stays behind at the start, still in the end face's plane. Its two outer edges then have one face each and the cut line has three, so the solid is non-manifold. Erase that face, then any of its edges left with no faces.

### `followme` does not mitre a closed loop where it starts

Along a closed loop of edges, the corner where the path starts and ends is not mitred. What is left there depends on the direction of the **closing edge itself** (`edge.start` to `edge.end`), not on the order you pass the edges in or which way the loop turns:

- If the closing edge points into the start corner, its sweep stops square against the first edge's sweep. That leaves a small lump, d³/6 for a chamfer, capped by a stray face in the closing profile's plane.
- If it points away, the corner is left broken: open edges and a non-manifold solid.

`chamfer_edges` and `fillet_edges` start a loop so that the closing edge points into the corner. Then they extend the closing sweep's surface from the cap to the mitre plane and erase the lump's faces.

### `BoundingBox` accessors are not named after the axes

`#width` is X, but **`#height` is Y and `#depth` is Z**. Reading `height` as the vertical extent gives a confidently wrong answer for any model that isn't a cube.

### No API reaches dimension text styling

`Sketchup::Dimension` exposes only `arrow_type`, `text`, `plane` and the aligned-text flags. There is no `Sketchup::DimensionStyle` class, the `model.options` providers (`PageOptions`, `UnitsOptions`, `SlideshowOptions`, `NamedOptions`, `PrintOptions`) carry nothing for it, and the model attribute dictionaries hold only `GeoReference`, `temp` and `GSU_ContributorsInfo`.

Font and text size are set in Model Info > Dimensions by hand. Existing dimensions do not pick up the change until **Select all dimensions** then **Update selected dimensions** in that same panel.

### Scene transitions corrupt automated snapshots

Setting `model.pages.selected_page` starts an animated transition. A render taken immediately afterwards captures a frame mid-transition — typically still showing the *previous* scene — while the layer state queried in the same call already reads as correct. The two disagreeing is the tell.

```ruby
model.options["PageOptions"]["ShowTransition"] = false
```

### Scenes cannot store where geometry is

A scene saves camera, layer visibility, style, section planes, shadows and axes. It saves nothing about part positions. An exploded view therefore needs a physically moved **duplicate** of the geometry on its own layer — which then has to be kept in step with the original by hand, and silently goes stale when it isn't. Worth saying out loud before offering one.

## Open questions

### STL export does not complete

`export` with `format: "stl"` logged its start line and then the connection dropped, with no success or failure recorded:

```
MCP: Exporting to STL file: ...sketchup_export_...stl
MCP: Client disconnected
```

The likeliest reading is that `model.export` for STL blocked long enough for the client to time out. `model.export` runs on the UI thread, so a hang there stalls SketchUp itself — the same class of problem as the socket bug fixed in v1.7.0, but inside SketchUp's own exporter where we can't fix it.

Needs a repeat run with the console watched: does SketchUp recover, and does a file appear on disk afterwards? STL wasn't built into every SketchUp of that era — it came from a separately installed extension — so "no exporter registered" remains plausible.

## Fixed along the way

Bugs found and fixed while getting this working on 2017.

- **SketchUp froze whenever an MCP client connected** (v1.7.0). The socket loop called `client.gets` on SketchUp's UI thread; the Python client connects at startup and stays silent until a tool is invoked, so the UI blocked indefinitely. Now fully non-blocking.
- **Endless error spam in the Ruby Console** (v1.7.1). `Errno::ECONNABORTED` — what Windows raises when a connection drops — wasn't handled, so the dead socket was retried and re-logged on every tick.
- **Empty Ruby Console on every launch** (v1.7.0). The console was forced open at load, before anything had logged. It now appears when the server starts.
- **`Dir.tmpdir` without `require 'tmpdir'`.** Masked on Windows by `ENV['TEMP']`; would raise on macOS.
- **Export guards that tested nothing.** `if Sketchup.require("sketchup.rb")` is unconditionally truthy.
- **`String#match?` (Ruby 2.4) and `String.new(encoding:)` (Ruby 2.3)** — both imported with upstream PR #17, both fatal on 2017, both caught by the compatibility checker.
- **Malformed input wedged the connection.** Also from PR #17: invalid JSON and incomplete JSON were reported identically, so one bad byte sat at the head of the buffer and blocked every subsequent request until the size cap tripped.

## Verification checklist

Still to confirm on a real install:

1. STL export — completes, hangs, or errors? Does SketchUp recover?
2. `export` for `dae` and `png`.
3. `transform_component`, `set_material`, `delete_component`.
4. `eval_ruby` raising an error — does it propagate cleanly rather than killing the connection?
5. The v2.0.0 tools: `batch`, `snapshot`, `measure`, `select`, `list_definitions`, `list_instances`, `units_info`, `undo_last`, `transaction`.
6. macOS Make 2017 — untried. The `tmpdir` fix is macOS-specific and unexercised.
7. `chamfer_edges` and `fillet_edges` through the client. One edge, a run of two, and closed loops were all checked on Make 2017 by running the changed methods directly. Do they also give manifold, fully mitred solids through the tools?
8. `snapshot` with `view` and `zoom` — is the render framed, or does it catch the previous camera mid-transition?
