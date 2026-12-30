# SPDX-License-Identifier: Apache-2.0
"""Check slope observations against a different RGB-D viewpoint in the fixed historical sample."""
import argparse
import csv
import json
import sys
from collections import defaultdict
from pathlib import Path

try:
    import numpy as np
except ModuleNotFoundError:
    if __name__ == "__main__":
        sys.exit("Slope validation requires NumPy")
    raise

if __package__:
    from .beam_quality_baseline import BenchmarkError, benchmark_file
else:
    from beam_quality_baseline import BenchmarkError, benchmark_file

LAYOUT = np.dtype([("z", "<f4", (192, 256)), ("level", "u1", (192, 256)), ("flags", "u1", (192, 256))])


def eligible(poses, times, i):
    dt = np.abs(times - times[i])
    candidates = np.flatnonzero((np.abs(np.arange(len(poses)) - i) >= 2) & (dt <= 6))
    delta = np.linalg.norm(poses[candidates, :3, 3] - poses[i, :3, 3], axis=1)
    cosine = np.einsum("ij,j->i", poses[candidates, :3, 2], poses[i, :3, 2])
    return candidates[(delta >= .15) & (delta <= .50) & (cosine >= np.cos(np.pi / 6))]


def reference(poses, times, i):
    """Nearest in time among sufficiently translated views. Never select by residual."""
    valid = eligible(poses, times, i)
    return valid[np.argmin(np.abs(times[valid] - times[i]))] if len(valid) else None


def holdout(poses, times, i):
    """Past confirmation and future check. All three positions must be distinct."""
    valid = eligible(poses, times, i)
    previous = valid[valid < i]
    if len(previous):
        j = previous[-1]
        for k in valid[valid > i]:
            if np.linalg.norm(poses[j, :3, 3] - poses[k, :3, 3]) >= .15:
                return j, k
    return None


def world(pose, k, x, y, z):
    fx, fy, cx, cy = k
    xyz = np.column_stack(np.broadcast_arrays((x + .5 - cx) * z / fx, (cy - y - .5) * z / fy, -z))
    return np.einsum("ij,nj->ni", pose[:3, :3], xyz) + pose[:3, 3]


def compare(points, pose, k, depth, level):
    """Signed axial errors in mm. Positive means the prediction is behind the measured surface."""
    h, w = depth.shape
    fx, fy, cx, cy = k
    x, y, neg_z = np.einsum("ni,ij->jn", points - pose[:3, 3], pose[:3, :3])
    z = -neg_z
    u, v = cx + fx * x / np.where(z > 0, z, 1), cy - fy * y / np.where(z > 0, z, 1)
    error = np.full(len(points), np.nan)
    smooth = error.copy()
    hit = np.flatnonzero((z > 0) & (u >= 0) & (u < w) & (v >= 0) & (v < h))
    a, b = u[hit].astype(int), v[hit].astype(int)
    measured = depth[b, a]
    good = (level[b, a] == 2) & np.isfinite(measured) & (measured > 0)
    error[hit[good]] = (z[hit[good]] - measured[good]) * 1000
    # Secondary estimate only. Do not discard discontinuities from the primary metric.
    hit = hit[good]
    u, v = u[hit] - .5, v[hit] - .5
    inside = (u >= 0) & (u < w - 1) & (v >= 0) & (v < h - 1)
    u, v, hit = u[inside], v[inside], hit[inside]
    a, b = u.astype(int), v.astype(int)
    xx, yy = a[:, None] + [0, 1, 0, 1], b[:, None] + [0, 0, 1, 1]
    patch = depth[yy, xx].astype(float)
    good = np.all((level[yy, xx] == 2) & np.isfinite(patch) & (patch > 0), axis=1)
    good[good] &= np.ptp(patch[good], axis=1) <= .075
    du, dv = (u - a)[good], (v - b)[good]
    lt, rt, lb, rb = (1 / patch[good]).T
    inv = (1 - dv) * ((1 - du) * lt + du * rt) + dv * ((1 - du) * lb + du * rb)
    smooth[hit[good]] = (z[hit[good]] - 1 / inv) * 1000
    return error, smooth


