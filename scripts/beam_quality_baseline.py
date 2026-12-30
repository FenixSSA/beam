# SPDX-License-Identifier: Apache-2.0
"""Check the historical audit sample and its per-ray replay."""
import csv
import hashlib
import io
import json
import os
import sys
import zipfile
from collections import Counter
from pathlib import Path


ARCHIVE = "beam-quality-1.20.5.zip"
ARCHIVE_SHA256 = "7069f4479aec7e34af786064a2982013ed466f3db02080300c1cf41ecbb9a8e3"


class BenchmarkError(ValueError):
    """Diagnostic safe to print without exposing input paths or raw fields."""


def benchmark_file(name):
    root = Path(os.environ.get("BEAM_QUALITY_BENCHMARKS", ""))
    if not root.is_absolute() or not (root / name).is_file():
        raise BenchmarkError(f"Set BEAM_QUALITY_BENCHMARKS to an absolute directory containing {name}")
    return root / name


def unpack_reference(destination, tables_only=False):
    # The historical replay executes archived drivers. Verify the exact bytes we extract.
    data = benchmark_file(ARCHIVE).read_bytes()
    if hashlib.sha256(data).hexdigest() != ARCHIVE_SHA256:
        raise BenchmarkError(f"Unexpected SHA-256 for {ARCHIVE}")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        members = ("frames.csv", "controlled.csv", "overview.csv") if tables_only else None
        archive.extractall(destination, members)


def rows(root, filename):
    with (root / filename).open(newline="") as source:
        return list(csv.DictReader(source))


def sample(root):
    return [(int(row["blocks"]), int(row["bytes"])) for row in rows(root, "frames.csv") if not row["dt"]]


def published_summary(root):
    frames = rows(root, "frames.csv")
    rays = rows(root, "controlled.csv")
    first = sample(root)
    counts = (len(first), sum(b for b, _ in first), sum(n for _, n in first), len(frames),
              sum(bool(r["dt"]) for r in frames), len({(r["scan"], r["frame"]) for r in rays}), len(rays))
    if counts != (15, 2278, 1676757777, 4287, 4272, 45, 4860):
        raise BenchmarkError(f"historical sample counts differ: {counts}")
    for flag, distance, expected in (("hit", "distance_mm", (4514, 2673, 207, 139)),
                                     ("strict", "strict_distance_mm", (743, 268, 1043, 3074))):
        hits = Counter(int(r[flag + "_map"]) + int(r[flag + "_frames"]) for r in rays)
        over = sum(float(r[distance]) > 25 for r in rays if r[distance])
        actual = (hits[2], over, hits[1], hits[0])
        if actual != expected:
            raise BenchmarkError(f"{flag} ray counts differ: {actual}")
        print(f"{flag}: {hits[2]} paired, {over} above 25 mm, {hits[1]} single, {hits[0]} double misses")


def check_copies(reference, scans):
    identifiers = []
    reference_frames = Counter(r["scan"] for r in rows(reference, "frames.csv"))
    expected = sample(reference)
    for i, scan in enumerate(scans, 1):
        index = scan / "index.json"
        if scan.is_symlink() or index.is_symlink() or not index.is_file():
            raise BenchmarkError(f"scan {i}: expected a local archive and regular index")
        raw = index.read_bytes()
        manifest = json.loads(raw)
        if manifest["version"] != 3:
            raise BenchmarkError(f"scan {i}: expected archive version 3")
        blocks = manifest["blocks"]
        total = 0
        fingerprint = hashlib.sha256(raw)
        for number, block in enumerate(blocks):
            file = scan / f"block-{number}.rgbd"
            if file.is_symlink() or not file.is_file() or file.stat().st_size != block["bytes"]:
                raise BenchmarkError(f"scan {i}, block {number}: missing or incorrect byte count")
            total += block["bytes"]
            with file.open("rb") as source:
                for chunk in iter(lambda: source.read(1 << 20), b""):
                    fingerprint.update(chunk)
        if (i > len(expected) or (len(blocks), total) != expected[i - 1]
                or sum(b["frames"] for b in blocks) != reference_frames[str(i)]):
            raise BenchmarkError(f"scan {i}: indexed shape differs from the historical sample")
        identifiers.append({"ordinal": i, "index_and_blocks_sha256": fingerprint.hexdigest()})
    if len(scans) != len(expected):
        raise BenchmarkError(f"expected {len(expected)} historical copies, found {len(scans)}")
    print(json.dumps(identifiers, indent=2))


def compare(reference, replay):
    published_summary(reference)
    compare_rows(reference, replay)
    print("All frame, overview and ray rows match the published baseline.")


def compare_rows(reference, replay):
    # Include every archived pair and frame. Aggregate agreement can hide exchanged hits.
    differences = []
    for filename in ("frames.csv", "overview.csv", "controlled.csv"):
        before, after = rows(reference, filename), rows(replay, filename)
        count = sum(a != b for a, b in zip(before, after)) + abs(len(before) - len(after))
        if count:
            differences.append(f"{filename}: {count} differing rows")
    if differences:
        raise BenchmarkError("historical replay differs: " + ", ".join(differences))


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit("Expected a mode and a working directory")
    mode, reference, *paths = sys.argv[1:]
    try:
        if mode in ("unpack", "tables") and not paths:
            unpack_reference(Path(reference), tables_only=mode == "tables")
        elif mode == "copies":
            check_copies(Path(reference), [Path(p) for p in paths])
        elif mode == "summary" and not paths:
            published_summary(Path(reference))
        elif mode == "compare" and len(paths) == 1:
            compare(Path(reference), Path(paths[0]))
        else:
            raise BenchmarkError("unknown baseline mode or invalid arguments")
    except BenchmarkError as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, TypeError, csv.Error, zipfile.BadZipFile):
        sys.exit("Unable to read or validate baseline data. Check the reference and copied archives.")
