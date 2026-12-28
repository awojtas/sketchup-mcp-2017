"""Solve a camera from points marked in a photo and the same points in the model.

A pinhole camera with square pixels, its principal point at the image centre
and no roll: the image's horizontal runs level, so up stays +Z. The unknowns
are the eye, the heading, the tilt and the focal length, which three points
determine exactly and more points over-determine, so their
reprojection error says how far to trust the fit.

Pure Python, so the client needs nothing beyond mcp. The problems are tiny;
a few dozen Levenberg-Marquardt starts take well under a second.
"""

import math
from typing import Any, Dict, List, Optional, Sequence, Tuple

Vec = Tuple[float, float, float]

# Tilt stays off straight up or down, where "level" stops meaning anything.
MAX_PITCH = math.radians(89.5)
# Focal length in pixels, kept where exp() can't overflow on a wild step.
LOG_F_RANGE = (math.log(1e-3), math.log(1e9))


def _sub(a, b):
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _dot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _norm(a):
    return math.sqrt(_dot(a, a))


def _axes(yaw: float, pitch: float) -> Tuple[Vec, Vec, Vec]:
    """Forward, right and up for a level camera."""
    cp, sp, cy, sy = math.cos(pitch), math.sin(pitch), math.cos(yaw), math.sin(yaw)
    forward = (cp * cy, cp * sy, sp)
    right = (sy, -cy, 0.0)
    up = (-sp * cy, -sp * sy, cp)
    return forward, right, up


def _project(params, model, cx, cy) -> Optional[List[float]]:
    """Pixel residuals are computed against these; None if a point is behind the eye."""
    ex, ey, ez, yaw, pitch, log_f = params
    forward, right, up = _axes(yaw, pitch)
    f = math.exp(log_f)
    out = []
    for p in model:
        v = (p[0] - ex, p[1] - ey, p[2] - ez)
        depth = _dot(v, forward)
        if depth <= 1e-9:
            return None
        out.append(cx + f * _dot(v, right) / depth)
        out.append(cy - f * _dot(v, up) / depth)
    return out


def _residuals(params, model, flat, cx, cy) -> Optional[List[float]]:
    """flat is the marked pixels as [x0, y0, x1, y1, ...]."""
    projected = _project(params, model, cx, cy)
    if projected is None:
        return None
    return [a - b for a, b in zip(projected, flat)]


def _solve_linear(a: List[List[float]], b: List[float]) -> Optional[List[float]]:
    """Gaussian elimination with partial pivoting; None if singular."""
    n = len(b)
    m = [row[:] + [b[i]] for i, row in enumerate(a)]
    for col in range(n):
        pivot = max(range(col, n), key=lambda r: abs(m[r][col]))
        if abs(m[pivot][col]) < 1e-300:
            return None
        m[col], m[pivot] = m[pivot], m[col]
        for r in range(col + 1, n):
            k = m[r][col] / m[col][col]
            for c in range(col, n + 1):
                m[r][c] -= k * m[col][c]
    x = [0.0] * n
    for r in range(n - 1, -1, -1):
        x[r] = (m[r][n] - sum(m[r][c] * x[c] for c in range(r + 1, n))) / m[r][r]
    return x


def _clamp(params):
    params[4] = max(-MAX_PITCH, min(MAX_PITCH, params[4]))
    params[5] = max(LOG_F_RANGE[0], min(LOG_F_RANGE[1], params[5]))
    return params


