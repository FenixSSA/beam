"""Write a new Beam test scan with three colored targets on a wall two meters away."""
import argparse
import json
import hashlib
from pathlib import Path
import struct
from uuid import uuid4


def make_scan(parent, repeat_pass=False):
    destination = parent / ("Beam-Ruler-Test-Plane-" + uuid4().hex[:8] + ".beamscan")
    width, height, focal = 192, 144, 192
    # In this camera 96 horizontal pixels or 96 vertical pixels span one meter.
    # Target centers on the wall are (-0.5, 0.25), (0.5, 0.25), (-0.5, -0.25).
    targets = [(48, 48, (76, 85, 255)), (144, 48, (150, 44, 21)), (48, 96, (29, 255, 107))]

    def color(x, y):
        for cx, cy, yuv in targets:
            if abs(x - cx) < 6 and abs(y - cy) < 6:
                return yuv
        return (160, 128, 128)

    luma = bytes(color(x + 0.5, y + 0.5)[0] for y in range(height) for x in range(width))
    chroma = bytes(channel for y in range(0, height, 2) for x in range(0, width, 2)
                   for channel in color(x + 1, y + 1)[1:])
    samples = width * height
    pixels = luma + chroma + struct.pack("<f", 2.0) * samples + bytes([2]) * samples
    metadata = json.dumps({
        "timestamp": 1, "cameraToWorld": [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1],
        "intrinsics": [focal,0,0, 0,focal,0, width/2,height/2,1], "colorFormat": int.from_bytes(b"420f","big"),
        "colorWidth": width, "colorHeight": height, "depthWidth": width, "depthHeight": height, "hasConfidence": True,
    }).encode()
    block = struct.pack("<III", len(metadata), len(pixels), 0) + metadata + pixels
    destination.mkdir()
    (destination / "block-0.rgbd").write_bytes(block)
    (destination / "index.json").write_text(json.dumps({
        "version": 2, "units": "meters", "coordinateSystem": "ARKit right-handed gravity-aligned world; camera x right, y up, -z forward",
        "timestampClock": "ARFrame.timestamp, monotonic seconds", "matrixOrder": "column-major",
        "depthEncoding": "float32-little-endian optical-axis meters", "createdAtUnixSeconds": 0,
        "blocks": [{"frames": 1, "bytes": len(block)}],
    }))
    if repeat_pass:
        # A synthetic continuation keeps the original coordinate identity.
        manifest = destination / "index.json"
        index = json.loads(manifest.read_bytes())
        index["coordinateFingerprint"] = hashlib.sha256(manifest.read_bytes()).hexdigest()
        next_metadata = json.dumps({**json.loads(metadata), "timestamp": 2}).encode()
        other = struct.pack("<III", len(next_metadata), len(pixels), 0) + next_metadata + pixels
        (destination / "block-1.rgbd").write_bytes(other)
        index["blocks"].append({"frames": 1, "bytes": len(other)})
        manifest.write_text(json.dumps(index))
        (destination / "capture-history.json").write_text(json.dumps({
            "version": 1, "starts": [{"block": i, "inferred": False} for i in (0, 1)], "excluded": [1]
        }))
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--repeat-pass", action="store_true")
    args = parser.parse_args()
    print(make_scan(args.directory, repeat_pass=args.repeat_pass))
