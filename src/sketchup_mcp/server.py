from mcp.server.fastmcp import FastMCP, Context, Image
import importlib.metadata
import inspect
import socket
import json
import os
import threading
import uuid
import logging
from dataclasses import dataclass, field
from contextlib import asynccontextmanager
from typing import AsyncIterator, Dict, Any, List, Optional, Tuple, Union

# ───── Configuration (env-driven) ─────────────────────────────────────────
SKETCHUP_HOST    = os.environ.get("SKETCHUP_MCP_HOST", "localhost")
SKETCHUP_PORT    = int(os.environ.get("SKETCHUP_MCP_PORT", "9876"))
REQUEST_TIMEOUT  = float(os.environ.get("SKETCHUP_MCP_TIMEOUT", "60"))
LONG_TIMEOUT     = float(os.environ.get("SKETCHUP_MCP_LONG_TIMEOUT", "300"))
MAX_RETRIES      = int(os.environ.get("SKETCHUP_MCP_MAX_RETRIES", "2"))
READ_CHUNK       = int(os.environ.get("SKETCHUP_MCP_READ_CHUNK", "32768"))
LOG_LEVEL        = os.environ.get("SKETCHUP_MCP_LOG_LEVEL", "INFO").upper()

logging.basicConfig(
    level=getattr(logging, LOG_LEVEL, logging.INFO),
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
)
logger = logging.getLogger("SketchupMCPServer")

# Must equal PROTOCOL in su_mcp/su_mcp/main.rb. Raise both whenever a tool's
# name, arguments, units or result change, so that mismatched halves refuse to
# work together instead of building the wrong thing.
PROTOCOL = 23

# The extension's error code when a request outlasts its time limit.
ERR_TIMEOUT = -32001
# Refused, not run, because an earlier call is still running.
ERR_BUSY = -32003
# Refused, not run, because another model is active than the one pinned.
ERR_MODEL_CHANGED = -32004

# Stamped from the release tag at install time, so it can't drift from it.
try:
    __version__ = importlib.metadata.version("sketchup-mcp")
except importlib.metadata.PackageNotFoundError:
    __version__ = "unknown (not installed)"
logger.info("SketchupMCP Server %s (protocol %d) starting up", __version__, PROTOCOL)


# ───── Typed errors ───────────────────────────────────────────────────────
class SketchupError(Exception):
    """Base for all SketchUp MCP client errors."""


class SketchupServerNotRunningError(SketchupError):
    """Raised when the in-SketchUp MCP server plugin isn't listening."""

    def __init__(self, host: str, port: int):
        super().__init__(
            f"SketchUp MCP server is not running on {host}:{port}. "
            "In SketchUp: Extensions → MCP Server → Start Server"
        )
        self.host = host
        self.port = port


class SketchupIncompatibleError(SketchupError):
    """The extension in SketchUp and this client don't belong together."""

    def __init__(self, extension_protocol: Any, extension_version: Any):
        newer = isinstance(extension_protocol, int) and extension_protocol > PROTOCOL
        fix = (
            "Update the sketchup-mcp client, then restart Claude."
            if newer else
            "Update the extension in SketchUp, restart SketchUp and start its server."
        )
        super().__init__(
            f"The SketchUp extension (v{extension_version or 'unknown'}) and the "
            f"sketchup-mcp client don't match, so nothing was run. {fix} "
            "Install both from the same release: "
            "https://github.com/awojtas/sketchup-mcp-2017#installation"
        )


class SketchupTransportError(SketchupError):
    """Socket-level failure (connection dropped, timeout, partial read)."""


class SketchupTimeoutError(SketchupError):
    """Request exceeded the configured timeout."""


class SketchupRubyError(SketchupError):
    """Ruby raised an exception in the SketchUp plugin."""

    def __init__(self, message: str, backtrace: Optional[List[str]] = None, code: Optional[int] = None):
        super().__init__(message)
        self.backtrace = backtrace or []
        self.code = code


