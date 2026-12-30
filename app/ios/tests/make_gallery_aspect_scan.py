"""Write a synthetic Beam photo gallery for the aspect, navigation or scroll test."""

import argparse
import json
from pathlib import Path
import struct
from uuid import uuid4


def make_scan(directory, mode="aspect"):
    destination = directory / f"Beam-Photo-Gallery-{mode.title()}-{uuid4().hex[:8]}.beamscan"
    width, height = 640, 480
    depth_width, depth_height = 64, 48
    depth_count = depth_width * depth_height
    depth = struct.pack("<f", 2) * depth_count + bytes([2]) * depth_count

    def frame(timestamp, yuv, pose):
        luma, cb, cr = yuv
        color = bytes([luma]) * (width * height) + bytes([cb, cr]) * (width * height // 4)
        pixels = color + depth
        metadata = json.dumps({
            "timestamp": timestamp, "cameraToWorld": pose,
            "intrinsics": [width, 0, 0, 0, width, 0, width / 2, height / 2, 1],
            "colorFormat": int.from_bytes(b"420f", "big"),
            "colorWidth": width, "colorHeight": height,
            "depthWidth": depth_width, "depthHeight": depth_height, "hasConfidence": True,
        }).encode()
        return struct.pack("<III", len(metadata), len(pixels), 0) + metadata + pixels

    landscape = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    portrait = [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    red, green, blue = (76, 85, 255), (150, 44, 21), (29, 255, 107)
    destination.mkdir()
    blocks = []

    def write_block(data, count=1):
        (destination / f"block-{len(blocks)}.rgbd").write_bytes(data)
        blocks.append({"frames": count, "bytes": len(data)})

    if mode == "navigation":
        # The gallery includes frames of the excluded pass. Only its second photo is unreadable.
        write_block(frame(1, red, landscape))
        write_block(frame(2, green, landscape))
        write_block(bytes(128))
        write_block(frame(4, blue, landscape))
        (destination / "capture-history.json").write_text(json.dumps({
            "version": 1, "starts": [{"block": n, "inferred": False} for n in (0, 1, 3)], "excluded": [1],
        }))
    elif mode == "scroll":
        for i, color in enumerate([red] * 119 + [green, blue], 1):
            write_block(frame(i, color, landscape))
    else:
        write_block(frame(1, red, landscape) + frame(2, green, portrait), 2)
    (destination / "index.json").write_text(json.dumps({
        "version": 2, "units": "meters",
        "coordinateSystem": "ARKit right-handed gravity-aligned world; camera x right, y up, -z forward",
        "timestampClock": "ARFrame.timestamp, monotonic seconds", "matrixOrder": "column-major",
        "depthEncoding": "float32-little-endian optical-axis meters", "createdAtUnixSeconds": 0,
        "blocks": blocks,
    }))
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--mode", choices=("aspect", "navigation", "scroll"), default="aspect")
    args = parser.parse_args()
    print(make_scan(args.directory, args.mode))
