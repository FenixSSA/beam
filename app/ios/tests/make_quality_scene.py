# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors

"""Generate a synthetic sensor archive and a separate metric ray-intersection reference.

World units are meters. Cameras look along -Z with +Y up. The two pipe axes
extend across the field of view. At the crossing the nearer vertical pipe
hides the horizontal pipe. The circular wall opening reveals a parallel wall.
A bright specular patch has valid geometry but no sensor depth return.
"""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import random
import struct

from beam_fixture_archive import write_frame, write_index


WIDTH, HEIGHT = 96, 64
FOCAL = 100
PRINCIPAL = (48.5, 32.5)
CAMERA_X = (0.0, .005, .040, .005, 0.0)
LUMA = {"wall": 150, "opening": 76, "step": 145, "slope": 150, "stripe": 85,
        "pipe110": 190, "pipe85": 115, "collar": 170}


def barrel_depth(offset, direction, center_depth, radius):
    """Near root of (offset + t*direction)^2 + (t - center_depth)^2 = radius^2."""
    a = 1 + direction**2
    b = center_depth - offset*direction
    delta = b*b - a*(offset**2 + center_depth**2 - radius**2)
    return (b - math.sqrt(delta))/a if delta >= 0 else None


def surfaces(camera_x, u, v):
    wall = .835
    x, y = camera_x + u*wall, v*wall
    if (x + .167)**2 + (y - .150)**2 < .038**2:
        hits = [(1.2, "opening")]
    elif x > .21:
        # Continuous with the main wall at X=.21, then retreats 0.2 m per meter.
        hits = [((wall + .2*(camera_x - .21))/(1 - .2*u), "slope")]
    else:
        hits = [(wall, "wall")]
        if v*.826 < -.135:
            hits.append((.826, "step"))
    if abs(camera_x + .5*u + .15) <= .0024 and abs(.5*v) <= .11:
        hits.append((.5, "stripe"))
    front = barrel_depth(camera_x, u, .50, .055)
    if front is not None:
        hits.append((front, "pipe110"))
    rear = barrel_depth(0, v, .67, .0425)
    if rear is not None:
        hits.append((rear, "pipe85"))
    sleeve = barrel_depth(camera_x, u, .50, .065)
    if sleeve is not None and -.107 <= v*sleeve <= -.070:
        hits.append((sleeve, "collar"))
    return sorted(hits)


def render(camera_x, rng):
    truth = {name: [] for name in ("layer", "next_layer", "hidden_depths_m", "depth_m", "valid_return")}
    depths, confidence, luma = [], bytearray(), bytearray()
    for y in range(HEIGHT):
        v = (PRINCIPAL[1] - y - .5)/FOCAL
        for x in range(WIDTH):
            u = (x + .5 - PRINCIPAL[0])/FOCAL
            hits = surfaces(camera_x, u, v)
            depth, layer = hits[0]
            glare = layer == "slope" and camera_x + u*depth > .28 and v*depth > .18
            truth["layer"].append(layer)
            truth["next_layer"].append(hits[1][1] if len(hits) > 1 else None)
            truth["hidden_depths_m"].append([distance for distance, _ in hits[1:]])
            truth["depth_m"].append(depth)
            truth["valid_return"].append(not glare)
            depths.append(0 if glare else depth)
            confidence.append(0 if glare else 2)
            luma.append(255 if glare else LUMA[layer] + rng.randint(-2, 2))
    layers = truth["layer"]
    truth["edge"] = [
        any(layers[y*WIDTH+x] != layers[ny*WIDTH+nx] for nx, ny in
            ((x-1, y), (x+1, y), (x, y-1), (x, y+1)) if 0 <= nx < WIDTH and 0 <= ny < HEIGHT)
        for y in range(HEIGHT) for x in range(WIDTH)
    ]
    pixels = luma + bytes([128])*(WIDTH*HEIGHT//2) + struct.pack(f"<{len(depths)}f", *depths) + confidence
    return pixels, truth


def make_scene(parent, seed=42):
    parent.mkdir(parents=True, exist_ok=True)
    destination = parent / "quality-control.beamscan"
    destination.mkdir()
    rng = random.Random(seed)
    frames, blocks = [], []
    for number, camera_x in enumerate(CAMERA_X):
        pose = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, camera_x, 0, 0, 1]
        pixels, truth = render(camera_x, rng)
        blocks.append(write_frame(destination, number, pose, WIDTH, HEIGHT, FOCAL, pixels, PRINCIPAL))
        frames.append(dict(truth, camera_to_world=pose, frame=number))
    write_index(destination, blocks)
    reference = {
        "version": 1, "seed": seed, "reference": "analytic synthetic geometry",
        "width": WIDTH, "height": HEIGHT, "layout": "row-major, origin top-left",
        "depth": "positive optical-axis meters", "return_frames": [0, 4],
        "axes": {
            "pipe110": {"point_m": [0, 0, -.5], "direction": [0, 1, 0], "diameter_m": .110},
            "pipe85": {"point_m": [0, 0, -.67], "direction": [1, 0, 0], "diameter_m": .085},
        },
        "frames": frames,
    }
    (parent / "quality-control.truth.json").write_text(json.dumps(reference, separators=(",", ":")))


def check_depth(samples, reference):
    """Compare a candidate depth raster to geometric truth on valid sensor rays."""
    if len(samples) != len(reference["depth_m"]):
        raise ValueError("Depth raster and reference dimensions differ")
    errors = Counter()
    for i, actual in enumerate(samples):
        target = reference["depth_m"][i]
        if not reference["valid_return"][i] or abs(actual - target) <= .001:
            continue
        layer = reference["layer"][i]
        missing = not math.isfinite(actual) or actual <= 0
        on_hidden_surface = any(abs(actual - depth) <= .001 for depth in reference["hidden_depths_m"][i])
        if layer == "stripe" and (missing or on_hidden_surface):
            reason = "missed_stripe"
        elif layer == "opening" and abs(actual - .835) <= .001:
            reason = "bridged_opening"
        elif missing:
            reason = "missing_depth"
        elif on_hidden_surface:
            reason = "wrong_layer"
        else:
            reason = "depth_error"
        errors[reason] += 1
    return dict(errors)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()
    make_scene(args.directory, args.seed)