# ───── Connection class ───────────────────────────────────────────────────
@dataclass
class SketchupConnection:
    host: str = SKETCHUP_HOST
    port: int = SKETCHUP_PORT
    sock: Optional[socket.socket] = None
    buffer: bytes = b""
    compatible: bool = False
    # The model this session works on, from the first reply that names one.
    # Every later call carries its key, and the extension refuses the call if
    # another model is active (#147). Kept across reconnects; only
    # use_active_model moves it.
    pinned_model: Optional[Dict[str, Any]] = None
    _next_id: int = 1
    _lock: threading.Lock = field(default_factory=threading.Lock)

    # ───── Connection lifecycle ─────────────────────────────────────────
    def _fresh_socket(self) -> socket.socket:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s

    def connect(self) -> None:
        """Open a connection, raising SketchupServerNotRunningError on refused."""
        if self.sock is not None:
            return
        try:
            self.sock = self._fresh_socket()
            self.sock.settimeout(5.0)
            self.sock.connect((self.host, self.port))
            self.sock.settimeout(None)
            self.buffer = b""
            self.compatible = False
            logger.info("Connected to SketchUp at %s:%s", self.host, self.port)
        except ConnectionRefusedError as e:
            self.sock = None
            raise SketchupServerNotRunningError(self.host, self.port) from e
        except OSError as e:
            self.sock = None
            raise SketchupTransportError(f"Could not connect: {e}") from e

    def disconnect(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            except Exception:
                pass
        self.sock = None
        self.buffer = b""

    def _ensure_connected(self) -> None:
        if self.sock is None:
            self.connect()

    def _check_compatible(self, timeout: float) -> None:
        """Refuse an extension that doesn't speak this client's protocol.

        Once per connection, as SketchUp can restart with another version.
        """
        if self.compatible:
            return
        assert self.sock is not None
        ping = {"jsonrpc": "2.0", "id": "compatibility", "method": "tools/call",
                "params": {"name": "ping", "arguments": {}}}
        self.sock.sendall((json.dumps(ping) + "\n").encode("utf-8"))
        reply = self._read_until_json(timeout)
        # Busy, while an earlier call is stuck, says nothing about the version,
        # so pass it on rather than report a mismatch.
        err = reply.get("error") or {}
        if err.get("code") == ERR_BUSY:
            raise SketchupRubyError(err.get("message", "Unknown error"), code=err.get("code"))
        info = (reply.get("result") or {}).get("structured") or {}
        if info.get("protocol") != PROTOCOL:
            raise SketchupIncompatibleError(info.get("protocol"), info.get("version"))
        self.compatible = True
        self._pin(info.get("model"))

    def _pin(self, model: Any) -> None:
        if self.pinned_model is None and isinstance(model, dict) and model.get("key"):
            self.pinned_model = model
            logger.info("Working on model %r (%s)", model.get("title"), model.get("key"))

    def use_active_model(self, timeout: Optional[float] = None) -> Dict[str, Any]:
        """Pin whichever model is active now, replacing the earlier pin."""
        result = self.send_command("ping", {}, timeout=timeout)
        info = result.get("structured") or {}
        if info.get("protocol") != PROTOCOL:
            raise SketchupIncompatibleError(info.get("protocol"), info.get("version"))
        model = result.get("model")
        if not (isinstance(model, dict) and model.get("key")):
            raise SketchupError("SketchUp reports no active model, so there is nothing to work on.")
        self.pinned_model = model
        logger.info("Now working on model %r (%s)", model.get("title"), model.get("key"))
        return model

    # ───── Framing: read until a complete JSON object is in buffer ──────
    def _read_until_json(self, timeout: float) -> Dict[str, Any]:
        """
        Accumulate bytes on self.buffer until a complete JSON message is
        present. Handles newline-delimited and concatenated framing.
        Returns the parsed dict and consumes its bytes from the buffer.
        """
        assert self.sock is not None
        self.sock.settimeout(timeout)
        end_time: Optional[float] = None
        import time

        while True:
            # First, try to parse what's already in the buffer.
            parsed, consumed = self._try_parse_prefix(self.buffer)
            if parsed is not None:
                self.buffer = self.buffer[consumed:]
                return parsed

            # Read more data.
            try:
                chunk = self.sock.recv(READ_CHUNK)
            except socket.timeout as e:
                raise SketchupTimeoutError(f"Read timed out after {timeout}s") from e
            except (ConnectionResetError, BrokenPipeError, OSError) as e:
                raise SketchupTransportError(f"Connection dropped during read: {e}") from e

            if not chunk:
                raise SketchupTransportError("Server closed connection before response completed")

            self.buffer += chunk

    @staticmethod
    def _try_parse_prefix(buf: bytes) -> Tuple[Optional[Dict[str, Any]], int]:
        """
        Try to parse a single JSON object from the beginning of buf.
        Skips leading whitespace. Returns (parsed, bytes_consumed) or
        (None, 0) if more data is needed.
        """
        if not buf:
            return None, 0
        # Skip leading whitespace
        i = 0
        while i < len(buf) and buf[i:i+1] in (b" ", b"\t", b"\r", b"\n"):
            i += 1
        if i == len(buf):
            return None, 0

        # Fast path: newline-delimited
        nl = buf.find(b"\n", i)
        if nl != -1:
            candidate = buf[i:nl].strip()
            if candidate:
                try:
                    return json.loads(candidate.decode("utf-8")), nl + 1
                except json.JSONDecodeError:
                    pass  # fall through to depth scan

        # Depth-based scan for a complete {...} object
        depth = 0
        in_str = False
        escape = False
        j = i
        while j < len(buf):
            c = buf[j:j+1]
            if in_str:
                if escape:
                    escape = False
                elif c == b"\\":
                    escape = True
                elif c == b'"':
                    in_str = False
            else:
                if c == b'"':
                    in_str = True
                elif c == b"{":
                    depth += 1
                elif c == b"}":
                    depth -= 1
                    if depth == 0:
                        candidate = buf[i:j+1]
                        try:
                            return json.loads(candidate.decode("utf-8")), j + 1
                        except json.JSONDecodeError:
                            return None, 0
            j += 1
        return None, 0

    # ───── Send request, receive response ──────────────────────────────
    def _next_request_id(self) -> int:
        with self._lock:
            rid = self._next_id
            self._next_id += 1
            return rid

    def send_command(
        self,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        request_id: Any = None,
        timeout: Optional[float] = None,
        resend: bool = True,
    ) -> Dict[str, Any]:
        """
        Send a JSON-RPC request and return the `result` field.
        Raises typed exceptions for all failure modes.

        A read timeout is never retried: SketchUp has the request and is busy
        with it or with an earlier one, and sending it again ran it twice.
        resend=False also stops a retry after a dropped connection once the
        request has gone out.
        """
        timeout = timeout or REQUEST_TIMEOUT

        # Build request
        if method == "tools/call" and params and "name" in params and "arguments" in params:
            request = {"jsonrpc": "2.0", "method": method, "params": params}
        else:
            request = {
                "jsonrpc": "2.0",
                "method": "tools/call",
                "params": {"name": method, "arguments": params or {}},
            }
        request["id"] = request_id if request_id is not None else self._next_request_id()

        # Serialize under lock so concurrent callers don't interleave bytes
        with self._lock:
            last_error: Optional[Exception] = None
            for attempt in range(MAX_RETRIES + 1):
                sent = False
                try:
                    self._ensure_connected()
                    if request["params"]["name"] != "ping":
                        self._check_compatible(timeout)
                        if self.pinned_model is not None:
                            # A copy: params may be the caller's own dict.
                            request["params"] = {
                                **request["params"],
                                "arguments": {**(request["params"].get("arguments") or {}),
                                              "expect_model": self.pinned_model["key"]},
                            }
                    wire = (json.dumps(request) + "\n").encode("utf-8")
                    logger.debug("→ %s (%d bytes, attempt %d)", method, len(wire), attempt + 1)
                    assert self.sock is not None
                    self.sock.sendall(wire)
                    sent = True
                    response = self._read_until_json(timeout)
                    logger.debug("← %s (id=%s)", method, response.get("id"))

                    # Skip a stale response to an earlier request. Sending this
                    # one again instead, as this used to, ran it a second time.
                    while response.get("id") not in (None, request["id"]):
                        logger.warning(
                            "Discarding response with mismatched id: got %s, want %s",
                            response.get("id"), request["id"],
                        )
                        response = self._read_until_json(timeout)

                    if "error" in response:
                        err = response["error"]
                        raise SketchupRubyError(
                            err.get("message", "Unknown error"),
                            backtrace=(err.get("data") or {}).get("backtrace"),
                            code=err.get("code"),
                        )
                    result = response.get("result", {})
                    self._pin(result.get("model"))
                    return result

                except SketchupServerNotRunningError:
                    raise  # user-actionable, don't retry
                except SketchupIncompatibleError:
                    raise  # user-actionable, don't retry
                except SketchupRubyError:
                    raise  # application-level, don't retry
                except (SketchupTransportError, SketchupTimeoutError) as e:
                    last_error = e
                    # Whether SketchUp may have the request, and be running it.
                    e.sent = sent
                    logger.warning("Attempt %d/%d failed: %s", attempt + 1, MAX_RETRIES + 1, e)
                    self.disconnect()
                    if attempt >= MAX_RETRIES or (sent and not resend):
                        break
                    # Busy rather than gone, so waiting as long again won't help.
                    if isinstance(e, SketchupTimeoutError):
                        if sent and resend:
                            last_error = SketchupTimeoutError(
                                f"{e}. SketchUp may still be running this call, so "
                                "check the model before sending it again."
                            )
                            last_error.sent = True
                        break
                    # brief backoff
                    import time
                    time.sleep(0.1 * (attempt + 1))

            assert last_error is not None
            raise last_error


# ───── Global connection singleton ────────────────────────────────────────
_sketchup_connection: Optional[SketchupConnection] = None
_conn_lock = threading.Lock()


def get_sketchup_connection() -> SketchupConnection:
    """Return a connected singleton, lazily created. Thread-safe."""
    global _sketchup_connection
    with _conn_lock:
        if _sketchup_connection is None:
            _sketchup_connection = SketchupConnection()
        _sketchup_connection.connect()  # idempotent
        return _sketchup_connection


@asynccontextmanager
async def server_lifespan(server: FastMCP) -> AsyncIterator[Dict[str, Any]]:
    """Manage server startup and shutdown lifecycle."""
    logger.info("SketchupMCP server starting up")
    try:
        try:
            get_sketchup_connection()
            logger.info("Connected to SketchUp on startup")
        except SketchupServerNotRunningError as e:
            logger.warning(str(e))
        except SketchupTransportError as e:
            logger.warning("Transport error on startup: %s", e)
        yield {}
    finally:
        global _sketchup_connection
        with _conn_lock:
            if _sketchup_connection is not None:
                _sketchup_connection.disconnect()
                _sketchup_connection = None
        logger.info("SketchupMCP server shut down")


# Create MCP server with lifespan support
class StrictFastMCP(FastMCP):
    """Reject unknown tool arguments rather than silently dropping them.

    FastMCP validates arguments with pydantic, which ignores extra fields by
    default. So `measure(id=1, sixe=5)` runs as `measure(id=1)`: a mistyped or
    invented parameter vanishes and the call proceeds on defaults, which is
    how a request silently does something other than what was asked.

    The extension has reject_unknown_params! for exactly this, but it never
    fires, because the argument never reaches the wire. Checking here, against
    the tool's own signature, is the only place it can be caught.
    """

    def __init__(self, *args: Any, **kwargs: Any):
        super().__init__(*args, **kwargs)
        self._allowed_args: Dict[str, set] = {}

    def tool(self, *args: Any, **kwargs: Any):
        register = super().tool(*args, **kwargs)

        def decorator(fn):
            name = kwargs.get("name") or fn.__name__
            # ctx is injected by FastMCP, never sent by the caller.
            self._allowed_args[name] = {
                p for p in inspect.signature(fn).parameters if p != "ctx"
            }
            return register(fn)

        return decorator

    async def call_tool(self, name: str, arguments: Dict[str, Any]):
        allowed = self._allowed_args.get(name)
        if allowed is not None and isinstance(arguments, dict):
            unknown = sorted(set(arguments) - allowed)
            if unknown:
                raise ValueError(
                    f"{name}: unknown argument(s): {', '.join(unknown)}. "
                    f"Accepted: {', '.join(sorted(allowed))}."
                )
        return await super().call_tool(name, arguments)


mcp = StrictFastMCP(
    "SketchupMCP",
    instructions="SketchUp integration through the Model Context Protocol",
    lifespan=server_lifespan,
)

# Tool endpoints
@mcp.tool()
def create_component(
    ctx: Context,
    type: str = "cube",
    position: List[float] = None,
    dimensions: List[float] = None,
    units: str = "cm",
    name: Optional[str] = None,
    component: bool = False,
    top_diameter: Optional[float] = None,
    top_dimensions: Optional[List[float]] = None
) -> str:
    """Create a primitive as a Group in SketchUp, in one undo step.

    Args:
        type:       "cube", "cylinder", "sphere", "cone" or "frustum".
        position:   [x, y, z] of the base corner/centre, in CENTIMETRES.
        dimensions: [x, y, z] extents, in CENTIMETRES, each greater than 0.
                    A cylinder's, cone's or frustum's x and y are its (base)
                    diameter and must be equal; a sphere's x, y and z must
                    all be equal.
        top_diameter: a frustum's top diameter, required for one and refused
                    for any other type. A frustum is a round taper -- a
                    turned leg with a smaller foot is type "frustum",
                    dimensions [4.5, 4.5, 24], top_diameter 3 standing on its
                    foot. A top wider than the base flares, and then the
                    part's x and y extents are the top's.
        top_dimensions: [x, y] of a cube's top face, centred over the base
                    that dimensions gives, making a square taper with hard
                    edges; refused for any other type. A mid-century leg
                    4.5 cm square narrowing to 3 cm is type "cube",
                    dimensions [4.5, 4.5, 24], top_dimensions [3, 3]. Where
                    the top is wider than the base it flares, and the part's
                    extent on that axis is the top's.
        units:      "cm" (default) or "in" to supply SketchUp internal units.
        name:       optional name for the new group.
        component:  make the part a component instead of a group, with a
                    definition called name (required). For repeated parts --
                    legs, slats, shelves -- make one, then array_copy or
                    place_instance it: the copies share the definition, so a
                    cut, chamfer or joint made on one is made on all of them
                    -- pass all_instances to mean that, or make_unique to cut
                    one. set_material colours
                    one instance only. Refused if the name is already a
                    definition's.

    Solids are built UPWARD from the given z. Lengths are centimetres unless
    units is "in" -- these were previously passed through as inches, so a
    requested 10cm cube came out 25.4cm with no error.

    Round parts are 24-sided with softened facets, so they come out a little
    under true volume: about 1.1% for a cylinder, cone or frustum. A part that doesn't come out solid is
    refused and nothing is left behind.

    Returns the new group as measure reports it, plus manifold and volume_cm3.
    """
    args: Dict[str, Any] = {
        "type": type,
        "position": position or [0, 0, 0],
        "dimensions": dimensions or [1, 1, 1],
        "units": units,
    }
    if name is not None:
        args["name"] = name
    if component:
        args["component"] = True
    if top_diameter is not None:
        args["top_diameter"] = top_diameter
    if top_dimensions is not None:
        args["top_dimensions"] = top_dimensions
    return _call(ctx, "create_component", args)

@mcp.tool()
def delete_component(
    ctx: Context,
    id: int
) -> str:
    """Delete a component by ID.

    Returns what was deleted, measured just before: the same fields as
    measure, plus deleted: true once the entity is gone.
    """
    return _call(ctx, "delete_component", {"id": id})

@mcp.tool()
def transform_component(
    ctx: Context,
    id: int,
    position: List[float] = None,
    translate: List[float] = None,
    rotation: List[float] = None,
    pivot: List[float] = None,
    axis: List[float] = None,
    angle: Optional[float] = None,
    scale: List[float] = None,
    unglue: bool = False
) -> str:
    """Move, rotate or scale a component.

    Args:
        id:        entityID of the entity to transform.
        position:  ABSOLUTE destination [x, y, z] in CENTIMETRES. Moves the
                   entity so its origin lands here, matching the position_cm
                   that measure reports.
        translate: RELATIVE offset [dx, dy, dz] in CENTIMETRES.
        rotation:  [rx, ry, rz] in degrees, about X, then Y, then Z, through
                   pivot, or else the entity's bounds centre.
        pivot:     [x, y, z] in CENTIMETRES, the point a turn goes through, in
                   the same coordinates as position. Lean a backrest about its
                   bottom edge, swing a door on its hinge line, splay a leg
                   about its top.
        axis:      [dx, dy, dz], one direction to turn about, through pivot or
                   the bounds centre. Use with angle, instead of rotation.
        angle:     degrees to turn about axis. Positive is anticlockwise
                   seen from the tip of axis (right-hand rule), as for rotation.
        scale:     [sx, sy, sz] multipliers.
        unglue:    allow a glue-to component to leave its glue plane.

    Pass position or translate, not both. Lengths are centimetres -- these
    were previously interpreted as inches, so asking to move 10 moved 25.4,
    and "position" silently behaved as a relative offset that accumulated.

    Glue-to components -- windows and doors stuck to a wall -- are constrained
    to the plane of the face they sit on. Moving one off that plane, or tilting
    it out of parallel, is refused and rolled back, because SketchUp's validity
    check silently snaps it back afterwards: the move reports success, measures
    as applied, then disappears. Sliding one WITHIN its plane is fine. Pass
    unglue to override, but note that permission does not make it stick --
    SketchUp still enforces the constraint.

    Returns the entity as measure reports it afterwards, plus manifold and
    volume_cm3 for groups and components.
    """
    arguments: Dict[str, Any] = {"id": id}
    if position is not None:
        arguments["position"] = position
    if translate is not None:
        arguments["translate"] = translate
    if rotation is not None:
        arguments["rotation"] = rotation
    if pivot is not None:
        arguments["pivot"] = pivot
    if axis is not None:
        arguments["axis"] = axis
    if angle is not None:
        arguments["angle"] = angle
    if scale is not None:
        arguments["scale"] = scale
    if unglue:
        arguments["unglue"] = True
    return _call(ctx, "transform_component", arguments)

@mcp.tool()
def get_selection(ctx: Context) -> str:
    """Get currently selected components"""
    try:
        sketchup = get_sketchup_connection()
        result = sketchup.send_command(
            method="tools/call",
            params={
                "name": "get_selection",
                "arguments": {}
            },
            request_id=ctx.request_id
        )
        return json.dumps(result)
    except Exception as e:
        return f"Error getting selection: {str(e)}"

@mcp.tool()
def set_material(
    ctx: Context,
    id: int,
    material: str,
    color: Optional[Union[List[int], str]] = None,
    alpha: Optional[float] = None
) -> str:
    """Apply a material to an entity, creating or recolouring it as needed.

    Args:
        id:       entityID of the entity.
        material: a material already in the model, a colour name (red, green,
                  blue, yellow, cyan, magenta, white, black, brown, orange,
                  grey...) or "#rrggbb". Any other name needs color, and is
                  refused without it -- it used to turn silently into a wood
                  colour.
        color:    [r, g, b] (0-255) or "#rrggbb". Creates the material in this
                  colour, or recolours an existing one -- everywhere it is used.
        alpha:    opacity from 0 (clear) to 1 (opaque), e.g. 0.3 for glass.

    Returns the entity as measure reports it, including the material applied.
    """
    args: Dict[str, Any] = {"id": id, "material": material}
    if color is not None:
        args["color"] = color
    if alpha is not None:
        args["alpha"] = alpha
    return _call(ctx, "set_material", args)

@mcp.tool()
def export_scene(
    ctx: Context,
    format: str = "png",
    width: int = 1920,
    height: int = 1080,
) -> str:
    """Export the model to a new file and return its path.

    Writes a timestamped file under %TEMP%\\sketchup_exports on the machine
    running SketchUp; the open model is not moved or changed.

    Args:
        format: "png" (default) or "jpg" -- an image of the current view as it
                stands. Works on any model, saved or not.
                "skp" -- a copy of the model; the open model stays on its own
                file. Refused for a model that has never been saved: save it
                first, or export an image.
                "dae" -- COLLADA, a 3D model.
                "obj" -- SketchUp Pro only. Refused on Make, where the
                exporter hangs SketchUp instead of failing. Use dae there.
                "stl" -- disabled: on Make 2017 it hangs SketchUp without
                writing a file. Use File > Export in SketchUp instead.
        width, height: image size in pixels. png and jpg only.

    Returns {path, format}. A failure comes back with success false and the
    reason, as with every other tool.
    """
    args: Dict[str, Any] = {"format": format}
    if format.lower() in ("png", "jpg", "jpeg"):
        args["width"] = width
        args["height"] = height
    return _call(ctx, "export_scene", args, timeout=LONG_TIMEOUT)

@mcp.tool()
def create_finger_joint(
    ctx: Context,
    board1_id: int,
    board2_id: int,
    fingers: int = 5,
    across: Optional[str] = None,
    verbose: bool = False,
    all_instances: bool = False,
    make_unique: bool = False,
) -> str:
    """Cut a finger (box) joint between two boards.

    Position the two boards FIRST so their ends overlap by the depth of the
    joint -- that overlap is the joint, and everything else is derived from
    it. End to end and corners (box, drawer, frame) both work. One board
    passing through the other is rejected.

    Args:
        board1_id, board2_id: entityIDs of the two boards. board1 keeps the
                    first finger, board2 the next, alternating.
        fingers:    how many fingers across the joint (at least 2).
        across:     "x", "y" or "z" -- the axis the fingers alternate along.
                    Defaults to the wider of the two axes the boards do not
                    meet along, which is the board's width in normal use.
        verbose:    also return each board's full stats before and after.
        all_instances, make_unique: for a board that is one instance of a
                    shared component -- see cut_pocket.

    Works without SketchUp Pro: every cut is a profile pushed into a face.

    The two boards must together fill the overlap region exactly once, and
    that is checked before anything is committed -- so a joint that would
    leave a gap, cut the wrong board, or have the halves interpenetrate
    fails and leaves the model untouched rather than looking plausible.

    Returns each board's removed_cm3, manifold and volume_cm3.
    """
    args = {"board1_id": board1_id, "board2_id": board2_id, "fingers": fingers}
    if across is not None:
        args["across"] = across
    if verbose:
        args["verbose"] = True
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "create_finger_joint", args)


