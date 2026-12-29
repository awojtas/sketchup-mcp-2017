#!/usr/bin/env python3
"""Check that the client pins the model it started on (#147).

On Windows SketchUp acts on whichever model's window has focus, so a call
meant for one model could edit another. The client pins the model from its
first reply and sends its key with every call; the extension refuses a call
when another model is active.

Needs no SketchUp -- a fake extension answers on a loopback port.

    python tests/test_model_pin.py
"""

import json
import socket
import sys
import threading
from types import SimpleNamespace

from sketchup_mcp import server as client

failures = []


def check(label, ok, detail=""):
    print(("  PASS  " if ok else "  FAIL  ") + label + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


def model(title):
    return {"key": f"k-{title}", "guid": f"g-{title}", "title": title, "path": f"C:/m/{title}.skp"}


class FakeExtension:
    """Reports `active` on every reply and refuses a call expecting another."""

    def __init__(self):
        self.active = model("bench")
        self.requests = []
        self.ran = []
        self.conns = []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            self.conns.append(conn)
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        try:
            for line in conn.makefile("r"):
                request = json.loads(line)
                name = request["params"]["name"]
                args = dict(request["params"]["arguments"])
                self.requests.append((name, dict(args)))
                expected = args.pop("expect_model", None)
                if expected is not None and expected != self.active["key"]:
                    reply = {"jsonrpc": "2.0", "id": request["id"],
                             "error": {"code": client.ERR_MODEL_CHANGED,
                                       "message": f"The active model is now {self.active['title']}"}}
                else:
                    self.ran.append(name)
                    structured = ({"protocol": client.PROTOCOL, "version": "test", "model": self.active}
                                  if name == "ping" else {"done": name})
                    reply = {"jsonrpc": "2.0", "id": request["id"],
                             "result": {"structured": structured, "model": self.active}}
                conn.sendall((json.dumps(reply) + "\n").encode())
        except OSError:
            pass

    def drop_clients(self):
        for conn in self.conns:
            conn.shutdown(socket.SHUT_RDWR)
        self.conns.clear()


def main():
    extension = FakeExtension()
    connection = client.SketchupConnection(host="127.0.0.1", port=extension.port)
    client._sketchup_connection = connection
    ctx = SimpleNamespace(request_id=None)

    def call(tool, args=None):
        return json.loads(client._call(ctx, tool, args))

    print("the first call pins the model it finds")
    args = {"id": 7}
    result = call("measure", args)
    check("runs", result["success"], str(result))
    check("pinned to it", connection.pinned_model == model("bench"), str(connection.pinned_model))
    name, sent = extension.requests[-1]
    check("even the first tool call carries its key",
          name == "measure" and sent == {"id": 7, "expect_model": "k-bench"}, str(extension.requests))
    check("the caller's arguments are left alone", args == {"id": 7}, str(args))
    call("ping")
    check("ping carries no key", extension.requests[-1] == ("ping", {}), str(extension.requests[-1]))

    print("\nanother model's window comes to the front")
    extension.active = model("teak-sofa")
    extension.ran.clear()
    result = call("set_material", {"id": 7, "material": "red"})
    check("refused", not result["success"] and result["kind"] == "model_changed", str(result))
    check("nothing ran", extension.ran == [], str(extension.ran))
    check("still pinned to the first", connection.pinned_model["key"] == "k-bench")
    check("a ping doesn't move the pin",
          call("ping")["success"] and connection.pinned_model["key"] == "k-bench")

    print("\nthe pin survives a reconnect")
    extension.drop_clients()
    result = call("measure", {"id": 7})
    check("still refused", result.get("kind") == "model_changed", str(result))
    check("still pinned to the first", connection.pinned_model["key"] == "k-bench")

    print("\nthe first model comes back")
    extension.active = model("bench")
    check("runs again", call("measure", {"id": 7})["success"])

    print("\nuse_active_model moves the pin when the user says so")
    extension.active = model("teak-sofa")
    result = json.loads(client.use_active_model(ctx))
    check("reports the model now worked on", result == {"success": True, "result": model("teak-sofa")}, str(result))
    result = call("measure", {"id": 7})
    check("calls run on it", result["success"], str(result))
    check("carrying its key", extension.requests[-1][1].get("expect_model") == "k-teak-sofa",
          str(extension.requests[-1]))

    print("\nwith no model open, nothing is pinned")
    extension = FakeExtension()
    extension.active = None
    connection = client.SketchupConnection(host="127.0.0.1", port=extension.port)
    client._sketchup_connection = connection
    check("calls still run", call("units_info")["success"])
    check("nothing pinned", connection.pinned_model is None, str(connection.pinned_model))
    result = json.loads(client.use_active_model(ctx))
    check("use_active_model says there is none",
          not result["success"] and "no active model" in result["error"], str(result))
    extension.active = model("bench")
    call("units_info")
    check("pinned once one appears", connection.pinned_model == model("bench"), str(connection.pinned_model))

    print()
    if failures:
        print(f"{len(failures)} FAILED")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