def match(x, y, z, added):
    """Closest original pixel within 12 px and 100 mm in the same frame and stratum, with replacement."""
    new = np.flatnonzero(added)
    base = np.flatnonzero(~added)
    if not len(new) or not len(base):
        return new[:0], new[:0]
    lookup = np.full((192, 256), -1, dtype=int)
    lookup[y[base], x[base]] = base
    dy, dx = OFFSETS
    a, b = x[new, None] + dx, y[new, None] + dy
    candidate = lookup[b.clip(0, 191), a.clip(0, 255)]
    valid = ((a >= 0) & (a < 256) & (b >= 0) & (b < 192) & (candidate >= 0)
             & (np.abs(z[candidate] - z[new, None]) <= .10))
    ok = valid.any(axis=1)
    return candidate[ok, valid[ok].argmax(axis=1)], new[ok]


OFFSETS = np.array(sorted([(i, j) for i in range(-12, 13, 2) for j in range(-12, 13, 2)
                           if 0 < i*i + j*j <= 144], key=lambda p: p[0]**2 + p[1]**2)).T


def regions():
    polygons = defaultdict(list)
    with benchmark_file("beam-slope-regions.csv").open() as f:
        for row in csv.DictReader(f):
            key = (int(row["scan"]), int(row["frame"]))
            polygon = np.fromstring(row["vertices_xy"], sep=" ", dtype=float).reshape(-1, 2)
            polygons[key].append((row["region"], polygon))
    return polygons


def zones():
    """Sparse manually sourced registry masks, independent of the two observation sets."""
    masks = defaultdict(list)
    with benchmark_file("beam-slope-zones.csv").open() as f:
        for row in csv.DictReader(f):
            key = (int(row["scan"]), int(row["frame"]))
            indices = np.fromstring(row["pixel_indices"], sep=" ", dtype=int)
            masks[key].append((int(row["zone"]), indices))
    return masks


def zone_labels(rows, flags, z):
    mask = np.zeros(flags.size, np.uint8)
    for code, indices in rows:
        if (code not in (1, 2, 3) or (indices < 0).any() or (indices >= mask.size).any()
                or mask[indices].any() or len(np.unique(indices)) != len(indices)):
            raise BenchmarkError("Invalid or overlapping source zones")
        depths = z.ravel()[indices]
        if not ((depths >= 2.5) & (depths <= 5)).all():
            raise BenchmarkError("Source zone does not match the archived depth")
        mask[indices] = code
    return mask.reshape(flags.shape)


def inside(x, y, polygon):
    mask = np.zeros_like(x, dtype=bool)
    ax, ay = polygon[-1]
    for bx, by in polygon:
        if ay != by:
            mask ^= ((ay > y) != (by > y)) & (x < (bx - ax) * (y - ay) / (by - ay) + ax)
        ax, ay = bx, by
    return mask


class Metrics:
    def __init__(self):
        self.errors = []
        self.smooth = []
        self.testable = self.count = 0
        self.frames = set()

    def add(self, key, has_pose, err, fine):
        if not len(err):
            return
        self.frames.add(key)
        self.count += len(err)
        self.testable += len(err) if has_pose else 0
        self.errors.append(err[np.isfinite(err)].astype(np.float32))
        self.smooth.append(fine[np.isfinite(fine)].astype(np.float32))

    def summary(self):
        error = np.concatenate(self.errors) if self.errors else np.empty(0)
        fine = np.concatenate(self.smooth) if self.smooth else np.empty(0)
        def stats(a):
            if not len(a):
                return ["", "", 0, 0, 0]
            q = np.percentile(np.abs(a), [50, 95])
            return [round(float(x), 2) for x in q] + [np.sum(np.abs(a) <= 25), np.sum(a < -50), np.sum(a > 50)]
        return [len({s for s, _ in self.frames}), len(self.frames), self.count, self.testable, len(error), *stats(error), len(fine), *stats(fine)]


