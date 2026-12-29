# SketchUp MCP 2017

Control SketchUp from Claude: create and modify geometry, inspect the model, cut joinery, or run Ruby directly. Tested on SketchUp Make 2017 (`17.2.2555`); see [what works there](docs/sketchup-make-2017.md).

A fork of [mhyrr/sketchup-mcp](https://github.com/mhyrr/sketchup-mcp) with downloadable releases and [a fix for the UI freeze](docs/fork-changes.md).

## Overview

```
Claude  ──stdio──▶  sketchup-mcp client  ──TCP 9876──▶  su_mcp extension in SketchUp
```

- **The client** is a Python package. Claude starts it.
- **The extension** runs inside SketchUp. You start its server from the menu every time you open SketchUp.
- **Both must come from the same release.** If they don't match, the client refuses to run tools.
- **Claude and SketchUp must be on the same machine.** The server accepts local connections only, because `eval_ruby` runs any Ruby it is sent.

## Installation

### 1. Install uv

```powershell
winget install --id=astral-sh.uv -e                # Windows
```
```bash
brew install uv                                    # macOS
```

Open a new terminal afterwards.

### 2. Install the extension

1. Download the `.rbz` from the [latest release](https://github.com/awojtas/sketchup-mcp-2017/releases/latest).
2. In SketchUp: **Window > Extension Manager > Install Extension**, and select the `.rbz`.
3. Close SketchUp completely and reopen it.

If SketchUp refuses the unsigned extension, set the loading policy to **Unrestricted** in Extension Manager > Settings (gear icon) and restart SketchUp.

### 3. Install the client

Put the version of the `.rbz` you downloaded after the `@`:

```bash
uv tool install --force git+https://github.com/awojtas/sketchup-mcp-2017@v3.1.0
uv tool update-shell
```

Open a new terminal afterwards, so that `sketchup-mcp` is on `PATH`.

`uv tool list` should then show `sketchup-mcp` at the version you installed.

**Upgrading on Windows:** close or disconnect every session using the server first (`/mcp` in Claude Code, or quit Claude Desktop). A running client locks its files, so the install fails with `Access is denied` part-way through and leaves the client unable to start for any new session. Check nothing is left over with:

```powershell
Get-Process sketchup-mcp -ErrorAction SilentlyContinue
```

Stop any it lists, then re-run the install.

### 4. Connect Claude

**Claude Code** (`-s user` makes it available in every folder):

```bash
claude mcp add -s user sketchup -- sketchup-mcp
```

**Claude Desktop**, with the same version as the `.rbz`:

```json
{
  "mcpServers": {
    "sketchup": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/awojtas/sketchup-mcp-2017@v3.1.0", "sketchup-mcp"]
    }
  }
}
```

### 5. Start the server

In SketchUp: **Extensions > MCP Server > Start Server**. The Ruby Console shows the extension's version, then `Server listening on port 9876`.

### 6. Test it

With an empty model open, ask Claude:

> Use create_component to make a 10 cm cube at the origin, then measure it.

The cube should measure 10 × 10 × 10 cm and sit on the ground.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Claude shows the server as `failed`, or `Connection closed` | Run `sketchup-mcp` in a new terminal to see the error. A working client logs `starting up` and waits; press Ctrl+C. If the command isn't found, repeat step 3. If it reports `No module named 'mcp.server.fastmcp'`, the client is older than v2.4.0: repeat step 3 with the latest version. |
| Claude shows the server as connected, but tools fail | Start the server in SketchUp (step 5). Claude shows it as connected even when SketchUp isn't listening. |
| Not sure the server is running | `netstat -ano \| findstr 9876` (Windows) or `lsof -nP -iTCP:9876 -sTCP:LISTEN` (macOS) should show a listener. |
| An error says the extension and client "don't match", parts are 2.54 times too big, or a tool is unknown | The versions differ. Repeat steps 2 and 3 with the same version. |
| Extension Manager shows the old version after an update | Close SketchUp completely and reopen it. |
| `TypeError` at startup | The client came from PyPI, which is out of date. Repeat step 3. |
| A tool call fails | Read the Ruby Console, or `sketchup_mcp.log` in the temp folder (`%TEMP%` on Windows). |
| `eval_ruby` times out | Split the work into smaller calls, or set `SKETCHUP_MCP_EVAL_TIMEOUT` (seconds, default 30) and restart SketchUp. |

To build or release the extension, see [`AGENTS.md`](AGENTS.md#development-commands).

## License

MIT; see [`LICENSE`](LICENSE). Original copyright retained for [@mhyrr](https://github.com/mhyrr); fork modifications © Grainbox Limited.

<!-- sdlc-lifecycle:start -->
## SDLC progress

- ✅ Repo bootstrapped — `/repo-bootstrap`
- ❓ Solution designed — `/solution-design`
- ❓ Architecture designed — `/platform-design`
- ❓ Platform provisioned — `/platform-provision`
- ❓ Platform verified — `/platform-verify`
- ✅ Release-ready — `/repo-release-ready`
- ❓ Requirements drafted — `/requirements-create-from-design`
- ❓ Requirements validated — `/requirements-validation`
- ❓ Tasks planned — `/tasks-create-from-requirements`
- ❓ Implementation — `/task-implement`
- ❓ Implementation verified — `/requirements-verify-post-implementation`

✅ done · ⏳ in progress · ❓ not started — maintained by the sdlc-plugin skills.
<!-- sdlc-lifecycle:end -->
