# Changelog

All notable changes to this project will be documented in this file.

## [3.3.0] — 2026-12-30

Everything merged since v3.2.0. **Update both the extension (`.rbz`) and
the client.** `PROTOCOL` goes from 20 to 23, and a client refuses to run
tools against an extension whose number differs.

### Added

- **`use_active_model`.** Moves the session to whichever model is active
  in SketchUp now. Call it only once the user says to work on that model.
- **`set_layer_visibility`.** Shows or hides one layer, named by `layer`
  or by the `view` whose `add_reference_image` photos it holds, in one
  undo step that joins a batch or transaction. An unknown name is refused
  with the model's layers listed. Layer0 and the current layer can't be
  hidden.

### Changed

- Every tool call is refused before it runs when the active model isn't
  the one the session started on. On Windows SketchUp acts on whichever
  model's window has focus, so a call meant for one model could edit
  another. The extension names the active model on `ping` and in every
  result.
- `add_reference_image` puts each view's photos on a layer of their own,
  `Reference images: <view>`, instead of one shared `Reference images`
  layer, so hiding the photo that covers the opposite view leaves the
  others showing. The result's `layer` field names the new layer.

## [3.2.0] — 2026-12-30

Everything merged since v3.1.0. **Update both the extension (`.rbz`) and
the client.** `PROTOCOL` goes from 19 to 20, and a client refuses to run
tools against an extension whose number differs.

### Added

- **`new_model`.** Starts a fresh model without the "Save changes?"
  prompt. A modified model is refused unless `unsaved` is `"save"` or
  `"discard"`. Refused inside a batch or transaction, and on macOS.
- **`stop_timers`.** Stops the timers that `eval_ruby` or `run_script`
  code started and that are still running, leaving other extensions'
  timers alone. A one-shot timer started from that code now fires once,
  even when its block opens a dialog.

### Changed

- `eval_ruby` and `run_script` refuse code that calls `Sketchup.file_new`,
  `Sketchup.open_file`, `UI.messagebox`, `UI.inputbox`, `UI.savepanel`,
  `UI.openpanel` or `UI.select_directory`. Those open a dialog that blocks
  the server until a person dismisses it.
- While a call is stuck in SketchUp, a new connection is answered with a
  busy error naming the stuck tool, instead of no answer at all. Before,
  only quitting SketchUp recovered.
- `export_scene` refuses `obj` unless SketchUp is Pro (or in its Pro
  trial), and points to `dae`. On Make the OBJ exporter never returned and
  wedged the server.
- `add_reference_image`'s description warns that photos for opposite
  views cover each other, so one renders mirrored unless the other is
  hidden.

### Fixed

- `check_model` treats a board holding hardware (a screw or other closed
  sub-group) as a solid, as `cut_list` does: it is no longer listed as an
  open shell, and is checked for interpenetration and contact.
- A failed `eval_ruby` script says it was undone whenever it was, not only
  when a Build call aborted it.
- `compare_skp` on the open model's own file gives the copy a GUID of its
  own, so SketchUp no longer refuses it as the model itself.
- `chamfer_edges` and `fillet_edges` on a closed loop mitre the start
  corner instead of leaving a lump there or rolling back.
- `snapshot` centres perspective framing on the subject, and
  `zoom="extents"` leaves hidden entities and hidden layers out.

## [3.1.0] — 2026-12-29

Everything merged since v3.0.0. **Upgrade the client and the `.rbz`
together.** `PROTOCOL` goes from 6 to 19, and a client refuses to run
tools against an extension whose number differs.

### Added

- **`run_script`.** Runs a Ruby build script as one undo step: kept when
  it finishes, undone when it raises, fails to parse or times out.
  Reports the error with `path:line` frames, or elapsed time, part counts,
  non-solid parts and bounds, and can chain `cut_list` and `check_model`.
  A client that gave up waiting fetches the result by `run_id` instead of
  running the script again.
- **`SU_MCP::Build` helpers for scripts:** `part`, `bore`, `pocket`,
  `mortise_tenon`, `dovetail`, `finger_joint` and `instance`, wrapping the
  tools' own geometry code and checks. `part` passes `top_diameter`.