def _levenberg_marquardt(params, model, flat, cx, cy, scale, iterations=100):
    """Minimise squared pixel error from one start. Returns (params, cost)."""
    params = list(params)
    res = _residuals(params, model, flat, cx, cy)
    if res is None:
        return params, math.inf
    cost = _dot2(res)
    damping = 1e-3
    steps = [scale * 1e-6] * 3 + [1e-7] * 3
    for _ in range(iterations):
        jac = []
        for j in range(6):
            nudged = params[:]
            nudged[j] += steps[j]
            r_nudged = _residuals(nudged, model, flat, cx, cy)
            if r_nudged is None:
                return params, cost
            jac.append([(a - b) / steps[j] for a, b in zip(r_nudged, res)])
        jtj = [[sum(a * b for a, b in zip(jac[i], jac[k])) for k in range(6)] for i in range(6)]
        jtr = [sum(a * b for a, b in zip(jac[i], res)) for i in range(6)]
        improved = False
        while damping < 1e12:
            a = [row[:] for row in jtj]
            for i in range(6):
                a[i][i] += damping * (jtj[i][i] or 1.0)
            delta = _solve_linear(a, [-g for g in jtr])
            if delta is None:
                damping *= 10
                continue
            trial = _clamp([p + d for p, d in zip(params, delta)])
            trial_res = _residuals(trial, model, flat, cx, cy)
            trial_cost = math.inf if trial_res is None else _dot2(trial_res)
            if trial_cost < cost:
                gain = cost - trial_cost
                params, res, cost = trial, trial_res, trial_cost
                damping = max(damping / 10, 1e-12)
                improved = True
                break
            damping *= 10
        if not improved or gain <= 1e-12 * (cost + 1e-12):
            break
    return params, cost


def _dot2(v):
    return sum(x * x for x in v)


def _starts(model, pixels, centre: Vec, radius: float):
    """Eyes around the points, each aimed at them, focal length guessed to fit."""
    pixel_spread = max(
        math.hypot(p[0] - q[0], p[1] - q[1]) for p in pixels for q in pixels
    )
    model_spread = max(_norm(_sub(p, q)) for p in model for q in model)
    for k in range(12):
        heading = 2 * math.pi * k / 12
        for elevation in (-0.2, 0.15, 0.5, 1.2):
            for distance in (2.0, 4.0, 8.0):
                dist = distance * radius
                # The eye looks back at the centre from heading/elevation.
                yaw = heading + math.pi
                pitch = -elevation
                forward, _, _ = _axes(yaw, pitch)
                eye = tuple(centre[i] - forward[i] * dist for i in range(3))
                f = max(dist * max(pixel_spread, 1.0) / model_spread, 1.0)
                yield [eye[0], eye[1], eye[2], yaw, pitch, math.log(f)]


def _camera(params, model, image_height: float):
    ex, ey, ez, yaw, pitch, log_f = params
    forward, _, up = _axes(yaw, pitch)
    f = math.exp(log_f)
    eye = (ex, ey, ez)
    depth = sum(_dot(_sub(p, eye), forward) for p in model) / len(model)
    target = tuple(eye[i] + forward[i] * depth for i in range(3))
    return {
        "eye": [round(c, 2) for c in eye],
        "target": [round(c, 2) for c in target],
        "up": [round(c, 6) for c in up],
        "perspective": True,
        "fov": round(math.degrees(2 * math.atan(image_height / (2 * f))), 2),
    }


def _validate(points: Any, width: float, height: float):
    if not (_is_number(width) and _is_number(height)
            and 0 < width < math.inf and 0 < height < math.inf):
        raise ValueError("image_width and image_height must be positive pixel counts")
    if not isinstance(points, list) or len(points) < 3:
        raise ValueError("give at least 3 points; 4 or more let the fit be checked")
    model, pixels = [], []
    for i, pt in enumerate(points):
        if not isinstance(pt, dict) or "pixel" not in pt or "model" not in pt:
            raise ValueError(f"points[{i}] must be {{pixel: [x, y], model: [x, y, z]}}")
        px, mp = pt["pixel"], pt["model"]
        if (not isinstance(px, list) or len(px) != 2
                or not all(_is_number(c) and math.isfinite(c) for c in px)):
            raise ValueError(f"points[{i}].pixel must be [x, y] in pixels")
        if (not isinstance(mp, list) or len(mp) != 3
                or not all(_is_number(c) and math.isfinite(c) for c in mp)):
            raise ValueError(f"points[{i}].model must be [x, y, z] in cm")
        if not (0 <= px[0] <= width and 0 <= px[1] <= height):
            raise ValueError(
                f"points[{i}].pixel {px} is outside the {width:g}x{height:g} image; "
                "pixels count from the top-left corner")
        model.append(tuple(float(c) for c in mp))
        pixels.append((float(px[0]), float(px[1])))
    for i in range(len(model)):
        for j in range(i + 1, len(model)):
            if _norm(_sub(model[i], model[j])) < 1e-6:
                raise ValueError(f"points[{i}] and points[{j}] mark the same model point")
    # Points on one line in the model fix nothing about the rotation around it.
    a = model[0]
    far = max(model, key=lambda p: _norm(_sub(p, a)))
    axis = _sub(far, a)
    off_line = max(_norm(_cross(axis, _sub(p, a))) / _norm(axis) for p in model)
    if off_line < 1e-3 * _norm(axis):
        raise ValueError("the model points all lie on one line; mark one off it")
    return model, pixels