@mcp.tool()
def create_mortise_tenon(
    ctx: Context,
    mortise_id: int,
    tenon_id: int,
    width: Optional[float] = None,
    height: Optional[float] = None,
    across: Optional[str] = None,
    verbose: bool = False,
    all_instances: bool = False,
    make_unique: bool = False,
) -> str:
    """Cut a mortise and tenon joint between two boards.

    Position the two boards FIRST so the tenon board's end overlaps the
    mortise board by the depth of the joint. It can enter anywhere along the
    mortise board, such as a rail near the top of a post.

    Args:
        mortise_id: entityID of the board that gets the socket.
        tenon_id:   entityID of the board that keeps the stub. Its four
                    shoulders are cut away to leave the tenon.
        width:      tenon width in CENTIMETRES, across the joint's wider
                    axis. Defaults to half the joint's extent.
        height:     tenon thickness in CENTIMETRES. Defaults to a third of
                    the joint's extent, the usual rule of thumb.
        across:     "x", "y" or "z" -- which axis `width` is measured along.
        verbose:    also return each board's full stats before and after.
        all_instances, make_unique: for a board that is one instance of a
                    shared component -- see cut_pocket.

    Roles are bound to the ids you give, not to where the boards sit: the
    socket goes into mortise_id whichever side of the joint it is on.

    Works without SketchUp Pro. Verified before commit: the two boards must
    together fill the overlap exactly once, or nothing is changed.

    Returns each board's removed_cm3, manifold and volume_cm3.
    """
    args = {"mortise_id": mortise_id, "tenon_id": tenon_id}
    if width is not None:
        args["width"] = width
    if height is not None:
        args["height"] = height
    if across is not None:
        args["across"] = across
    if verbose:
        args["verbose"] = True
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "create_mortise_tenon", args)


@mcp.tool()
def create_dovetail(
    ctx: Context,
    tail_id: int,
    pin_id: int,
    tails: int = 2,
    angle: float = 10.0,
    across: Optional[str] = None,
    verbose: bool = False,
    all_instances: bool = False,
    make_unique: bool = False,
) -> str:
    """Cut a through dovetail joint between two boards.

    Position the two boards FIRST so their ends overlap by the depth of the
    joint -- for a through dovetail that overlap is the thickness of the
    mating board. End to end and corners (box, drawer) both work.

    Args:
        tail_id:  entityID of the board that keeps the tails. They flare
                  toward that board's own end, which is what stops the
                  joint pulling apart.
        pin_id:   entityID of the board that gets the matching sockets.
        tails:    how many tails (at least 1). Pins fall between them, with
                  a half pin at each edge.
        angle:    splay in DEGREES, 0 to 45. 10 is a common hardwood angle;
                  softwood is usually a little steeper.
        across:   "x", "y" or "z" -- the axis the tails are spaced along.
        verbose:  also return each board's full stats before and after.
        all_instances, make_unique: for a board that is one instance of a
                  shared component -- see cut_pocket.

    The taper lies in the plane of the boards' faces, so each cut is still
    a flat profile pushed through the thickness -- no SketchUp Pro needed.

    Verified before commit: the two boards must together fill the overlap
    exactly once, or the model is left untouched.

    Returns each board's removed_cm3, manifold and volume_cm3.
    """
    args = {"tail_id": tail_id, "pin_id": pin_id, "tails": tails, "angle": angle}
    if across is not None:
        args["across"] = across
    if verbose:
        args["verbose"] = True
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "create_dovetail", args)


