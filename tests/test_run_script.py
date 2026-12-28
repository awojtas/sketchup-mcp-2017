#!/usr/bin/env python3
"""Check that the client never runs a build script twice.

A request that timed out was sent again, up to twice more, and a reply to an
earlier request made the client send its own again too. For a build script
that ran it a second time, behind the first.

Needs no SketchUp -- a fake extension answers on a loopback port.

    python tests/test_run_script.py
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


class FakeExtension:
    """Answers ping; for each tool call, does what `behaviour` says."""

    def __init__(self, behaviour, answers_ping=True):
        self.behaviour = behaviour
        self.answers_ping = answers_ping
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
                name = request["params"]["name"]
                if name == "ping":
                    self.pings += 1
                    if not self.answers_ping:
                        continue
                    structured = {"protocol": client.PROTOCOL, "version": "test"}
                    self._reply(conn, request["id"], structured)
                    continue
                self.calls.append(request["params"])
                self.behaviour(self, conn, request)
        except OSError:
            pass

    @staticmethod
    def _reply(conn, rid, structured):
        reply = {"jsonrpc": "2.0", "id": rid, "result": {"structured": structured}}
        conn.sendall((json.dumps(reply) + "\n").encode())


def use(extension):
    connection = client.SketchupConnection(host="127.0.0.1", port=extension.port)
    client.get_sketchup_connection = lambda: connection


def main():
    ctx = SimpleNamespace(request_id=7)

    print("a run that outlasts the read timeout")
    silent = FakeExtension(lambda ext, conn, request: None)
    use(silent)
    # The client waits timeout_s + 60 s for the reply; this makes that 0.2 s.
    out = json.loads(client.run_script(ctx, path="C:/b/sofa.rb", timeout_s=-59.8))
    check("is sent once", len(silent.calls) == 1, repr(silent.calls))
    run_id = silent.calls[0]["arguments"].get("run_id") if silent.calls else None
    check("carries a run_id", bool(run_id), repr(silent.calls))
    check("fails as a transport error", out.get("success") is False and out.get("kind") == "transport", repr(out))
    check("says how to fetch the result, by that run_id",
          f'run_script(result_of="{run_id}")' in out.get("error", "") and out.get("run_id") == run_id, repr(out))

    print("\na SketchUp too busy to answer the compatibility check")
    busy = FakeExtension(lambda ext, conn, request: None, answers_ping=False)
    use(busy)
    out = json.loads(client.run_script(ctx, path="C:/b/sofa.rb", timeout_s=-59.8))
    check("the run is never sent", busy.calls == [], repr(busy.calls))
    check("is asked once, not waited on again", busy.pings == 1, repr(busy.pings))
    check("doesn't say to fetch a run that never started",
          out.get("success") is False and "result_of" not in out.get("error", ""), repr(out))

    print("\nan error from the extension")

    def failing(code, message):
        def behaviour(ext, conn, request):
            reply = {"jsonrpc": "2.0", "id": request["id"], "error": {"code": code, "message": message}}
            conn.sendall((json.dumps(reply) + "\n").encode())
        return behaviour

    use(FakeExtension(failing(-32001, "Request timed out after 150s")))
    out = json.loads(client.run_script(ctx, path="C:/b/sofa.rb"))
    check("its time limit: says how to fetch the record",
          "run_script(result_of=" in out.get("error", ""), repr(out))
    use(FakeExtension(failing(-32002, "run_script: no file at C:/b/sofa.rb")))
    out = json.loads(client.run_script(ctx, path="C:/b/sofa.rb"))
    check("a refusal: doesn't point at a record that was never made",
          "result_of" not in out.get("error", ""), repr(out))

    print("\nfetching a run's result")
    answering = FakeExtension(lambda ext, conn, request: ext._reply(conn, request["id"], {"status": "succeeded"}))
    use(answering)
    out = json.loads(client.run_script(ctx, result_of="abc123"))
    check("asks for that run only", answering.calls == [{"name": "run_script", "arguments": {"result_of": "abc123"}}],
          repr(answering.calls))
    check("returns its record", out == {"success": True, "result": {"status": "succeeded"}}, repr(out))

    print("\na reply to an earlier request")

    def stale_first(ext, conn, request):
        ext._reply(conn, "earlier", {"stale": True})
        ext._reply(conn, request["id"], {"status": "succeeded"})

    stale = FakeExtension(stale_first)
    use(stale)
    out = json.loads(client.run_script(ctx, path="C:/b/sofa.rb", then=["cut_list"]))
    check("is skipped, not answered by sending again", len(stale.calls) == 1, repr(stale.calls))
    check("the run's own reply is returned", out == {"success": True, "result": {"status": "succeeded"}}, repr(out))
    check("then is passed on", stale.calls and stale.calls[0]["arguments"].get("then") == ["cut_list"],
          repr(stale.calls))

    print()
    if failures:
        print(f"{len(failures)} FAILED")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
