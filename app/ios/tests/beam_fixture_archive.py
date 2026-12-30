# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Beam contributors

"""Write uncompressed version 2 Beam RGB-D fixture blocks."""
import json
import struct


def write_frame(destination, number, pose, width, height, focal, pixels, principal_point):
    metadata = json.dumps({
        "timestamp": float(number + 1), "cameraToWorld": pose,
        "intrinsics": [focal, 0, 0, 0, focal, 0, *principal_point, 1],
        "colorFormat": int.from_bytes(b"420f", "big"),
        "colorWidth": width, "colorHeight": height, "depthWidth": width, "depthHeight": height,
        "hasConfidence": True,
    }).encode()
    block = struct.pack("<III", len(metadata), len(pixels), 0) + metadata + pixels
    (destination / f"block-{number}.rgbd").write_bytes(block)
    return {"frames": 1, "bytes": len(block)}


def write_index(destination, blocks):
    (destination / "index.json").write_text(json.dumps({
        "version": 2, "units": "meters",
        "coordinateSystem": "ARKit right-handed gravity-aligned world; camera x right, y up, -z forward",
        "timestampClock": "ARFrame.timestamp, monotonic seconds", "matrixOrder": "column-major",
        "depthEncoding": "float32-little-endian optical-axis meters", "createdAtUnixSeconds": 0,
        "blocks": blocks,
    }))