def _is_number(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _cross(a, b):
    return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])


def match_camera(points: Sequence[Dict[str, Any]], image_width: float,
                 image_height: float) -> Dict[str, Any]:
    """Best camera for the correspondences, its error, and any rival fits."""
    model, pixels = _validate(list(points), image_width, image_height)
    cx, cy = image_width / 2.0, image_height / 2.0
    flat = [c for px in pixels for c in px]
    centre = tuple(sum(p[i] for p in model) / len(model) for i in range(3))
    radius = max(max(_norm(_sub(p, centre)) for p in model), 1e-3)

    # Polish only the most promising starts: each is a full solve.
    seeded = []
    for start in _starts(model, pixels, centre, radius):
        res = _residuals(start, model, flat, cx, cy)
        if res is not None:
            seeded.append((_dot2(res), start))
    seeded.sort(key=lambda s: s[0])
    solutions = [_levenberg_marquardt(s, model, flat, cx, cy, radius)
                 for _, s in seeded[:24]]
    solutions = [s for s in solutions if math.isfinite(s[1])]
    if not solutions:
        raise ValueError("no camera puts every point in front of it; check the marks")
    solutions.sort(key=lambda s: s[1])
    best, best_cost = solutions[0]

    n = len(model)
    errors = _residuals(best, model, flat, cx, cy)
    per_point = [round(math.hypot(errors[2 * i], errors[2 * i + 1]), 2) for i in range(n)]
    rms = math.sqrt(best_cost / n)

    # Other minima that fit about as well, with the eye somewhere else.
    rivals = []
    tolerance = max(rms * 1.5, 0.005 * image_height)
    for params, cost in solutions[1:]:
        if math.sqrt(cost / n) > tolerance:
            continue
        eye = params[:3]
        if all(_norm(_sub(eye, other[:3])) > 0.1 * radius for other in [best] + rivals):
            rivals.append(params)
    rivals = rivals[:3]

    camera = _camera(best, model, image_height)
    warnings = []
    if n == 3:
        warnings.append(
            "3 points fit any camera exactly, so an error of 0 proves nothing. "
            "Mark a 4th point, away from the others, to check the fit.")
    if rivals:
        warnings.append(
            "other cameras fit these points about as well; see alternatives. "
            "More points, spread across the photo and at different depths, "
            "settle which is right.")
    if rms > 0.01 * image_height:
        warnings.append(
            "the fit is poor: check each point's pixel and model position, "
            "and whether the photo is tilted or cropped off-centre.")
    if not 5 <= camera["fov"] <= 120:
        warnings.append(f"fov {camera['fov']} degrees is unlikely for a photo; check the marks.")

    scale = min(1.0, 1600.0 / max(image_width, image_height))
    return {
        "camera": camera,
        "rms_error_px": round(rms, 2),
        "max_error_px": max(per_point),
        "point_errors_px": per_point,
        "snapshot_size": [int(round(image_width * scale)), int(round(image_height * scale))],
        "alternatives": [_camera(p, model, image_height) for p in rivals],
        "warnings": warnings,
    }
