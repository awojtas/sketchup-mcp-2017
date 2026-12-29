#!/usr/bin/env python3
"""Check what the client hands back for eval_ruby and the editing tools.

eval_ruby's value came back as JSON inside a JSON string inside the MCP text,
with inspect repeating it, so a short string cost about four times its size in
escapes. The editing tools returned the raw response, with the payload encoded
once in the text and again beside it.

Needs no SketchUp -- the connection is replaced with one that returns a canned
response.

    python tests/test_return_values.py
"""

import json
import os
import sys
import tempfile
from types import SimpleNamespace

from sketchup_mcp import server

failures = []


def check(label, ok, detail=""):
    print(("  PASS  " if ok else "  FAIL  ") + label + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


class FakeConnection:
    def __init__(self, structured):
        self.structured = structured

    def send_command(self, **_kwargs):
        return {"content": [{"type": "text", "text": json.dumps(self.structured)}],
                "structured": self.structured}


def run(tool, structured, **args):
    server.get_sketchup_connection = lambda: FakeConnection(structured)
    return tool(SimpleNamespace(request_id=1), **args)


def main():
    print("eval_ruby returns the value itself")
    for label, structured, expected in [
        ("a hash is compact JSON", {"value": {"a": 1}, "class": "Hash"}, '{"a":1}'),
        ("a string is unquoted", {"value": 'say "hi"', "class": "String"}, 'say "hi"'),
        ("a number", {"value": 3, "class": "Integer"}, "3"),
        ("nil", {"value": None, "class": "NilClass"}, "null"),
        ("an empty string is quoted, not nothing", {"value": "", "class": "String"}, '""'),
        ("inspect stands in when there is no value",
         {"value": None, "class": "Float", "inspect": "NaN"}, "NaN"),
    ]:
        out = run(server.eval_ruby, structured, code="x")
        check(label, out == expected, repr(out))

    out = run(server.eval_ruby, {"value": 3, "class": "Integer", "stdout": "hi\n"}, code="x")
    check("stdout follows in its own block", out == ["3", "stdout:\nhi\n"], repr(out))

    print("\nediting tools return the payload once")
    after = {"id": 7, "position_cm": [5, 0, 0], "bounds_cm": {"min": [5, 0, 0]}}
    for tool, args in [
        (server.create_component, {}),
        (server.transform_component, {"id": 7, "translate": [5, 0, 0]}),
        (server.place_instance, {"definition": "Leg", "position": [5, 0, 0]}),
        (server.add_reference_image, {"path": "C:/photos/front.jpg", "width": 200}),
        (server.set_material, {"id": 7, "material": "red"}),
        (server.delete_component, {"id": 7}),
    ]:
        out = json.loads(run(tool, after, **args))
        check(f"{tool.__name__}: result is the entity", out == {"success": True, "result": after}, repr(out))

    print("\nverbose reaches the extension only when asked for")
    for tool, args in [
        (server.create_finger_joint, {"board1_id": 1, "board2_id": 2}),
        (server.create_mortise_tenon, {"mortise_id": 1, "tenon_id": 2}),
        (server.create_dovetail, {"tail_id": 1, "pin_id": 2}),
        (server.create_dowel_joint, {"board1_id": 1, "board2_id": 2, "count": 3,
                                     "diameter": 0.8, "depth_into_second": 3}),
        (server.check_model, {}),
    ]:
        sent = []
        conn = FakeConnection({})
        conn.send_command = lambda **kw: sent.append(kw["params"]["arguments"]) or {"structured": {}}
        server.get_sketchup_connection = lambda: conn
        tool(SimpleNamespace(request_id=1), **args)
        tool(SimpleNamespace(request_id=1), verbose=True, **args)
        check(f"{tool.__name__}: off by default, on when asked",
              "verbose" not in sent[0] and sent[1].get("verbose") is True, repr(sent))

    print("\nset_layer_visibility sends layer or view, as given")
    sent = []
    conn = FakeConnection({})
    conn.send_command = lambda **kw: sent.append(kw["params"]["arguments"]) or {"structured": {}}
    server.get_sketchup_connection = lambda: conn
    server.set_layer_visibility(SimpleNamespace(request_id=1), visible=False, view="front")
    server.set_layer_visibility(SimpleNamespace(request_id=1), visible=True, layer="Dimensions")
    check("set_layer_visibility: only the arguments passed",
          sent == [{"visible": False, "view": "front"}, {"visible": True, "layer": "Dimensions"}], repr(sent))

    print("\ndowel plugs reach the extension only when asked for")
    sent = []
    conn = FakeConnection({})
    conn.send_command = lambda **kw: sent.append(kw["params"]["arguments"]) or {"structured": {}}
    server.get_sketchup_connection = lambda: conn
    dowels = {"board1_id": 1, "board2_id": 2, "count": 3, "diameter": 0.8, "depth_into_second": 3}
    server.create_dowel_joint(SimpleNamespace(request_id=1), **dowels)
    server.create_dowel_joint(SimpleNamespace(request_id=1), plug_diameter=1.0, plug_depth=0.5, **dowels)
    check("create_dowel_joint: no plugs by default",
          "plug_diameter" not in sent[0] and "plug_depth" not in sent[0], repr(sent))
    check("create_dowel_joint: plug sizes sent as given",
          sent[1].get("plug_diameter") == 1.0 and sent[1].get("plug_depth") == 0.5, repr(sent))

    print("\nexport_scene returns the payload once, and a failure as one")
    sent = {}

    class Recording(FakeConnection):
        def send_command(self, **kwargs):
            sent.update(kwargs["params"])
            return super().send_command(**kwargs)

    exported = {"success": True, "path": "C:/t/x.png", "format": "png"}
    server.get_sketchup_connection = lambda: Recording(exported)
    out = json.loads(server.export_scene(SimpleNamespace(request_id=1)))
    check("result is the export", out == {"success": True, "result": exported}, repr(out))
    check("defaults to a 1920x1080 png",
          sent == {"name": "export_scene", "arguments": {"format": "png", "width": 1920, "height": 1080}},
          repr(sent))

    server.export_scene(SimpleNamespace(request_id=1), format="skp")
    check("no image size is sent for skp", sent["arguments"] == {"format": "skp"}, repr(sent))

    class Failing:
        def send_command(self, **_kwargs):
            raise server.SketchupRubyError("This model has never been saved")

    server.get_sketchup_connection = lambda: Failing()
    out = json.loads(server.export_scene(SimpleNamespace(request_id=1), format="skp"))
    check("a failure is success false with the reason",
          out.get("success") is False and "never been saved" in out.get("error", ""), repr(out))

    print("\nsnapshot compare_with returns the render, then the photo")
    with tempfile.TemporaryDirectory() as tmp:
        render = os.path.join(tmp, "render.png")
        photo = os.path.join(tmp, "photo.jpg")
        for f in (render, photo):
            with open(f, "wb") as out:
                out.write(b"x")
        sent = []
        conn = FakeConnection({"path": render, "width": 800, "height": 600})
        send = conn.send_command
        conn.send_command = lambda **kw: sent.append(kw) or send(**kw)
        server.get_sketchup_connection = lambda: conn

        out = server.snapshot(SimpleNamespace(request_id=1), compare_with=photo)
        check("two images and the metadata",
              isinstance(out, list) and len(out) == 3 and
              [str(i.path) for i in out[:2]] == [render, photo] and json.loads(out[2])["success"],
              repr(out))
        check("compare_with stays in the client", "compare_with" not in sent[-1]["params"]["arguments"],
              repr(sent[-1]))

        out = server.snapshot(SimpleNamespace(request_id=1))
        check("without it, just the render", len(out) == 2 and str(out[0].path) == render, repr(out))

        sent.clear()
        big = os.path.join(tmp, "big.jpg")
        with open(big, "wb") as f:
            f.truncate(server.MAX_COMPARE_BYTES + 1)
        for label, args, expected in [
            ("a missing photo", {"compare_with": os.path.join(tmp, "nope.jpg")}, "no file at"),
            ("a photo too large to attach", {"compare_with": big}, "over 3.75 MB"),
            ("as_image false", {"compare_with": photo, "as_image": False}, "as_image false"),
        ]:
            out = json.loads(server.snapshot(SimpleNamespace(request_id=1), **args))
            check(f"refused before rendering: {label}",
                  out["success"] is False and expected in out["error"] and not sent, repr(out))
        bmp = os.path.join(tmp, "photo.bmp")
        with open(bmp, "wb") as f:
            f.write(b"x")
        out = json.loads(server.snapshot(SimpleNamespace(request_id=1), compare_with=bmp))
        check("refused before rendering: a bmp",
              out["success"] is False and ".png, .jpg" in out["error"] and not sent, repr(out))

    print()
    if failures:
        print(f"{len(failures)} FAILED")
        return 1
    print("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