def measure(metrics, key, group, has_pose, x, y, z, added, errors, smooth):
    for name, mask in (("original", ~added), ("extra", added)):
        metrics[group, name].add(key, has_pose, errors[mask], smooth[mask])
    a, b = match(x, y, z, added)
    paired = np.isfinite(errors[a]) & np.isfinite(errors[b])
    both_fine = np.isfinite(smooth[a]) & np.isfinite(smooth[b])
    for name, index in (("paired_original", a), ("paired_extra", b)):
        metrics[group, name].add(key, has_pose, errors[index[paired]], np.where(both_fine, smooth[index], np.nan)[paired])


def confirm(metrics, key, group, labels, past, future, smooth):
    known = labels & np.isfinite(past)
    for name, mask in (("eligible", labels), ("observed", known), ("accepted", known & (np.abs(past) <= 25)),
                       ("rejected", known & (np.abs(past) > 25))):
        metrics["third_" + group, name].add(key, True, future[mask], smooth[mask])


def published_pixels(added, order, offset):
    """The map replay numbers slope additions globally in frame, row, column order."""
    pixels = np.flatnonzero(added)
    lo, hi = order.searchsorted([offset, offset + len(pixels)])
    result = np.zeros(len(added), dtype=bool)
    result[pixels[order[lo:hi] - offset]] = True
    return result


def check_gaps(root, output):
    """Separate diagnostic. Compare to an artificial bridge and to every eligible view."""
    writer = csv.writer(output, lineterminator="\n")
    writer.writerow(["scan", "frame", "x", "y", "bridge_delta_mm", "both_high", "views", "min_abs_mm"])
    for (scan, i), polygons in regions().items():
        if not any(label == "detail_gap" for label, _ in polygons):
            continue
        frames = np.memmap(root / f"{scan}.depth", mode="r", dtype=LAYOUT)
        rows = json.loads((root / f"{scan}.json").read_text())
        poses = np.array([row["pose"] for row in rows]).reshape(-1, 4, 4).transpose(0, 2, 1)
        times = np.array([row["elapsed"] for row in rows])
        frame = frames[i]
        z = frame["z"].astype(float)
        y, x = np.indices(z.shape)
        pipe = np.zeros_like(z, dtype=bool)
        gap = pipe.copy()
        for label, polygon in polygons:
            if label == "detail_pipe":
                pipe |= inside(x + .5, y + .5, polygon)
            if label == "detail_gap":
                gap |= inside(x + .5, y + .5, polygon)
        v, u = np.nonzero(gap & (frame["flags"] == 2))
        points = world(poses[i], rows[i]["intrinsics"], u, v, z[v, u])
        estimates = [compare(points, poses[j], rows[j]["intrinsics"], frames[j]["z"], frames[j]["level"])[0]
                     for j in eligible(poses, times, i)]
        for column, row, residuals in zip(u, v, zip(*estimates) if estimates else [()] * len(u)):
            # Closest labelled pipe pixels in this column on either side of the gap.
            edges = np.flatnonzero(pipe[:, column])
            top, bottom = edges[edges < row][-1], edges[edges > row][0]
            high = min(frame["level"][top, column], frame["level"][bottom, column]) == 2
            t = (row - top) / (bottom - top)
            bridge = 1 / ((1 - t) / z[top, column] + t / z[bottom, column])
            errors = [abs(e) for e in residuals if np.isfinite(e)]
            writer.writerow([scan, i, column, row, round((z[row, column] - bridge) * 1000, 2),
                             int(high), len(errors), round(min(errors), 2) if errors else ""])