- **`create_dowel_joint`.** Bores matching holes in two boards touching
  face to face and places the dowels, optionally through the first board,
  with `plug_diameter`/`plug_depth` to counterbore and plug blind dowels.
- **`cut_hole`** for round holes and bores, refusing a circle that runs
  off its face; **`cut_groove`** and **`cut_rebate`** built on
  `cut_pocket`.
- **`place_instance`.** Places an existing definition at a position,
  rotation or mirror.
- **`create_component`:** `frustum` type with `top_diameter` for tapered
  round legs, and `top_dimensions` on a cube for tapered square legs.
- **`transform_component`:** `pivot` for rotation, or `axis` with `angle`
  to turn about any direction.
- **`add_reference_image`** places a photo square-on to a view, and
  `snapshot`'s `compare_with` returns a photo beside the render.
- **`match_camera`** solves a camera from points marked in a photo,
  ready for `snapshot(camera=...)`. Client-side only.
- **`cut_list`:** stock summary per section and material, a cutting plan
  from `stock_lengths` and `kerf`, `markdown`/`csv` output, and parts that
  aren't solid listed under `not_solid`.
- **`check_model`** reports closed parts that share volume under
  `interpenetrations`, not only coplanar faces.

### Changed

- Edits that would reach other instances of a shared component, or a part
  inside a repeated parent, are refused unless `all_instances` or
  `make_unique` is passed.
- Tools that open an operation join an open `batch`, `transaction` or
  `eval_ruby` operation instead of committing it, so an abort undoes them.
- `export_scene` defaults to `png`, and refuses `skp` on an unsaved model
  with a clear message.
- `snapshot` fits the zoom to the projected bounds, so parts fill the
  frame.
- Tool output is trimmed: `batch` sends each result once, and notes come
  only with findings or `verbose`.
- The client takes its version from the release tag.

### Fixed

- `chamfer_edges` and `fillet_edges` no longer leave the Follow Me profile
  face behind, which made every call non-manifold and rolled back.
- `compare_skp` works on the open model's own file.
- `snapshot` creates the target folder and fails when no file is written.
- A call whose reply timed out is never resent, so a slow tool can't run
  twice. `eval_ruby` and `run_script` are no longer cut short at 60 s.
- The client no longer re-sends a request when it reads a reply meant for
  an earlier one, which ran that request twice.

## [2.0.0] — 2026-04-18

Major reliability and capability overhaul. **Drop-in upgrade** — existing
tool calls continue to work unchanged; all new features are additive.

### Fixed (reliability)

- **Persistent connections.** Python kept the socket open, Ruby closed
  it after every request. First `sendall` of each subsequent call hit
  `BrokenPipeError` and triggered a reconnect. This mismatch was the
  single largest source of "No data received" and "Communication
  error" reports. Ruby now serves a client socket until EOF.
- **Multi-line JSON payloads.** `client.gets` on the Ruby side read
  only until the first `\n`, which corrupted `eval_ruby` requests that
  included multi-line Ruby code. Replaced with an incremental buffered
  parser on both sides.
- **`FastMCP(description=)` kwarg.** Upstream 0.1.17 passed an
  unsupported keyword that broke with current `mcp` SDK versions
  (`TypeError: FastMCP.__init__() got an unexpected keyword
  argument 'description'`). Renamed to `instructions=`.
- **Silent response truncation.** JSON parse after every 8 KB chunk
  was O(n²) for large responses and could miss complete messages.
  Replaced with length-aware prefix scan.
- **Runaway `eval_ruby` hangs.** Added `Timeout::timeout` guard
  (default 30 s, configurable via `{"timeout": N}` param or
  `SKETCHUP_MCP_EVAL_TIMEOUT`).
- **Stale retry-id collisions.** Python used the same request ID on
  every retry; late responses from the first attempt collided with
  the second. Each attempt now uses a fresh monotonic id and wrong-id
  responses are discarded.
- **Thread safety.** Global Python connection was shared without
  locking. Added `threading.Lock` around send/receive so concurrent
  MCP calls serialize.
