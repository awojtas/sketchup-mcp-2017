#!/usr/bin/env python3
"""Check that match_camera recovers a camera from points it projected itself.

Each case places a known camera, projects model points through it the way a
photo would, then hands the pixels back. The solve should find the camera
again, and say when it can't be sure.

Needs no SketchUp -- the solve runs in the client.

    python tests/test_match_camera.py
"""

import json
import math
import random
import sys

from sketchup_mcp.camera_match import match_camera
from sketchup_mcp import server

failures = []


def check(label, ok, detail=""):
    print(("  PASS  " if ok else "  FAIL  ") + label + (f" -- {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(label)


def photograph(eye, target, fov, width, height, model, roll=0.0):
    """Pixels for model points seen by a pinhole camera; fov is vertical."""
    d = [t - e for t, e in zip(target, eye)]
    n = math.sqrt(sum(c * c for c in d))
    d = [c / n for c in d]
    r = [d[1], -d[0], 0.0]
    n = math.hypot(r[0], r[1])
    r = [c / n for c in r]
    u = [r[1] * d[2] - r[2] * d[1], r[2] * d[0] - r[0] * d[2], r[0] * d[1] - r[1] * d[0]]
    if roll:
        c, s = math.cos(roll), math.sin(roll)
        r, u = ([c * a + s * b for a, b in zip(r, u)], [-s * a + c * b for a, b in zip(r, u)])
    f = height / 2 / math.tan(math.radians(fov) / 2)
    pixels = []
    for p in model:
        v = [a - b for a, b in zip(p, eye)]
        z = sum(a * b for a, b in zip(v, d))
        pixels.append([width / 2 + f * sum(a * b for a, b in zip(v, r)) / z,
                       height / 2 - f * sum(a * b for a, b in zip(v, u)) / z])
    return pixels


def points(model, pixels):
    return [{"pixel": px, "model": list(m)} for px, m in zip(pixels, model)]


def distance(a, b):
    return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)))


# A 90 x 45 x 75 cm cabinet: its corners are what a user would mark.
CABINET = [(x, y, z) for x in (0, 90) for y in (0, 45) for z in (0, 75)]


def test_recovers_camera():
    print("recovers a known camera")
    eye, target, fov = (250.0, -300.0, 160.0), (45.0, 22.0, 37.0), 45.0
    pixels = photograph(eye, target, fov, 1200, 800, CABINET)
    out = match_camera(points(CABINET, pixels), 1200, 800)
    cam = out["camera"]
    check("eye within 1 cm", distance(cam["eye"], eye) < 1, cam["eye"])
    check("fov within 0.1 degree", abs(cam["fov"] - fov) < 0.1, cam["fov"])
    check("reprojection error near 0", out["rms_error_px"] < 0.05, out["rms_error_px"])
    check("no warnings for 8 exact points", out["warnings"] == [], out["warnings"])
    check("one error per point", len(out["point_errors_px"]) == 8)
    check("snapshot keeps the photo's aspect", out["snapshot_size"] == [1200, 800],
          out["snapshot_size"])
    # The target lies on the line of sight, so it frames the same.
    view = [t - e for t, e in zip(cam["target"], cam["eye"])]
    truth = [t - e for t, e in zip(target, eye)]
    cos = sum(a * b for a, b in zip(view, truth)) / (
        math.sqrt(sum(a * a for a in view)) * math.sqrt(sum(b * b for b in truth)))
    check("looks the same way", cos > 0.99999, cos)


def test_noisy_marks():
    print("tolerates marks a few pixels out")
    rng = random.Random(108)
    eye, target, fov = (-180.0, -220.0, 120.0), (45.0, 22.0, 30.0), 55.0
    pixels = photograph(eye, target, fov, 4000, 3000, CABINET)
    noisy = [[x + rng.uniform(-3, 3), y + rng.uniform(-3, 3)] for x, y in pixels]
    out = match_camera(points(CABINET, noisy), 4000, 3000)
    check("eye within 5% of the distance", distance(out["camera"]["eye"], eye)
          < 0.05 * distance(eye, target), out["camera"]["eye"])
    check("fov within 2 degrees", abs(out["camera"]["fov"] - fov) < 2, out["camera"]["fov"])
    check("error reports the noise", 0.5 < out["rms_error_px"] < 5, out["rms_error_px"])
    check("a large photo is scaled to 1600 for the snapshot",
          out["snapshot_size"] == [1600, 1200], out["snapshot_size"])


def test_four_points_from_above():
    print("four points, looking down")
    model = [(0, 0, 0), (120, 0, 0), (120, 60, 0), (0, 60, 90)]
    eye, target, fov = (60.0, -150.0, 250.0), (60.0, 30.0, 20.0), 40.0
    pixels = photograph(eye, target, fov, 1000, 1000, model)
    out = match_camera(points(model, pixels), 1000, 1000)
    check("eye within 1 cm", distance(out["camera"]["eye"], eye) < 1, out["camera"]["eye"])
    check("no exact-fit warning with 4 points",
          not any("3 points" in w for w in out["warnings"]), out["warnings"])


