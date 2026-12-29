#!/usr/bin/env python3
"""Check that the client never runs a call twice after a read timeout.

A request whose reply was late was sent again, up to twice more, so a slow
create_component, cut or eval_ruby ran a second time behind the first. A
dropped connection is still retried: that is usually a SketchUp restart,
which the request never reached.

Needs no SketchUp -- a fake extension answers on a loopback port.

    python tests/test_resend.py
"""

import json
import socket
import sys
import threading

from sketchup_mcp import server as client

failures = []


def check(label, ok, detail=""):
    print(("  PASS  " if ok else "  FAIL  ") + label + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


class FakeExtension:
    """Answers ping; counts tool calls, and answers them unless told not to."""

    def __init__(self, answers=True, answers_ping=True, drop_first=False, busy=False):
        self.answers = answers
        self.answers_ping = answers_ping
        self.busy = busy
        self.drop_first = drop_first
        self.pings = 0
        self.calls = []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        try:
            for line in conn.makefile("r"):
                request = json.loads(line)
                # The extension while an earlier call is stuck: every request
                # is refused, unrun, naming that call.
                if self.busy:
                    self.pings += request["params"]["name"] == "ping"
                    error = {"code": -32003, "message": "SketchUp is still busy with export_scene, started 90 s ago"}
                    conn.sendall((json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": error}) + "\n").encode())
                    continue
                if request["params"]["name"] == "ping":
                    self.pings += 1
                    if self.answers_ping:
                        self._reply(conn, request["id"], {"protocol": client.PROTOCOL, "version": "test"})
                    continue
                self.calls.append(request["params"]["name"])
                if self.drop_first and len(self.calls) == 1:
                    conn.close()
                    return
                if self.answers:
                    self._reply(conn, request["id"], {"done": True})
        except OSError:
            pass

    @staticmethod
    def _reply(conn, rid, structured):
        reply = {"jsonrpc": "2.0", "id": rid, "result": {"structured": structured}}
        conn.sendall((json.dumps(reply) + "\n").encode())


def send(extension, tool):
    connection = client.SketchupConnection(host="127.0.0.1", port=extension.port)
    try:
        connection.send_command(tool, {}, timeout=0.3)
        return None
    except client.SketchupError as e:
        return e


def main():
    print("a call whose reply is late")
    slow = FakeExtension(answers=False)
    err = send(slow, "create_component")
    check("is sent once", slow.calls == ["create_component"], repr(slow.calls))
    check("fails as a timeout, saying it may still be running",
          isinstance(err, client.SketchupTimeoutError) and "may still be running" in str(err), repr(err))
    check("and that it went out", getattr(err, "sent", None) is True, repr(err))

    print("\na SketchUp too busy to answer the compatibility check")
    busy = FakeExtension(answers_ping=False)
    err = send(busy, "create_component")
    check("is asked once", busy.pings == 1, repr(busy.pings))
    check("and the call never sent", busy.calls == [], repr(busy.calls))
    check("doesn't say the call may be running",
          isinstance(err, client.SketchupTimeoutError) and "may still be running" not in str(err), repr(err))

    print("\na SketchUp still stuck in an earlier call")
    stuck = FakeExtension(busy=True)
    err = send(stuck, "get_selection")
    check("is asked once", stuck.pings == 1, repr(stuck.pings))
    check("passes on the busy error naming the stuck call, not a version mismatch",
          isinstance(err, client.SketchupRubyError) and "export_scene" in str(err)
          and getattr(err, "code", None) == -32003, repr(err))

    print("\na dropped connection")
    dropped = FakeExtension(drop_first=True)
    err = send(dropped, "measure")
    check("is still retried, and answered", err is None and dropped.calls == ["measure", "measure"],
          repr((err, dropped.calls)))

    print()
    if failures:
        print(f"{len(failures)} FAILED")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