@mcp.tool()
def create_dowel_joint(
    ctx: Context,
    board1_id: int,
    board2_id: int,
    count: int,
    diameter: float,
    depth_into_second: float,
    depth_into_first: Optional[float] = None,
    through_first: bool = False,
    across: Optional[str] = None,
    plug_diameter: Optional[float] = None,
    plug_depth: Optional[float] = None,
    verbose: bool = False,
    all_instances: bool = False,
    make_unique: bool = False,
) -> str:
    """Bore matching dowel holes in two butted boards and place a dowel in each.

    Position the two boards FIRST so they touch face to face -- typically
    board2's end against a face of board1 -- with no overlap and no gap.
    Unlike the cut joints, nothing is removed from where they meet. The
    dowels run square to the face they share.

    Args:
        board1_id:  entityID of the board bored from the shared face, either
                    right through or to depth_into_first.
        board2_id:  entityID of the board bored to depth_into_second.
        count:      how many dowels, spaced evenly across the joint.
        diameter:   dowel diameter in CENTIMETRES.
        depth_into_second: hole depth into board2, in CENTIMETRES.
        depth_into_first: hole depth into board1, in CENTIMETRES. Defaults to
                    the smaller of depth_into_second and two thirds of
                    board1's thickness along the dowels, to 0.1 mm. Not with
                    through_first.
        through_first: bore right through board1, so the dowel ends show
                    flush on its outer face.
        across:     "x", "y" or "z" -- the axis the dowels are spaced along.
                    Defaults to the wider of the two axes of the shared face;
                    they are centred on the other.
        plug_diameter, plug_depth: in CENTIMETRES, both or neither. Counterbore
                    board1's outer face over each blind dowel and fill it
                    with a flush plug. The plug must be wider than the dowel
                    and its counterbore must not reach the dowel hole. Not
                    with through_first.
        verbose:    also return each board's full stats before and after.
        all_instances, make_unique: for a board that is one instance of a
                    shared component -- see cut_pocket. all_instances is
                    refused for such a board: every copy would be bored but
                    only this joint doweled. It is accepted for boards inside
                    a repeated component, whose dowels repeat with it.

    The dowels are instances of one definition per size, named like
    "Dowel 8x40mm", so cut_list counts them and later joints reuse it.
    Plugs likewise, named like "Dowel plug 10x5mm", so they can be given a
    contrasting material and are listed apart.

    Works without SketchUp Pro. Verified before commit: each board loses
    exactly its holes and each dowel sits exactly in its pair, so the dowels
    and bored boards together come to the boards before. Otherwise nothing
    is changed.

    Returns the dowels' definition, length and ids, the plugs' definition
    and ids when asked for, and each board's removed_cm3, manifold and
    volume_cm3.
    """
    args: Dict[str, Any] = {
        "board1_id": board1_id,
        "board2_id": board2_id,
        "count": count,
        "diameter": diameter,
        "depth_into_second": depth_into_second,
    }
    if depth_into_first is not None:
        args["depth_into_first"] = depth_into_first
    if through_first:
        args["through_first"] = True
    if across is not None:
        args["across"] = across
    if plug_diameter is not None:
        args["plug_diameter"] = plug_diameter
    if plug_depth is not None:
        args["plug_depth"] = plug_depth
    if verbose:
        args["verbose"] = True
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "create_dowel_joint", args)

