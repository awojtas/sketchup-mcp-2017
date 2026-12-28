#!/usr/bin/env python3
"""Check that the client refuses an extension it doesn't match.

A client from main once drove a v2.3.0 extension: one spoke centimetres, the
other inches, and a 10 cm cube came out at 25.4 cm with no error.

Needs no SketchUp -- a fake extension answers on a loopback port.

    python tests/test_compatibility.py
"""

import json
import re
import socket
import sys
import threading
from pathlib import Path

from sketchup_mcp import server as client

failures = []


def check(label, ok, detail=""):
    print(("  PASS  " if ok else "  FAIL  ") + label + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


class FakeExtension:
    """Answers every call, reporting `info` to ping and recording tool names."""

    def __init__(self, info):
        self.info = info
        self.calls = []
        self.conns = []
        self.dropped = set()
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
                # A shut-down socket can still deliver data sent after it (Windows
                # does), but a restarted SketchUp never reads the old connection.
                if conn in self.dropped:
                    return
                request = json.loads(line)
                name = request["params"]["name"]
                self.calls.append(name)
                structured = self.info if name == "ping" else {"done": name}
                reply = {"jsonrpc": "2.0", "id": request["id"], "result": {"structured": structured}}
                conn.sendall((json.dumps(reply) + "\n").encode())
        except OSError:
            pass

    def drop_clients(self):
        for conn in self.conns:
            self.dropped.add(conn)
            conn.shutdown(socket.SHUT_RDWR)


def attempt(connection, tool):
    """Return the refusal, or None if the tool ran."""
    try:
        connection.send_command(tool, {}, timeout=5)
        return None
    except client.SketchupIncompatibleError as e:
        return str(e)


def connect(info):
    extension = FakeExtension(info)
    return extension, client.SketchupConnection(host="127.0.0.1", port=extension.port)


def main():
    print("the two halves carry the same number")
    ruby = (Path(__file__).parent.parent / "su_mcp/su_mcp/main.rb").read_text(encoding="utf-8")
    found = re.findall(r"^\s*PROTOCOL\s*=\s*(\d+)\s*$", ruby, re.MULTILINE)
    check("PROTOCOL matches", found == [str(client.PROTOCOL)], f"main.rb {found}, server.py {client.PROTOCOL}")

    print("\na matching extension works, and is asked once")
    extension, connection = connect({"version": "9.9.9", "protocol": client.PROTOCOL})
    refusals = [attempt(connection, "measure"), attempt(connection, "measure")]
    check("tools run", refusals == [None, None], str(refusals))
    check("one check per connection", extension.calls == ["ping", "measure", "measure"], str(extension.calls))

    print("\na restarted SketchUp is checked again")
    extension.info = {"version": "2.3.0"}
    extension.drop_clients()
    refusal = attempt(connection, "create_component")
    check("the older extension is refused", refusal is not None)
    check("the tool never reached it", "create_component" not in extension.calls, str(extension.calls))

    for label, info, fix in [
        ("an extension from before the check", {"version": "2.3.0"}, "Update the extension"),
        ("an older extension", {"version": "2.4.0", "protocol": client.PROTOCOL - 1}, "Update the extension"),
        ("a newer extension", {"version": "9.0.0", "protocol": client.PROTOCOL + 1}, "Update the sketchup-mcp client"),
    ]:
        print(f"\n{label} is refused")
        extension, connection = connect(info)
        refusal = attempt(connection, "create_component")
        check("says which half to update", fix in (refusal or ""), str(refusal))
        check("names the extension's version", info["version"] in (refusal or ""), str(refusal))
        check("the tool never reached it", extension.calls == ["ping"], str(extension.calls))
        check("still refused the second time", attempt(connection, "create_component") is not None)
        check("ping still works", attempt(connection, "ping") is None)

    print()
    if failures:
        print(f"{len(failures)} FAILED")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