def replay(root, maps=None):
    polygons, masks = regions(), zones()
    if maps and (root / "sample.json").read_bytes() != (maps / "sample.json").read_bytes():
        raise BenchmarkError("Geometry and map runs used different archives")
    metrics = defaultdict(Metrics)
    counts = np.zeros(3, dtype=np.int64)
    for scan in range(1, 16):
        calibration = json.loads((root / f"{scan}.json").read_text())
        frames = np.memmap(root / f"{scan}.depth", mode="r", dtype=LAYOUT)
        if len(calibration) != len(frames):
            raise BenchmarkError("Incomplete depth export")
        orders = {}
        if maps:
            for arm in ("kept", "filled"):
                order = np.asarray(json.loads((maps / f"{scan}.{arm}").read_text()), dtype=int)
                if order.ndim != 1 or (order < 0).any() or (np.diff(order) <= 0).any():
                    raise BenchmarkError("Invalid candidate ordering")
                orders[arm] = order
        offset = 0
        poses = np.array([row["pose"] for row in calibration]).reshape(-1, 4, 4).transpose(0, 2, 1)
        times = np.array([row["elapsed"] for row in calibration])
        ks = [row["intrinsics"] for row in calibration]
        for i, frame in enumerate(frames):
            key = scan, i
            flags = frame["flags"]
            counts += [1, np.count_nonzero(flags == 1), np.count_nonzero(flags == 2)]
            y, x = np.nonzero((flags > 0) & (frame["z"] >= 2.5) & (frame["z"] <= 5))
            z = frame["z"][y, x].astype(float)
            added = flags[y, x] == 2
            published = {arm: published_pixels(added, order, offset) for arm, order in orders.items()}
            offset += added.sum()
            points = world(poses[i], ks[i], x, y, z)
            j = reference(poses, times, i)
            if j is not None:
                errors, smooth = compare(points, poses[j], ks[j], frames[j]["z"], frames[j]["level"])
            else:
                errors = smooth = np.full(len(points), np.nan)
            triplet = holdout(poses, times, i) if added.any() else None
            if triplet:
                prev, nxt = triplet
                past, _ = compare(points[added], poses[prev], ks[prev], frames[prev]["z"], frames[prev]["level"])
                future, fine = compare(points[added], poses[nxt], ks[nxt], frames[nxt]["z"], frames[nxt]["level"])
            else:
                future = fine = np.full(added.sum(), np.nan)

            def record(group, mask):
                measure(metrics, key, group, j is not None, x[mask], y[mask], z[mask], added[mask],
                        errors[mask], smooth[mask])
                # Only a different, later view can test a gate that has already consumed a past view.
                for arm, present in published.items():
                    selection = (mask & present)[added]
                    metrics["map_" + group, arm].add(key, triplet is not None, future[selection], fine[selection])
                if triplet:
                    confirm(metrics, key, group, mask[added], past, future, fine)

            record("all", np.ones(len(points), bool))
            for label, polygon in polygons.pop(key, []):
                record("image_" + label, inside(x + .5, y + .5, polygon))
            if key in masks:
                labels = zone_labels(masks.pop(key), flags, frame["z"])[y, x]
                for code, group in [(1, "axis_pipe"), (2, "axis_node"), (3, "ambiguous")]:
                    record(group, labels == code)
            for name, mask in (("original", ~added), ("extra", added)):
                metrics[f"scan_{scan:02}", name].add(key, j is not None, errors[mask], smooth[mask])
        if any(len(order) and order[-1] >= offset for order in orders.values()):
            raise BenchmarkError("Candidate count differs between geometry and map runs")
    if polygons or masks or counts[0] != 4287 or counts[2] != metrics["all", "extra"].count:
        raise BenchmarkError("Unexpected sample, invalid region or out-of-band candidate")
    return metrics


def report(metrics, output):
    writer = csv.writer(output, lineterminator="\n")
    stats = ["compared", "median_mm", "p95_mm", "within25", "front50", "behind50"]
    writer.writerow(["region", "set", "scans", "frames", "rays", "has_pose", *stats, *["smooth_" + x for x in stats]])
    for key, values in sorted(metrics.items()):
        writer.writerow([*key, *values.summary()])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="Set BEAM_QUALITY_BENCHMARKS to the directory of the private CSV masks.")
    parser.add_argument("geometry", type=Path, help="BeamSlopeValidationTests run directory")
    parser.add_argument("--maps", type=Path, help="BeamSlopeMapTests run directory")
    parser.add_argument("--gaps", action="store_true", help="Output only the separate gap diagnostic")
    args = parser.parse_args()
    try:
        if args.gaps:
            check_gaps(args.geometry, sys.stdout)
        else:
            report(replay(args.geometry, args.maps), sys.stdout)
    except BenchmarkError as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, IndexError, TypeError, csv.Error):
        sys.exit("Unable to read slope data. Check the masks and completed run directories.")