@mcp.tool()
def check_model(ctx: Context, limit: int = 50, max_faces: int = 4000,
                verbose: bool = False) -> str:
    """Find modelling faults that measure correctly but render wrongly.

    **coplanar overlaps** -- two faces on the same plane covering the same
    area. The depth buffer has no way to order them, so the surface flickers
    between its own colour and whatever is behind it as the camera moves.

    SketchUp merges coplanar faces automatically WITHIN one context, so this
    almost always happens ACROSS a container boundary: a wall inside a group,
    and a rectangle drawn later as loose geometry on top of it. Nothing warns
    you, and the model measures perfectly, so it shows up only as an artifact
    on screen.

    Fix by moving the stray geometry into the group -- cut it, double-click
    into the group, Edit > Paste In Place -- so SketchUp can merge it. Or
    delete whichever face is redundant. Do NOT nudge one face off the plane:
    that swaps a rendering artifact for two surfaces with a gap between them,
    which measures and exports wrongly and is invisible on screen.

    Glue-to components -- windows and doors stuck to a wall -- are MEANT to be
    coplanar with their host face, so those pairs are excluded and counted
    under by_design_ignored rather than reported. Acting on one would break a
    working window, and SketchUp snaps it back anyway.

    Parts that touch -- stacked posts, the mating faces of a joint -- leave
    two closed solids back to back on one plane. Each face is buried against
    the other solid, so nothing flickers; those pairs are counted under
    touching_ignored. Two solids overlapping flush, facing the same way, are
    still reported.

    **interpenetrations** -- closed parts that share volume, with or without
    a common face: a tenon running past the bottom of its mortise into the
    next part, parts placed through each other, a part duplicated in place.
    Parts inside assemblies are compared too; a part's own sub-containers,
    such as hardware set into a board, are not compared against it. Parts
    that only touch are not reported. overlap_cm is the extent of the
    evidence found, an approximation of the shared region. pairs_skipped
    counts overlapping pairs left unchecked when the work budget ran out;
    those are unknown, not clean.

    **open shells** -- groups of several faces that do not close into a solid.
    They report no volume and cannot take part in solid operations or export
    cleanly.

    Args:
        limit:     maximum findings to return per category.
        max_faces: stop after this many faces, for very large models.
        verbose:   always include the notes explaining each category. They
                   otherwise come only with a category that has findings.

    The overlap test samples points across the region where two faces' bounds
    meet; a point inside BOTH faces proves the same area is covered twice. It
    can miss a very thin sliver, so a clean result is good evidence rather
    than a proof.
    """
    args: Dict[str, Any] = {"limit": limit, "max_faces": max_faces}
    if verbose:
        args["verbose"] = True
    return _call(ctx, "check_model", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def array_copy(ctx: Context, id: int, count: int, offset: List[float],
               unglue: bool = False) -> str:
    """Repeat an entity along a vector -- slats, pickets, balusters, shelves.

    This repeats a FINISHED entity, whatever it is: a board with a dovetail
    already cut, a whole assembly, a component instance. Listing primitives
    out with create_components would mean rebuilding the joinery on every one.

    Args:
        id:     entityID of the entity to repeat.
        count:  total items in the finished array, INCLUDING the original --
                count 12 adds 11 copies.
        offset: [dx, dy, dz] in CENTIMETRES, the step from one item to the next.
        unglue: allow a glue-to component to leave its glue plane.

    Groups stay groups; component instances stay instances sharing their
    definition, so repeated parts made with create_component's component
    flag stay one part. For a grid, run it again on one of the resulting ids.

    Every copy's position is checked against where it should land before the
    operation is committed, so a wrong step -- or one applied in inches --
    fails rather than producing a plausible-looking array at the wrong pitch.

    Repeating a glue-to component -- a row of windows along a wall -- works as
    long as the step stays in the glue plane. A step that leaves it is refused
    before anything is created, since SketchUp would snap every copy back.
    """
    return _call(ctx, "array_copy",
                 {"id": id, "count": count, "offset": offset,
                  "unglue": unglue},
                 timeout=LONG_TIMEOUT)


@mcp.tool()
def place_instance(ctx: Context, definition: str, position: List[float],
                   rotation: List[float] = None, mirror: Optional[str] = None,
                   name: Optional[str] = None) -> str:
    """Place another instance of an existing component definition.

    For parts placed one by one rather than stepped along a line: a leg at
    each corner of a frame, a handed part mirrored to the other side, a rail
    turned 90 degrees. The new instance shares the definition, so a cut,
    chamfer or joint made on one is made on all of them -- pass all_instances
    to mean that, or make_unique to cut one.

    Args:
        definition: name or GUID of the definition, as list_definitions
                    reports it. Make one with create_component's component
                    flag.
        position:   [x, y, z] in CENTIMETRES where the instance's origin lands,
                    the position_cm that measure reports. create_component puts
                    a part's origin at its base corner.
        rotation:   [rx, ry, rz] in degrees, about X, then Y, then Z, through
                    that origin. Turning a part about its corner swings it
                    away from position: a 90 degree turn about Z puts a part
                    that ran along +X along +Y.
        mirror:     "x", "y" or "z": flip the part along its own axis, about
                    its origin, before rotating. Unturned, a part mirrored
                    along x runs from position towards -X, so position is its
                    far side.
        name:       optional name for the instance.

    Returns the new instance as measure reports it, plus manifold and
    volume_cm3. It takes no material; set_material colours it.
    """
    args: Dict[str, Any] = {"definition": definition, "position": position}
    if rotation is not None:
        args["rotation"] = rotation
    if mirror is not None:
        args["mirror"] = mirror
    if name is not None:
        args["name"] = name
    return _call(ctx, "place_instance", args)


@mcp.tool()
def add_reference_image(ctx: Context, path: str, width: float,
                        view: str = "front",
                        position: Optional[List[float]] = None,
                        name: Optional[str] = None) -> str:
    """Place a photo in the model, square-on to a view, to trace over.

    For recreating something from photos: put a front elevation behind the
    model and snapshot(view="front") shows the two in register. Works best
    with a photo taken close to square-on; a perspective photo won't line up
    with an orthographic view, so compare those with snapshot's compare_with.

    The photo goes in a locked group at the top level of the model, on a
    layer for its view: "Reference images: front", "Reference images: back"
    and so on. set_layer_visibility(view=...) hides that view's photos. It is
    not a part, so cut_list and check_model leave it out, but a snapshot
    framed on the whole model frames it too; zoom on the model's ids instead.

    Photos for opposite views -- front and back, left and right, top and
    bottom -- each end up between the model and the other's camera, and
    SketchUp draws an image's back face mirrored. So snapshot(view="back")
    shows the front photo, reversed, over the back one. Hide the opposite
    view's layer before rendering that view.

    Args:
        path:     absolute path to the image file, on the machine running
                  SketchUp: png, jpg, jpeg, bmp, tif or tga.
        width:    the image's width in CENTIMETRES. Height follows from its
                  aspect ratio. Scale it so a known length in the photo
                  measures true -- the overall width of the piece, say.
        view:     "front", "back", "left", "right", "top" or "bottom" -- the
                  snapshot view that sees it square-on and the right way
                  round.
        position: [x, y, z] in CENTIMETRES of the image's bottom-left corner,
                  as that view shows it. Put it behind the model from that
                  view -- for front, at a y past the model's back -- so the
                  model draws over it. Exactly on a face's plane the two
                  flicker against each other.
        name:     name for the group. Defaults to "Reference: <file name>".

    Returns the group's id and bounds, the image's size in cm and pixels, and
    whether its layer is visible.
    """
    args: Dict[str, Any] = {"path": path, "width": width, "view": view}
    if position is not None:
        args["position"] = position
    if name is not None:
        args["name"] = name
    return _call(ctx, "add_reference_image", args)


@mcp.tool()
def set_layer_visibility(ctx: Context, visible: bool, layer: Optional[str] = None,
                         view: Optional[str] = None) -> str:
    """Show or hide one layer, to take what is on it out of snapshots and exports.

    One undo step; inside batch or a transaction it joins theirs. An unknown
    name is refused with the model's layers listed, never created. Layer0 and
    the current layer can't be hidden, as in SketchUp's Layers dialog.

    Args:
        visible: true to show the layer, false to hide it.
        layer:   the layer's exact name.
        view:    instead of layer, the view whose add_reference_image photos
                 to show or hide: "front", "back", "left", "right", "top" or
                 "bottom". view="front" is layer="Reference images: front".

    Returns the layer, its visibility, whether this call changed it, and every
    layer's name and visibility.
    """
    args: Dict[str, Any] = {"visible": visible}
    if layer is not None:
        args["layer"] = layer
    if view is not None:
        args["view"] = view
    return _call(ctx, "set_layer_visibility", args)


@mcp.tool()
def create_components(ctx: Context, items: List[Dict[str, Any]]) -> str:
    """Create several primitives in one call and one undo step.

    A model is rarely one box. Building a run of parts a call at a time leaves
    a partial model behind when the fifth one is wrong, and a dozen entries in
    the undo history to unpick.

    Args:
        items: list of specs, each taking the same fields as create_component:
               {"type": "cube"|"cylinder"|"sphere"|"cone"|"frustum",
                "position": [x, y, z], "dimensions": [x, y, z],
                "top_diameter": a frustum's, in the same units,
                "top_dimensions": a tapered cube's [x, y] top, likewise,
                "units": "cm" (default) or "in", "name": optional,
                "component": optional, true to share a definition}

    Every item is validated before anything is built, and the whole run is one
    abortable operation -- so a bad spec anywhere means NOTHING is created,
    rather than a half-built assembly to clean up by hand.

    Returns each new id with its bounds and volume. Lengths are CENTIMETRES.

    For parts derived by computation rather than listed out, eval_ruby is
    still the tool -- it has a real loop.
    """
    return _call(ctx, "create_components", {"items": items}, timeout=LONG_TIMEOUT)


@mcp.tool()
def create_text(
    ctx: Context,
    text: str,
    position: List[float],
    facing: str = "+z",
    height: float = 5.0,
    depth: float = 0.3,
    sink: float = 0.05,
    font: str = "Arial",
    bold: bool = False,
    italic: bool = False,
    name: Optional[str] = None,
) -> str:
    """Create raised 3D lettering -- house numbers, signage, labels.

    SketchUp builds the glyph outlines, so these are real letterforms with
    curves and counters, not shapes approximated from points. Use this rather
    than cut_pocket for anything textual: a letter is not a prismatic profile
    you can write out as coordinates.

    Args:
        text:     the string to build.
        position: [x, y, z] in CENTIMETRES -- where the lettering is CENTRED
                  on the surface it sits on. It grows outward from there.
        facing:   "+x", "-x", "+y", "-y", "+z" or "-z" -- the direction the
                  lettering faces, meaning the side you read it from. To put
                  a number on a wall whose outer surface faces -x, pass "-x"
                  and a position on that wall.
        height:   cap height in centimetres.
        depth:    how far it stands proud of the surface, in centimetres.
        sink:     how far the BACK face is bedded into the surface, in
                  centimetres. Small on purpose: laid exactly flush, the
                  letter's back face is coplanar with the wall, which makes
                  the two flicker against each other as the camera moves.
                  0 restores the flush placement and that artifact.
        font:     font name. Falls back with an error if not installed.
        bold, italic: font styling.
        name:     name for the resulting group.

    Returns the new group's id, bounds, volume and face count. The lettering
    is a separate solid group sitting on the surface -- "stuck on" rather than
    carved in. Engraving instead needs solid_op, which requires Pro.

    The reading direction is derived from `facing`, so the text cannot come
    out mirrored. That matters because a mirrored glyph has identical bounds,
    volume and face count to a correct one -- only looking at it, or trusting
    this, will tell you.

    Works without SketchUp Pro.
    """
    args: Dict[str, Any] = {
        "text": text, "position": position, "facing": facing,
        "height": height, "depth": depth, "sink": sink, "font": font,
        "bold": bold, "italic": italic,
    }
    if name is not None:
        args["name"] = name
    return _call(ctx, "create_text", args)


# No return annotation: FastMCP would otherwise copy the text into a
# structured {"result": ...} block, encoding the value a second time.
@mcp.tool()
def eval_ruby(
    ctx: Context,
    code: str
):
    """Evaluate arbitrary Ruby code in SketchUp.

    Units: SketchUp works in INCHES internally, so raw Ruby here returns
    inches. The purpose-built tools use centimetres at their boundary. Use
    `.cm` / `.m` on numbers, or convert explicitly, to avoid mixing the two.

    Undo is NOT yours to drive from here. This code runs inside an open
    operation, so `Sketchup.undo` has nothing to act on and will appear to
    succeed while changing nothing. To undo, use the `undo_last` tool; to roll
    back an operation you opened yourself, use `transaction(action="abort")`.

    No dialogs. Code naming `Sketchup.file_new`, `Sketchup.open_file`,
    `UI.messagebox`, `UI.inputbox`, `UI.savepanel`, `UI.openpanel` or
    `UI.select_directory` is refused unrun: a modal blocks SketchUp until a
    person dismisses it, and from `UI.start_timer` it keeps coming back.
    For a fresh empty model use `new_model`; opening other documents is the
    user's job: ask them. Saving here leaves the model modified once this
    call's operation closes. Timers this code starts are stopped by
    `stop_timers`, and a one-shot one fires only once.

    Boolean/solid operations: prefer the `solid_op` tool. `Group#subtract`
    subtracts the RECEIVER from the ARGUMENT, which reads backwards, and both
    operands are consumed and replaced by a new group. Getting it wrong
    destroys the solid you meant to keep and returns something that looks
    valid. `Sketchup::Entities` has no `subtract` at all -- only groups and
    component instances do.

    Build scripts: `SU_MCP::Build` runs the tools' own geometry code, so a
    script needn't re-implement it. Lengths are cm, or mm with `units: "mm"`;
    parts are entities or entityIDs, and each call returns entities:
    `part(name, position, size, type:, top_diameter:, material:, component:)`,
    `bore(part, centre, normal, diameter, depth, through:)`, `pocket(part, points,
    depth)`, `mortise_tenon(mortise, tenon, width:, height:, across:)`,
    `dovetail(tail, pin, tails:, angle:, across:)`, `finger_joint(a, b,
    fingers:, across:)`, `instance(definition, position, rotation:, mirror:,
    name:)`. Each checks and refuses as its tool does, the calls join this
    operation, and a failed one undoes the whole script.

    Constants defined here do NOT leak between calls (each call gets its own
    module scope), and neither do local variables. Pass state via entityIDs.

    Returns the value itself: JSON for a Hash, Array, number, boolean or nil,
    and a String as-is, unquoted. A value JSON can't hold (NaN, say) comes
    back as its inspect string. Anything printed follows in a second block
    headed "stdout:".
    """
    try:
        result = get_sketchup_connection().send_command(
            method="tools/call",
            params={"name": "eval_ruby", "arguments": {"code": code}},
            request_id=ctx.request_id,
        )
    except Exception as e:
        logger.error(f"Error in eval_ruby: {str(e)}")
        return json.dumps({"success": False, "error": str(e)})

    structured = result.get("structured") or {}
    text = _eval_text(structured)
    stdout = structured.get("stdout")
    return [text, "stdout:\n" + stdout] if stdout else text


def _eval_text(structured: Dict[str, Any]) -> str:
    """eval_ruby's value as the text a caller reads, encoded once.

    This was JSON inside a JSON string inside the MCP text, with inspect
    repeating the value, so a short string cost about four times its size in
    escapes.
    """
    if "inspect" in structured:
        return structured["inspect"]
    value = structured.get("value")
    # An empty string read as "completed with no output", the same as nil.
    if isinstance(value, str) and value:
        return value
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


@mcp.tool()
def run_script(
    ctx: Context,
    path: str = "",
    clear: bool = False,
    timeout_s: float = 120,
    then: Optional[List[str]] = None,
    result_of: Optional[str] = None,
) -> str:
    """Run a Ruby build script file in SketchUp as one undo step.

    The edit-rebuild loop for a parametric model: edit the file, run it again.
    It runs as eval_ruby code does, in its own scope, where `SU_MCP::Build`
    makes parts, bores and joints; raw Ruby works in inches.

    The script is one operation: it is kept if the script finishes, and undone
    entirely if it raises or runs past timeout_s. A failure reports the error
    class, message and the frames inside the script's own file, as
    `path:line`. A script that names a dialog call is refused unrun, as in
    eval_ruby.

    Args:
        path: The script's absolute path, as SketchUp's machine sees it.
        clear: Erase the whole model, and purge the definitions only it used,
            before running. Part of the same operation, so a failed run
            leaves the model as it was.
        timeout_s: Stop the script, and undo it, after this many seconds.
        then: Checks to run after a successful build, with their defaults:
            "cut_list" and/or "check_model". Their results come back under
            `then`.
        result_of: A run_id. Returns that run's record instead of running
            anything: status ("succeeded" or "failed") and its result or
            error. For a run whose reply was lost, such as one that outlasted
            the connection.

    Returns run_id, elapsed_s, entities (top level), parts, non_solid (how
    many parts aren't solid, and which, as non_solid_parts), bounds_mm of
    every face, and stdout if the script printed anything. If the reply
    doesn't arrive in time, the error gives the run_id to fetch it with.
    Not available inside batch.
    """
    if result_of is not None:
        return _call(ctx, "run_script", {"result_of": result_of}, timeout=LONG_TIMEOUT)

    run_id = uuid.uuid4().hex[:12]
    args: Dict[str, Any] = {"path": path, "clear": clear, "timeout_s": timeout_s,
                            "run_id": run_id}
    if then:
        args["then"] = then
    # Longer than the extension allows the run and its checks, so its own
    # time limit answers first. Never sent twice: a run that outlasts this may
    # still be going, and a second would run it again.
    out = _call(ctx, "run_script", args, timeout=timeout_s + (330 if then else 60), resend=False)
    reply = json.loads(out)
    if reply.get("kind") == "transport" and reply.get("sent"):
        reply["error"] += (
            f" The run may still be going in SketchUp, so don't start it again: "
            f"fetch its result with run_script(result_of=\"{run_id}\"), which "
            f"answers once SketchUp is free."
        )
        reply["run_id"] = run_id
        return json.dumps(reply)
    # SketchUp's own request time limit answers without the run_id.
    if reply.get("kind") == "ruby_error" and reply.get("code") == ERR_TIMEOUT:
        reply["error"] += f" Its record: run_script(result_of=\"{run_id}\")."
        return json.dumps(reply)
    return out

# ──────────────────────────────────────────────────────────────────────────
# Phase B + C: new tools (batch, undo_last, measure, snapshot,
# list_definitions, list_instances, select, units_info, transaction)
# ──────────────────────────────────────────────────────────────────────────

def _text_of(result: Dict[str, Any]) -> str:
    """Extract the text payload from a SketchUp tool-call response."""
    content = result.get("content")
    if isinstance(content, list) and content:
        item = content[0]
        if isinstance(item, dict):
            return item.get("text", "")
    return ""


def _call(ctx: Context, tool: str, args: Optional[Dict[str, Any]] = None,
          timeout: Optional[float] = None, resend: bool = True) -> str:
    """Low-level call helper: returns JSON string of the tool response."""
    try:
        conn = get_sketchup_connection()
        result = conn.send_command(
            method="tools/call",
            params={"name": tool, "arguments": args or {}},
            request_id=ctx.request_id,
            timeout=timeout,
            resend=resend,
        )
        # Prefer the structured payload if present, else the text.
        structured = result.get("structured")
        if structured is not None:
            return json.dumps({"success": True, "result": structured},
                              separators=(",", ":"), ensure_ascii=False)
        text = _text_of(result)
        return json.dumps({"success": True, "result": text})
    except SketchupServerNotRunningError as e:
        logger.error(str(e))
        return json.dumps({"success": False, "error": str(e), "kind": "server_not_running"})
    except SketchupIncompatibleError as e:
        logger.error(str(e))
        return json.dumps({"success": False, "error": str(e), "kind": "incompatible"})
    except SketchupRubyError as e:
        logger.error("Ruby error: %s", e)
        kind = "model_changed" if e.code == ERR_MODEL_CHANGED else "ruby_error"
        return json.dumps({"success": False, "error": str(e), "kind": kind,
                           "backtrace": e.backtrace, "code": e.code})
    except (SketchupTimeoutError, SketchupTransportError) as e:
        logger.error("Transport: %s", e)
        return json.dumps({"success": False, "error": str(e), "kind": "transport",
                           "sent": getattr(e, "sent", False)})
    except Exception as e:
        logger.exception("Unexpected error in %s", tool)
        return json.dumps({"success": False, "error": str(e), "kind": "unexpected"})


@mcp.tool()
def batch(ctx: Context, calls: List[Dict[str, Any]],
          wrap_undo: bool = True, undo_name: str = "MCP batch",
          stop_on_error: bool = True) -> str:
    """Run multiple tool calls as one undo-wrapped transaction.

    SketchUp can't roll back one call on its own, so a call that fails after
    changing the model (a cut, solid_op, eval_ruby) aborts the whole batch,
    even with stop_on_error False. Inside a transaction it joins it, and such
    a failure aborts the transaction.

    Args:
        calls: List of {"tool": "<name>", "args": {...}} objects.
        wrap_undo: Wrap the whole batch in start_operation/commit_operation.
        undo_name: Label for the undo history entry.
        stop_on_error: If True, abort the whole batch on first failure.

    Each entry in results carries the call's result as that tool returns it.
    """
    return _call(ctx, "batch",
                 {"calls": calls, "wrap_undo": wrap_undo,
                  "undo_name": undo_name, "stop_on_error": stop_on_error},
                 timeout=LONG_TIMEOUT)


@mcp.tool()
def undo_last(ctx: Context, steps: int = 1) -> str:
    """Undo the last N operations on the active model."""
    return _call(ctx, "undo_last", {"steps": steps})


@mcp.tool()
def measure(ctx: Context, id: int) -> str:
    """Return bounds (cm), position, material, and class for an entity by id.

    Groups and components also get manifold and volume_cm3, as the editing
    tools return them.
    """
    return _call(ctx, "measure", {"id": id})


@mcp.tool()
def snapshot(ctx: Context, width: int = 1600, height: int = 1000,
             view: Optional[str] = None,
             zoom: Optional[Union[str, List[int]]] = None,
             camera: Optional[Dict[str, Any]] = None,
             antialias: bool = True, path: Optional[str] = None,
             compression: float = 0.9, as_image: bool = True,
             compare_with: Optional[str] = None):
    """Render the active view and return the image.

    Look at the result. Geometry that is wrong -- mirrored, inside out, built
    downward, in the wrong place -- routinely returns numbers that look right,
    and rendering is the cheapest way to catch it.

    Args:
        width, height: Output pixel dimensions. Smaller is cheaper to send;
                       around 1000x700 is plenty to inspect a model.
        view: "iso", "front", "back", "left", "right", "top" or "bottom".
              Points the camera for you -- no eye/target maths -- and frames
              the shot on zoom, or everything visible. Front looks along +Y;
              iso is from front-right, above, in perspective; the others are
              orthographic, so they measure true.
        zoom: "extents" (everything visible), "selection", or a list of entity ids
              to fill the frame with. Works with view, camera, or on its own.
              Whenever view or zoom is given, the user's camera is put back
              after the render.
        camera: Optional {eye: [x,y,z], target: [x,y,z], up: [x,y,z],
                          perspective: bool, fov: float}. Lengths in CM.
                For a custom angle; not with view. Left set after the render.
        antialias: Enable 2x AA.
        path: Destination path (default: temp file). Missing folders are created.
        compression: PNG compression 0..1.
        as_image: Return the render itself, plus JSON metadata. Set false for
                  just the path -- useful when writing a file for a human.
        compare_with: absolute path to a reference photo (png, jpg, gif or
                  webp, under 3.75 MB) to return beside the render: render
                  first, then the photo. Match width and height to the
                  photo's aspect so the two frame alike.
    """
    if compare_with is not None:
        # Checked before rendering, so a wrong path costs no render.
        photo = os.path.abspath(os.path.expanduser(compare_with))
        problem = None
        if not os.path.isfile(photo):
            problem = f"no file at {photo}"
        elif os.path.splitext(photo)[1].lower() not in COMPARE_FORMATS:
            problem = f"it must be a {', '.join(COMPARE_FORMATS)} image"
        elif os.path.getsize(photo) > MAX_COMPARE_BYTES:
            problem = ("it is over 3.75 MB, too large to attach as an image; "
                       "save a smaller copy")
        elif not as_image:
            problem = "it returns images, so it can't be used with as_image false"
        if problem:
            return json.dumps({"success": False,
                               "error": f"compare_with: {problem}"})

    args: Dict[str, Any] = {
        "width": width, "height": height,
        "antialias": antialias, "compression": compression,
    }
    if view is not None:
        args["view"] = view
    if zoom is not None:
        args["zoom"] = zoom
    if camera is not None:
        args["camera"] = camera
    if path is not None:
        args["path"] = path
    result = _call(ctx, "snapshot", args, timeout=LONG_TIMEOUT)

    if not as_image:
        return result

    # Returning the render itself, not just where it was written. Modelling is
    # verified by looking, and a path costs the caller an extra read -- or,
    # worse, gets taken on trust. The JSON still rides along as a text block,
    # so anything parsing the path keeps working.
    try:
        rendered = json.loads(result).get("result", {}).get("path")
        if rendered and os.path.isfile(rendered):
            if compare_with is not None:
                return [Image(path=rendered), Image(path=photo), result]
            return [Image(path=rendered), result]
    except (ValueError, TypeError, OSError) as e:
        logger.warning(f"snapshot: returning path only, could not attach image: {e}")
    return result


# The image types an MCP client can show, and the largest file whose base64
# stays under 5 MB, the most Claude's API takes for one image.
COMPARE_FORMATS = (".png", ".jpg", ".jpeg", ".gif", ".webp")
MAX_COMPARE_BYTES = 3_750_000


@mcp.tool()
def match_camera(points: List[Dict[str, Any]], image_width: float,
                 image_height: float) -> str:
    """Solve the camera a photo was taken from, to snapshot the model alike.

    Instead of finding the angle by trial and error, mark points you can see
    in both: a corner in the photo, and where that corner is in the model.
    Pass the result's camera to snapshot(camera=..., width, height from
    snapshot_size, compare_with=<the photo>) and check the two line up.

    Assumes a level, uncropped photo: up is +Z and the lens centre is the
    image centre. A tilted or cropped photo shows as a large error, not a
    wrong answer stated confidently. Nothing in the model changes.

    Args:
        points: [{pixel: [x, y], model: [x, y, z]}, ...]. pixel counts from
                the photo's top-left corner, y down; model is in CM. At least
                3; with exactly 3 the fit is always exact and proves nothing,
                so mark 4 or more, spread across the photo and at different
                depths, not all on one line.
        image_width, image_height: the photo's size in pixels, the space the
                pixel positions are in.

    Returns camera {eye, target, up, perspective, fov}, the reprojection
    error in pixels (rms_error_px, max_error_px, point_errors_px in the
    order given), snapshot_size, alternatives (other cameras that fit about
    as well) and warnings. Trust it only when the errors are a few pixels.
    A large error on one point usually means that point is mismarked.
    """
    from .camera_match import match_camera as solve
    try:
        result = solve(points, image_width, image_height)
    except ValueError as e:
        return json.dumps({"success": False, "error": f"match_camera: {e}"})
    return json.dumps({"success": True, "result": result}, separators=(",", ":"))


@mcp.tool()
def list_definitions(ctx: Context, name_match: Optional[str] = None,
                     include_bounds: bool = True) -> str:
    """List all component definitions in the active model.

    Groups and images have definitions too, and are listed with
    is_component false.

    Args:
        name_match: Case-insensitive regex to filter by name.
        include_bounds: Include per-definition bounds in cm.
    """
    args: Dict[str, Any] = {"include_bounds": include_bounds}
    if name_match is not None:
        args["name_match"] = name_match
    return _call(ctx, "list_definitions", args)


@mcp.tool()
def list_instances(ctx: Context, definition_name: Optional[str] = None,
                   limit: int = 500,
                   bounds: Optional[Dict[str, List[float]]] = None) -> str:
    """List instances (components + groups) in the active model.

    Args:
        definition_name: Exact definition/group name filter.
        limit: Max entries to return.
        bounds: Optional {"min":[x,y,z], "max":[x,y,z]} bbox filter in centimetres.
            Both corners are required.
    """
    args: Dict[str, Any] = {"limit": limit}
    if definition_name is not None:
        args["definition_name"] = definition_name
    if bounds is not None:
        args["bounds"] = bounds
    return _call(ctx, "list_instances", args)


@mcp.tool()
def cut_list(ctx: Context, container_id: Optional[int] = None,
             units: str = "mm", axes: str = "part", format: str = "json",
             stock_lengths: Optional[List[float]] = None,
             kerf: Optional[float] = None) -> str:
    """List the parts in the model with their sizes, as a woodworker writes them,
    and the timber to buy for them.

    A part is a group or component instance with faces of its own. Assemblies
    -- containers holding only other containers -- are walked through, not
    listed. Parts with the same name, material and size share one row, with
    dimensions largest first: "12 × Slat: 758 × 90 × 20 mm (Oak)". A part that
    isn't a closed solid -- a flat figure, an open shell -- goes in not_solid
    instead, and is left out of part_count and the stock.

    Args:
        container_id: entityID of an assembly (or a single part) to list.
                      Omit for the whole model.
        units:        "mm" (default), "cm" or "in". Rows round to 0.1 mm,
                      0.01 cm or 0.001 in.
        axes:         "part" (default) measures each part along its own axes,
                      so a rotated board still reads as its length, width and
                      thickness. "world" measures it as it sits, which a
                      rotation inflates.
        format:       "json" (default), "markdown" or "csv". Markdown and CSV
                      return the parts, not_solid, stock and cutting plan as
                      one `text` to paste into a design record or
                      spreadsheet, without the ids.
        stock_lengths: lengths the timber is sold in, in `units`, e.g.
                      [2400, 3000, 3600, 4800]; at most 20. Adds a cutting
                      plan per section.
        kerf:         saw kerf in `units`, charged between pieces. Default 0.
                      Needs stock_lengths.

    Each row carries quantity, name, length, width, thickness, material and
    the ids of its parts. A part painted in more than one material reports
    "mixed". loose_faces counts faces outside any group at the top, which
    belong to no part.

    stock groups the rows by section (width × thickness) and material, with
    pieces, total_length and linear_m. With stock_lengths, each section adds a
    first-fit plan: buy (count per stock length), boards (the cuts on each,
    and the offcut), waste and waste_percent (kerf and offcuts, against what
    is bought), and too_long for pieces longer than any stock length.
    """
    args: Dict[str, Any] = {"units": units, "axes": axes, "format": format}
    if container_id is not None:
        args["container_id"] = container_id
    if stock_lengths is not None:
        args["stock_lengths"] = stock_lengths
    if kerf is not None:
        args["kerf"] = kerf
    return _call(ctx, "cut_list", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def compare_skp(ctx: Context, path: str, container_id: Optional[int] = None) -> str:
    """Check that the open model still matches a saved .skp, without opening it.

    For a build script and the .skp it produced: proves the script still
    reproduces the file. Opening the .skp would replace the open model and can
    raise a save prompt that blocks every tool, so the file is read in as a
    definition instead, compared, and removed again.

    Args:
        path:         absolute path to the .skp, on the machine running SketchUp.
                      It must be saved in SketchUp 2017 format or older.
                      It may be the open model's own file, as just saved.
        container_id: compare only this group or component (as one top-level
                      entity) against the whole file. Omit for the whole model.

    Compares group, instance and face counts, overall bounds in mm, and the
    cut_list rows (part axes, mm). match is true only when all agree.
    parts.only_in_model / only_in_file / quantity_differs name what changed,
    with the model's ids. cleanup reports what was removed after the check;
    anything in left_in_model is still in the model's definitions.
    """
    args: Dict[str, Any] = {"path": path}
    if container_id is not None:
        args["container_id"] = container_id
    return _call(ctx, "compare_skp", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def new_model(ctx: Context, unsaved: Optional[str] = None) -> str:
    """Replace the open model with a fresh one from the default template, never prompting.

    `Sketchup.file_new` asks "Save changes?" on a modified model and blocks
    every tool until someone answers. A model saved from eval_ruby counts as
    modified again once eval_ruby's operation closes, so save through this
    tool instead. Windows only; refused inside batch or a transaction.

    Args:
        unsaved: what to do with unsaved changes. "save" saves the model to
                 its own file first (refused for a never-saved model);
                 "discard" drops them. Omitted, a modified model is refused
                 and nothing happens.

    Returns previous_path, saved, discarded, the template used, and the new
    model's entity count.
    """
    args: Dict[str, Any] = {}
    if unsaved is not None:
        args["unsaved"] = unsaved
    return _call(ctx, "new_model", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def stop_timers(ctx: Context) -> str:
    """Stop every UI timer started by eval_ruby or run_script code.

    For a timer that keeps firing, a repeating one or one whose block raises
    a dialog. Other extensions' timers and the server's own are untouched.
    One-shot timers from that code already stop themselves as they fire.
    Returns the ids stopped.
    """
    return _call(ctx, "stop_timers")


@mcp.tool()
def select(ctx: Context, ids: List[int]) -> str:
    """Replace the current SketchUp selection with the given entity IDs."""
    return _call(ctx, "select", {"ids": ids})


@mcp.tool()
def units_info(ctx: Context) -> str:
    """Return model length unit and conversion factors."""
    return _call(ctx, "units_info")


@mcp.tool()
def transaction(ctx: Context, action: str, name: str = "MCP transaction",
                disable_ui: bool = True) -> str:
    """Explicit undo-transaction control.

    Transactions don't nest, and can't run inside batch. Tools called while
    one is open join it. One that fails after changing the model aborts the
    transaction and says so, and a later commit is refused.

    Args:
        action: 'start', 'commit', or 'abort'.
        name: Undo label (start only).
        disable_ui: Disable UI refresh during operation (start only).
    """
    return _call(ctx, "transaction",
                 {"action": action, "name": name, "disable_ui": disable_ui})


@mcp.tool()
def cut_pocket(ctx: Context, id: int, points: List[List[float]], depth: float,
               all_instances: bool = False, make_unique: bool = False) -> str:
    """Cut a pocket into a solid by drawing a profile on a face and pushing inward.

    This is the way to remove material WITHOUT SketchUp Pro. Solid operations
    (solid_op) are Pro-only, but most real cuts -- mortises, notches, rebates,
    slots, holes -- are just a flat profile extruded into a face, which is
    exactly what push/pull does, on every SketchUp edition.

    Prefer this over solid_op whenever the cut is prismatic. It is simpler, it
    does not consume and replace the solid, and it works for Make users.

    Args:
        id:     entityID of the solid to cut.
        points: the profile, as [[x,y,z], ...] in CENTIMETRES. Must be coplanar
                and lie on one face of the solid. Order around the outline.
        depth:  how far to cut in, in centimetres. Always positive -- the
                inward direction is worked out from the geometry.
        all_instances: the solid is one instance of a component, or sits
                inside a component placed more than once, and every copy
                should be cut. The result then gives the number of copies in
                instances_affected, the solid's fellow instances in
                instance_ids, and the repeated enclosing components in
                shared_parents.
        make_unique: give this instance its own definition first, so only it
                is cut. The result names the new definition in made_unique.

    A component's instances share one definition, so cutting one cuts them
    all. That is refused unless all_instances or make_unique says which was
    meant. A copied group is always made unique, as SketchUp does by hand.
    A part inside a component placed more than once -- a door in a cabinet
    placed twice -- is in every copy, and make_unique can't split the
    enclosing component, so only all_instances lets that edit through.

    Unlike solid_op the solid keeps its entityID. Returns how much material was
    removed, and fails loudly if the cut removed nothing or left the solid
    non-manifold, rather than leaving you with a plausible-looking wrong shape.

    For cuts that genuinely need boolean geometry -- an arbitrary solid as the
    cutter, angled or curved intersections -- use solid_op, which needs Pro.
    """
    args = {"id": id, "points": points, "depth": depth}
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "cut_pocket", args)


@mcp.tool()
def cut_groove(ctx: Context, id: int, face: str, along: str, offset: float,
               width: float, depth: float, from_edge: Optional[str] = None,
               start: Optional[float] = None, end: Optional[float] = None,
               all_instances: bool = False, make_unique: bool = False) -> str:
    """Cut a groove (dado, housing, panel groove) into one face of a part.

    The profile is worked out from the part's bounds and cut by cut_pocket, so
    no coordinates are needed and it works on Make.

    Args:
        id:        entityID of the part (a group or component instance).
        face:      the face to cut into: "+x", "-x", "+y", "-y", "+z" or "-z".
        along:     the axis the groove runs along, "x", "y" or "z" -- one of
                   the two lying in the face.
        offset:    distance in CENTIMETRES from from_edge to the near side of
                   the groove.
        width:     width of the groove across the face, in centimetres.
        depth:     how far it cuts in from the face, in centimetres.
        from_edge: the side of the face offset is measured from: the third
                   axis, signed, e.g. "-y" or "+y" for a groove on "+z" running
                   along "x". Defaults to the negative side.
        start, end: for a stopped groove, where it starts and ends, in
                   centimetres from the negative end of the part along `along`.
                   Default: the full length.
        all_instances, make_unique: for one instance of a shared component --
                   see cut_pocket.

    The part must be square to the world axes. The result is cut_pocket's,
    plus profile_cm, the rectangle that was cut.
    """
    args = {"id": id, "face": face, "along": along, "offset": offset,
            "width": width, "depth": depth}
    if from_edge is not None:
        args["from_edge"] = from_edge
    if start is not None:
        args["start"] = start
    if end is not None:
        args["end"] = end
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "cut_groove", args)


@mcp.tool()
def cut_rebate(ctx: Context, id: int, face: str, edge: str, width: float,
               depth: float, start: Optional[float] = None,
               end: Optional[float] = None, all_instances: bool = False,
               make_unique: bool = False) -> str:
    """Cut a rebate (rabbet) along an edge of a part.

    Args:
        id:    entityID of the part (a group or component instance).
        face:  the face the rebate is cut down into: "+x", "-x", "+y", "-y",
               "+z" or "-z". depth is measured square to it.
        edge:  which edge of that face it runs along, named by the side it is
               on, e.g. "+y" for the back edge of a "+x" face. It runs along
               the remaining axis.
        width: how far the rebate reaches in from the edge across the face, in
               CENTIMETRES.
        depth: how far it cuts down from the face, in centimetres.
        start, end: for a stopped rebate, where it starts and ends, in
               centimetres from the negative end of the part along the run.
               Default: the full length.
        all_instances, make_unique: for one instance of a shared component --
               see cut_pocket.

    The same as cut_groove at offset 0 from the edge, with the same limits.
    """
    args = {"id": id, "face": face, "edge": edge, "width": width, "depth": depth}
    if start is not None:
        args["start"] = start
    if end is not None:
        args["end"] = end
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "cut_rebate", args)


@mcp.tool()
def cut_hole(ctx: Context, id: int, centre: List[float], normal: List[float],
             diameter: float, depth: Optional[float] = None, through: bool = False,
             segments: Optional[int] = None, all_instances: bool = False,
             make_unique: bool = False) -> str:
    """Bore a round hole -- dowel, peg, bolt, cable -- into a face of a part.

    No ring of points to work out: the circle is drawn on the face and cut by
    cut_pocket, so it works on Make.

    Args:
        id:       entityID of the part (a group or component instance).
        centre:   the hole's centre [x, y, z] in CENTIMETRES, world space, on
                  the face to bore into.
        normal:   that face's normal, e.g. [0, 0, 1] for a top face. Its sign
                  doesn't matter: the hole always goes into the part.
        diameter: in centimetres.
        depth:    how far in, in centimetres. Must stop short of the far side.
        through:  bore right through to the far side instead of to a depth,
                  which must then be a parallel face the circle lies wholly on.
        segments: sides of the polygon the circle is drawn as. Default 24.
        all_instances, make_unique: for one instance of a shared component --
                  see cut_pocket.

    Refused, with nothing cut, when the circle isn't wholly on one face --
    running off its edge into a rounded corner or past a step -- naming the
    face and how far it overhangs. The result is cut_pocket's (removed_cm3,
    instances_affected), plus centre_cm, diameter_cm and through.
    """
    args = {"id": id, "centre": centre, "normal": normal, "diameter": diameter}
    if depth is not None:
        args["depth"] = depth
    if through:
        args["through"] = True
    if segments is not None:
        args["segments"] = segments
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "cut_hole", args)