- **Actionable "server not running" message.** `ConnectionRefusedError`
  on connect now raises `SketchupServerNotRunningError` with explicit
  recovery steps instead of generic "Communication error".

### Added (capability)

- **`batch` tool.** Execute a list of sub-tool calls in one round
  trip, wrapped in a single `start_operation` / `commit_operation`
  for atomic undo. Dramatically reduces socket overhead for
  multi-step geometry scripts.
- **`undo_last` tool.** Programmatic `model.undo_operation` — the LLM
  can recover from a bad batch without asking the user.
- **`measure` tool.** Structured bounds / position / material query
  by entity ID, with all lengths in centimetres so the client never
  has to guess units.
- **`snapshot` tool.** Sets camera + renders PNG in one call,
  replacing the ad-hoc `eval_ruby` + `write_image` + separate read
  pattern.
- **`list_definitions` tool.** Enumerate all component definitions
  with instance counts and bounds, optionally filtered by regex.
- **`list_instances` tool.** Enumerate instances with optional
  definition-name and bounding-box filters.
- **`select` tool.** Programmatically set `model.selection` by
  entity IDs.
- **`units_info` tool.** Expose model length unit + cm↔inch
  conversion factors.
- **`transaction` tool.** Explicit `start` / `commit` / `abort`
  control for workflows that span multiple MCP calls.
- **`ping` tool.** Cheap health check returning version + timestamp.

### Added (developer experience)

- **Configurable via environment variables:**
  - `SKETCHUP_MCP_HOST` (default `localhost`)
  - `SKETCHUP_MCP_PORT` (default `9876`)
  - `SKETCHUP_MCP_TIMEOUT` (default 60 s — per-request)
  - `SKETCHUP_MCP_LONG_TIMEOUT` (default 300 s — `batch` / `snapshot`)
  - `SKETCHUP_MCP_EVAL_TIMEOUT` (default 30 s — `eval_ruby`)
  - `SKETCHUP_MCP_MAX_RETRIES` (default 2)
  - `SKETCHUP_MCP_READ_CHUNK` (default 32 KB)
  - `SKETCHUP_MCP_LOG_LEVEL` (default `INFO`)
  - `SKETCHUP_MCP_LOG_FILE` (optional absolute path, Ruby side)
  - `SKETCHUP_MCP_VERBOSE_CONSOLE` (set to `1` for Ruby console spam)
- **Leveled logging** in the Ruby plugin (DEBUG / INFO / WARN /
  ERROR). Console stays quiet unless `WARN+` or verbose flag is set.
- **Structured `eval_ruby` results.** Returns
  `{value, inspect, class}` so Hash / Array results survive the wire
  as JSON. Old `result.to_s` behaviour is preserved via `inspect`.
- **Structured JSON-RPC error codes** mapped to typed Python
  exceptions:
  - `-32700` parse error
  - `-32600` invalid request
  - `-32601` method not found
  - `-32602` invalid params
  - `-32603` internal
  - `-32000` transport
  - `-32001` timeout
  - `-32002` Ruby exception (with backtrace in `data.backtrace`)

### Migration from 0.1.x

All existing tool calls (`create_component`, `eval_ruby`, etc.)
continue to work without changes. The `eval_ruby` return shape
changed from a plain string to `{value, inspect, class}`; the
`inspect` field preserves the old string so existing clients can
fall back to it. Requests can still be sent as newline-delimited
JSON — the new server also accepts concatenated objects.

Existing `claude_desktop_config.json` entries (`"command": "uvx",
"args": ["sketchup-mcp"]`) pick up the new package automatically
once PyPI is refreshed. For local development, point `uv` at the
repo root: `"command": "uv", "args": ["run", "--directory",
"/path/to/sketchup-mcp", "python", "-m", "sketchup_mcp"]`.

### Packaging

- `su_mcp/extension.json` version → `2.0.0`
- `pyproject.toml` version → `2.0.0`
- New: `scripts/smoke_test.py` — 15 assertions covering the failure
  modes above.
- New: `CHANGELOG.md` (this file).
