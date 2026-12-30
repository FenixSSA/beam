# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors

"""Write deterministic Beam RGB-D scans of a 110 mm pipe near a wall."""
import argparse
from array import array
from math import atan2, cos, degrees, isfinite, radians, sin, sqrt
from pathlib import Path
import sys

from beam_fixture_archive import write_frame, write_index

WIDTH, HEIGHT, FOCAL = 256, 192, 300
PRIMARY = (0, 0, 0.055, 0.64)
NEIGHBOR = (0.235, 0.025, 0.0425, 0.58)
# Clear cyan pipe, warm neighbor, and neutral wall.
YUV = ((90, 128, 128), (145, 174, 49), (150, 76, 190), (170, 128, 128), (112, 128, 128))


def render(angle, height, camera_radius, wall_z, primary=PRIMARY, coupling=False):
    s, c = sin(radians(angle)), cos(radians(angle))
    ox, oz = camera_radius * s, camera_radius * c
    pose = [c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, ox, height, oz, 1]
    depths = array("f")
    labels = bytearray()
    barrel_angles = []
    barrels = (primary, NEIGHBOR)
    if coupling:
        # Coaxial Ø140 sleeve over the upper half of the Ø110 pipe.
        barrels += ((0, 0, 0.070, primary[3]),)
    for y in range(HEIGHT):
        dy = (HEIGHT / 2 - (y + 0.5)) / FOCAL
        for x in range(WIDTH):
            u = (x + 0.5 - WIDTH / 2) / FOCAL
            # World ray = cameraRight * u + up * dy - cameraBack.
            dx, dz = c * u - s, -s * u - c
            nearest = float("inf")
            label = 0
            for candidate, (cx, cz, radius, half_height) in enumerate(barrels, start=1):
                a = dx * dx + dz * dz
                b = dx * (ox - cx) + dz * (oz - cz)
                q = (ox - cx) ** 2 + (oz - cz) ** 2 - radius * radius
                delta = b * b - a * q
                if delta >= 0:
                    t = (-b - sqrt(delta)) / a
                    station = height + dy * t
                    if 0 < t < nearest and abs(station) < half_height and (candidate != 3 or station >= 0):
                        nearest, label = t, 1 if candidate == 3 else candidate
            if coupling and height < 0 < dy:
                t = -height / dy
                if 0 < t < nearest and primary[2] ** 2 <= (ox + dx * t) ** 2 + (oz + dz * t) ** 2 <= 0.070 ** 2:
                    nearest, label = t, 1
            if dz < 0:
                t = (wall_z - oz) / dz
                if 0 < t < nearest:
                    nearest, label = t, 3
            if dx > 0:
                t = (0.58 - ox) / dx
                if 0 < t < nearest and wall_z < oz + dz * t < 0.32:
                    nearest, label = t, 4
            depths.append(nearest if isfinite(nearest) else 0)
            labels.append(label)
            barrel_angles.append(degrees(atan2(ox + dx * nearest, oz + dz * nearest)) if label == 1 else None)

    # Measure the exact archive samples eligible for native normal estimation.
    supported = []
    for y in range(1, HEIGHT - 1):
        for x in range(1, WIDTH - 1):
            index = y * WIDTH + x
            if labels[index] != 1:
                continue
            depth = depths[index]
            if all(depths[n] > 0 and abs(depths[n] - depth) <= max(0.018, 0.012 * depth)
                   for n in (index - 1, index + 1, index - WIDTH, index + WIDTH)):
                supported.append(barrel_angles[index])
    luma = bytes(YUV[label][0] for label in labels)
    chroma = bytes(value for y in range(0, HEIGHT, 2) for x in range(0, WIDTH, 2)
                   for value in YUV[labels[(y + 1) * WIDTH + x + 1]][1:])
    confidence = bytes(2 if label else 0 for label in labels)
    if sys.byteorder != "little":
        depths.byteswap()
    return pose, luma + chroma + depths.tobytes() + confidence, supported


def make_scan(parent, name, angles, radius, wall_z, depth_shift=None, coupling=False):
    destination = parent / (name + ".beamscan")
    destination.mkdir()
    blocks = []
    measured_angles = []
    for i, angle in enumerate(angles):
        camera_height = (0, -0.13, 0.13, -0.09, 0.09)[i % 5]
        pose, pixels, supported = render(angle, camera_height, radius, wall_z, coupling=coupling)
        if depth_shift is not None:
            x, z, diameter, span = PRIMARY
            shifted = (x + depth_shift[0], z + depth_shift[1], diameter, span)
            _, shifted_pixels, supported = render(angle, camera_height, radius, wall_z, shifted)
            color_size = WIDTH * HEIGHT * 3 // 2
            pixels = pixels[:color_size] + shifted_pixels[color_size:]
        measured_angles.extend(supported)
        blocks.append(write_frame(destination, i, pose, WIDTH, HEIGHT, FOCAL, pixels, (WIDTH / 2, HEIGHT / 2)))
    write_index(destination, blocks)
    circular = sorted(angle % 360 for angle in measured_angles)
    max_gap = max(b - a for a, b in zip(circular, circular[1:] + [circular[0] + 360]))
    print(f"{destination} | {len(blocks)} frames | {len(measured_angles)} valid barrel samples "
          f"| {360 - max_gap:.1f}° measured sector")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    destination = parser.parse_args().directory
    destination.mkdir(parents=True, exist_ok=True)
    make_scan(destination, "near-wall-front", [0, -9, 9, -16, 16], 0.74, -0.155)
    orbit = list(range(0, 360, 30))
    make_scan(destination, "near-wall-orbit", orbit, 0.52, -0.62)
    make_scan(destination, "near-wall-photo-biased-orbit", orbit, 0.52, -0.62, depth_shift=(0.009, -0.006))
    make_scan(destination, "near-wall-coupling", orbit, 0.52, -0.62, coupling=True)
    from make_quality_scene import make_scene
    make_scene(destination)