def _shared_edit_args(args: dict, all_instances: bool, make_unique: bool) -> None:
    if all_instances:
        args["all_instances"] = True
    if make_unique:
        args["make_unique"] = True


@mcp.tool()
def chamfer_edges(ctx: Context, id: int, edges: List[List[List[float]]],
                  distance: float, all_instances: bool = False,
                  make_unique: bool = False) -> str:
    """Bevel edges of a solid, the same distance back along each face.

    Args:
        id:       entityID of the solid (a group or component instance).
        edges:    the edges to bevel, each [[x, y, z], [x, y, z]] -- its two end
                  points in CENTIMETRES, world space, as measure's bounds give
                  the corners. Edges that meet end to end are swept as one run,
                  so a corner between them mitres cleanly: pass all four top
                  edges of a board together to bevel round it.
        distance: how far the bevel runs along each face, in centimetres.
        all_instances, make_unique: for one instance of a shared component --
                  see cut_pocket.

    Draws the profile on the face at the end of the edge and runs Follow Me
    along it, as you would by hand. Only straight edges of box-like parts --
    each edge ending at a face square to it. Anything else, an inside corner,
    or a bevel wider than a face is refused. A result that is not a smaller
    solid is rolled back.
    """
    args = {"id": id, "edges": edges, "distance": distance}
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "chamfer_edges", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def fillet_edges(ctx: Context, id: int, edges: List[List[List[float]]],
                 radius: float, segments: int = 8, all_instances: bool = False,
                 make_unique: bool = False) -> str:
    """Round edges of a solid.

    Args:
        id:       entityID of the solid (a group or component instance).
        edges:    the edges to round, each [[x, y, z], [x, y, z]] in
                  CENTIMETRES, world space. Edges that meet end to end are
                  swept as one run, so the corner between them is rounded too.
        radius:   radius of the round, in centimetres.
        segments: straight segments in the quarter circle (2-48).
        all_instances, make_unique: for one instance of a shared component --
                  see cut_pocket.

    Same method and limits as chamfer_edges, and the two faces at each edge
    must meet at a right angle.
    """
    args = {"id": id, "edges": edges, "radius": radius, "segments": segments}
    _shared_edit_args(args, all_instances, make_unique)
    return _call(ctx, "fillet_edges", args, timeout=LONG_TIMEOUT)