def test_looking_almost_straight_down():
    print("an overhead shot of a tabletop")
    eye, target, fov = (45.0, 10.0, 377.0), (45.0, 22.0, 37.0), 45.0
    pixels = photograph(eye, target, fov, 1200, 800, CABINET)
    out = match_camera(points(CABINET, pixels), 1200, 800)
    check("eye within 1 cm", distance(out["camera"]["eye"], eye) < 1, out["camera"]["eye"])
    check("reprojection error near 0", out["rms_error_px"] < 0.05, out["rms_error_px"])


def test_points_in_line_of_sight():
    print("two corners behind one another share a pixel")
    eye, target = (45.0, -300.0, 37.0), (45.0, 22.0, 37.0)
    model = [(45, 0, 37), (45, 45, 37), (0, 0, 0), (90, 0, 75), (0, 45, 75)]
    pixels = photograph(eye, target, 45.0, 1200, 800, model)
    out = match_camera(points(model, pixels), 1200, 800)
    check("accepted and solved", distance(out["camera"]["eye"], eye) < 1, out["camera"]["eye"])


def test_mismarked_points_never_raise():
    print("random marks give an answer or an error, never a crash")
    rng = random.Random(1080)
    crashes = []
    for _ in range(30):
        n = rng.randint(3, 6)
        pts = [{"pixel": [rng.uniform(0, 1000), rng.uniform(0, 800)],
                "model": [rng.uniform(-100, 100) for _ in range(3)]} for _ in range(n)]
        try:
            match_camera(pts, 1000, 800)
        except ValueError:
            pass
        except Exception as e:
            crashes.append(repr(e))
    check("no exceptions but ValueError", not crashes, crashes[:3])


def test_three_points_warn():
    print("three points say they prove nothing")
    model = CABINET[:2] + CABINET[4:5]
    pixels = photograph((250.0, -300.0, 160.0), (45.0, 22.0, 37.0), 45.0, 1200, 800, model)
    out = match_camera(points(model, pixels), 1200, 800)
    check("warns the fit is exact", any("3 points" in w for w in out["warnings"]),
          out["warnings"])


def test_rolled_photo_reports_poor_fit():
    print("a tilted photo shows as error, not a confident answer")
    eye, target = (250.0, -300.0, 160.0), (45.0, 22.0, 37.0)
    pixels = photograph(eye, target, 45.0, 1200, 800, CABINET, roll=math.radians(8))
    out = match_camera(points(CABINET, pixels), 1200, 800)
    check("error is large", out["rms_error_px"] > 0.01 * 800, out["rms_error_px"])
    check("warns the fit is poor", any("poor" in w for w in out["warnings"]), out["warnings"])


def test_rejects_bad_input():
    print("refuses input it can't solve")
    good = points(CABINET[:4], photograph((250.0, -300.0, 160.0), (45.0, 22.0, 37.0),
                                          45.0, 1200, 800, CABINET[:4]))
    cases = [
        ("too few points", good[:2], "at least 3"),
        ("pixel outside the image", good[:3] + [{"pixel": [1300, 10], "model": [1, 2, 3]}],
         "outside"),
        ("same model point twice", good[:3] + [{"pixel": [5, 5], "model": good[0]["model"]}],
         "same model point"),
        ("model point missing a coordinate",
         good[:3] + [{"pixel": [5, 5], "model": [1, 2]}], "[x, y, z]"),
        ("boolean coordinate", good[:3] + [{"pixel": [True, 5], "model": [1, 2, 3]}],
         "[x, y]"),
        ("collinear model points", [
            {"pixel": [100, 100], "model": [0, 0, 0]},
            {"pixel": [200, 110], "model": [50, 0, 0]},
            {"pixel": [300, 120], "model": [100, 0, 0]}], "one line"),
    ]
    for label, pts, needle in cases:
        try:
            match_camera(pts, 1200, 800)
            check(label, False, "accepted")
        except ValueError as e:
            check(label, needle in str(e), str(e))


def test_tool():
    print("the tool wraps the result")
    pixels = photograph((250.0, -300.0, 160.0), (45.0, 22.0, 37.0), 45.0, 1200, 800, CABINET)
    out = json.loads(server.match_camera(points(CABINET, pixels), 1200, 800))
    check("succeeds", out.get("success") is True, out)
    check("camera is ready for snapshot",
          set(out["result"]["camera"]) == {"eye", "target", "up", "perspective", "fov"}, out)
    out = json.loads(server.match_camera(points(CABINET, pixels)[:2], 1200, 800))
    check("bad input is an error, not an exception",
          out.get("success") is False and "at least 3" in out.get("error", ""), out)


def main():
    test_recovers_camera()
    test_noisy_marks()
    test_four_points_from_above()
    test_looking_almost_straight_down()
    test_points_in_line_of_sight()
    test_mismarked_points_never_raise()
    test_three_points_warn()
    test_rolled_photo_reports_poor_fit()
    test_rejects_bad_input()
    test_tool()
    print()
    if failures:
        print(f"FAILED: {len(failures)}")
        sys.exit(1)
    print("All passed")


if __name__ == "__main__":
    main()