@mcp.tool()
def solid_op(ctx: Context, operation: str, target_id: int, tool_id: int,
             keep_tool: bool = False) -> str:
    """Boolean (solid) operation between two solids: subtract, union, intersect.

    Prefer this over calling .subtract/.union/.intersect yourself in eval_ruby.
    SketchUp's Group#subtract subtracts the RECEIVER from the ARGUMENT, which
    reads backwards, and getting it wrong destroys the solid you meant to keep
    while returning a plausible-looking result. This names operands by role and
    verifies the outcome.

    Args:
        operation: "subtract", "union" or "intersect".
                   ("difference"/"intersection" are accepted as aliases.)
        target_id: entityID of the solid to KEEP and modify.
        tool_id:   entityID of the solid doing the cutting.
        keep_tool: leave the tool solid in the model (it is consumed otherwise).

    Both operands must be manifold solids (groups or component instances), and
    both are consumed: a NEW group is returned, so use the returned id
    afterwards rather than target_id.

    Returns before/after volume, face count, bounds and manifold state for the
    target, so a destroyed or inverted result is visible rather than silent.
    Lengths are centimetres, volumes cubic centimetres.

    Requires SketchUp Pro -- solid operations are absent on Make. Check
    ping()["capabilities"]["solid_tools"] first.
    """
    return _call(ctx, "boolean_operation", {
        "operation": operation,
        "target_id": target_id,
        "tool_id": tool_id,
        "keep_tool": keep_tool,
    })


@mcp.tool()
def ping(ctx: Context) -> str:
    """Cheap health check: returns server version, timestamp and the active model."""
    return _call(ctx, "ping")


@mcp.tool()
def use_active_model(ctx: Context) -> str:
    """Work on whichever model is active in SketchUp now.

    Every tool call is refused when the active model isn't the one this
    session started on, as SketchUp acts on whichever model's window has
    focus. Call this only after the user says they want to work on the newly
    active model, never just to get past a refusal.

    Returns the model now worked on: its title, path and guid.
    """
    try:
        model = get_sketchup_connection().use_active_model()
    except SketchupError as e:
        return json.dumps({"success": False, "error": str(e)})
    return json.dumps({"success": True, "result": model})


def main():
    try:
        mcp.run()
    except KeyboardInterrupt:
        # Running this by hand to check connectivity is a documented workflow,
        # and Ctrl+C is how you end it. Without this, the interrupt unwinds
        # through anyio and asyncio and prints ~60 lines of traceback, which
        # reads as a crash rather than a normal exit.
        logger.info("Interrupted, shutting down")
        return 0


if __name__ == "__main__":
    main()