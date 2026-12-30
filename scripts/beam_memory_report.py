#!/usr/bin/env python3
"""Summarize Beam's local iPhone memory trace and optionally export the curve."""
import argparse
import csv
from collections import Counter, defaultdict
import math
import json
from pathlib import Path
from statistics import median
import sys


STAGES = {
    "session": "launch",
    "preview": "preview",
    "preview_begin": "preview",
    "reconstruction_begin": "reconstruction",
    "model_phase": "reconstruction",
    "reconstruction_end": "model_ready",
    "obj_export_begin": "obj",
    "obj_export_end": "obj_ready",
    "cloud_export_begin": "cloud",
    "cloud_export_end": "cloud_ready",
    "record_begin": "record",
    "stop_begin": "stop",
    "stop_end": "stopped",
    "save_begin": "save",
    "save_end": "saved",
    "texture_build_begin": "texture_build",
    "texture_build_end": "texture_built",
    "geometry_build_begin": "geometry_build",
    "geometry_build_end": "geometry_built",
    "refined_save_begin": "refined_save",
    "refined_save_end": "refined_saved",
    "obj_begin": "obj",
    "obj_end": "obj_ready",
    "open_begin": "open",
    "open_end": "opened",
    "close_begin": "close",
    "close_end": "closed",
}


def read_trace(path):
    rows = []
    with path.open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError as error:
                if line.endswith("\n"):
                    raise ValueError(f"Invalid JSON at line {number}") from error
                print(f"Skipped unfinished line {number}", file=sys.stderr)
    rows.sort(key=lambda row: row["elapsed_s"])
    if not rows or rows[0]["event"] != "session" or rows[0].get("data", {}).get("schema") not in (1, 2):
        raise ValueError("Expected a Beam telemetry session with schema 1 or 2")
    return rows


def distribution(values):
    values = [round(value, 4) for value in values]
    ordered = sorted(values)
    n = len(values)
    result = {"count": n, "max": ordered[-1] if n else None}
    for rank in (50, 95, 99):
        result[f"p{rank}"] = ordered[(rank * n - 1) // 100] if n else None
    if n < 100:
        result["values"] = values
    return result


def intervals_ms(times):
    return distribution((b - a) / 1000 for a, b in zip(times, times[1:]))


def timeline(events, column):
    for _, data in events["timeline"]:
        yield from data.get(column, [])


def coverage_gpu_report(samples):
    """Compare only complete ABBA groups from one recording, independent of callback order."""
    groups = defaultdict(list)
    for _, data in samples:
        groups[data["sample"] // 4].append(data)
    base, grid, differences = [], [], []
    for rows in groups.values():
        rows.sort(key=lambda r: r["sample"])
        if [r["sample"] % 4 for r in rows] != [0, 1, 2, 3]:
            continue
        if any(r.get("prepared") is not arm or r.get("requested") is not arm
               or not math.isfinite(r["gpu_ms"]) or r["gpu_ms"] <= 0
               for r, arm in zip(rows, (False, True, True, False))):
            continue
        a, b, c, d = (r["gpu_ms"] for r in rows)
        base.extend([a, d])
        grid.extend([b, c])
        differences.append((a + d - b - c) / 2)
    return {"excluded_groups": len(groups) - len(differences), "base_ms": distribution(base),
            "grid_ms": distribution(grid), "saved_ms_per_frame": distribution(differences)}


def display_report(events):
    # A presented handler may arrive in a later sample, or even during another pass.
    # Resolve the IDs within a recording before ordering actual display times.
    draws = {}
    for identifier, submitted, captured, revision, coverage, points in timeline(events, "submissions"):
        if identifier in draws:
            raise ValueError("Duplicate Metal submission")
        draws[identifier] = (submitted, captured, coverage)
    callbacks = set()
    presented = []
    latencies = []
    first_by_coverage = {}
    orphan = duplicate = skipped = invalid = 0
    for identifier, time in timeline(events, "presentations"):
        if identifier not in draws:
            orphan += 1
            continue
        if identifier in callbacks:
            duplicate += 1
            continue
        callbacks.add(identifier)
        submitted, captured, coverage = draws[identifier]
        if time == 0:
            skipped += 1
            continue
        if time < submitted or time < 0:
            invalid += 1
            continue
        presented.append(time)
        if 0 <= captured <= submitted:
            latencies.append((time - captured) / 1000)
        else:
            invalid += 1
        if coverage is not None:
            first_by_coverage[coverage] = min(first_by_coverage.get(coverage, time), time)
    delays = []
    unpublished = missing = 0
    for stamp, data in events["coverage_published"]:
        if data.get("ok") is not True:
            unpublished += 1
            continue
        time = first_by_coverage.get(data["blocks"])
        if time is None:
            missing += 1
        elif time < round(stamp * 1e6):
            invalid += 1
        else:
            delays.append((time - round(stamp * 1e6)) / 1000)
    return {
        "submitted": len(draws), "presented": len(presented), "unpresented": skipped,
        "missing_callback": len(draws) - len(callbacks), "orphan_callback": orphan, "duplicate_callback": duplicate,
        "clock_mismatch": invalid, "coverage_without_presentation": missing, "coverage_failed": unpublished,
        "interval_ms": intervals_ms(sorted(presented)), "capture_to_present_ms": distribution(latencies),
        "coverage_to_first_present_ms": distribution(delays),
    }


def thermal_time(samples, start, end):
    if end is None or end < start:
        return None
    result = {key: 0 for key in ("nominal", "fair", "serious", "critical")}
    # Hold a known reading only until the next one. Gaps over three sampling
    # periods could include a suspended process and are not heat measurements.
    for i, sample in enumerate(samples):
        at = sample["elapsed_s"]
        if at >= end:
            break
        until = min(end, samples[i + 1]["elapsed_s"]) if i + 1 < len(samples) else end
        state = sample.get("thermal")
        if state in result and 0 <= until - at <= 1.5:
            result[state] += max(0, until - max(at, start))
    result["unknown"] = max(0, end - start - sum(result.values()))
    return {key: round(seconds, 4) for key, seconds in result.items()}


def writing_report(events, epoch):
    published = events["block_published"]
    blocks = {data.get("physical_block", data["blocks"]): stamp for stamp, data in published}
    # Frame timestamps are camera uptime, not wall-clock seconds. Resolve them
    # to the same time base as the telemetry batches before joining.
    committed_writes = [(t, data) for t, data in events["frame_written"] if data["block"] in blocks]
    written = {round((data["capture_s"] - epoch) * 1e6): blocks[data["block"]]
               for _, data in committed_writes}
    committed = {}
    queue_peak = None
    previous = start = None
    distance = 0
    valid = True
    rejected = False
    distances, intervals, rejected_distances = [], [], []
    reasons = Counter()
    unknown = 0
    for index, captured, revision, status, queue, step in timeline(events, "admissions"):
        if queue is not None:
            queue_peak = queue if queue_peak is None else max(queue_peak, queue)
        reasons[status] += 1
        if start is not None:
            if status in ("backpressure", "unavailable", "no_depth"):
                rejected = True
            if step is None or step < 0 or previous != (index - 1, revision):
                valid = False
            else:
                distance += step
        previous = index, revision
        if status != "accepted" or captured not in written:
            continue
        if captured in committed:
            raise ValueError("Duplicate committed frame")
        committed[captured] = written[captured]
        if start is not None:
            if valid and captured > start:
                distances.append(distance / 1e6)
                intervals.append((captured - start) / 1000)
                if rejected:
                    rejected_distances.append(distance)
            else:
                unknown += 1
        start, distance, valid, rejected = captured, 0, True, False
    initial = events["record_begin"][0][1]
    final = events["save_end"][0][1] if events["save_end"] else {}
    matches = None
    if all(key in initial for key in ("initial_frames", "initial_blocks")) and all(
            key in final for key in ("committed_frames", "committed_blocks")):
        expected_blocks = list(range(initial["initial_blocks"] + 1, final["committed_blocks"] + 1))
        frames = initial["initial_frames"]
        counts = Counter(data["block"] for _, data in committed_writes)
        ordered = True
        for _, data in published:
            count = counts[data.get("physical_block", data["blocks"])]
            frames += count
            if count < 1 or frames != data.get("frames"):
                ordered = False
        matches = (ordered and frames == final["committed_frames"]
                   and [data["blocks"] for _, data in published] == expected_blocks
                   and len(blocks) == len(published) and len(committed_writes) == len(written) == len(committed))
    stop = events["stop_begin"][0][0] if events["stop_begin"] else None
    duration = stop - events["record_begin"][0][0] if stop is not None else None
    rate = None
    if duration and duration > 0 and "archive_bytes" in final and "initial_bytes" in initial:
        growth = final["archive_bytes"] - initial["initial_bytes"]
        if growth >= 0:
            rate = round(growth * 60 / duration / 1e6, 4)
    stages = {}
    for event, names in [("frame_written", ("copy", "pack", "codec", "write")), ("candidate_score", ("score",)),
                         ("block_published", ("sync", "index")),
                         ("coverage_published", ("projection", "transaction"))]:
        for name in names:
            field = name + "_ms"
            stages[name] = distribution(data[field] for _, data in events[event] if data.get(field) is not None)
    return {
        "admission_counts": dict(reasons), "queue_peak_frames": queue_peak,
        "committed_frames": len(committed), "committed_blocks": len(blocks), "matches_index": matches,
        "uncommitted_acceptances": reasons["accepted"] - len(committed),
        "record_gaps": {"distance_m": distribution(distances), "interval_ms": distribution(intervals),
                        "unknown": unknown, "path_with_rejections_m": sum(rejected_distances) / 1e6 if distances else None},
        "commit_interval_ms": intervals_ms([round(t * 1e6) for t, _ in published]),
        "capture_to_commit_ms": distribution((round(t * 1e6) - captured) / 1000
                                              for captured, t in committed.items() if 0 <= captured <= round(t * 1e6)),
        "wal_peak_bytes": max((data["wal_bytes"] for _, data in events["coverage_published"]
                               if data.get("wal_bytes") is not None), default=None),
        "stages_ms": stages, "archive_MB_per_min": rate,
    }


def recording_report(events, session, samples, energy):
    start = events["record_begin"][0][0]
    stop = events["stop_begin"][0][0] if events["stop_begin"] else None
    ready = next((t for t, data in events["viewer_ready"] if data.get("points", 0) > 0), None)
    shown = events["viewer_presented"][0][1]["presented_us"] / 1e6 if events["viewer_presented"] else None
    saved = events["save_end"][0][0] if events["save_end"] else None

    def since_stop(t):
        return round((t - stop) * 1000, 4) if stop is not None and t is not None and t >= stop else None

    display = display_report(events)
    display["available"] = session.get("presentation_supported", True)
    writer = writing_report(events, session["epoch_uptime_s"])
    duration = stop - start if stop is not None else None
    if shown is None:
        presentation = "unknown"
    elif shown == 0:
        presentation = "skipped"
    elif ready is None or since_stop(shown) is None:
        presentation = "unverified"
    else:
        presentation = "presented"

    def rate(count):
        return round(count / duration, 4) if duration and duration > 0 else None

    candidates = [data for _, data in events["candidate_score"]]
    proposals = [data for data in candidates if "burst_decision" in data]
    extra = [data for data in proposals if data["burst_decision"] == "additional"]
    return {
        **writer, "display": display,
        "coverage_gpu": coverage_gpu_report(events["coverage_gpu"]),
        "stop_to_save_ms": since_stop(saved), "stop_to_ready_ms": since_stop(ready),
        "viewer_presentation": presentation,
        "stop_to_present_ms": since_stop(shown) if presentation == "presented" else None,
        "candidate_reasons": dict(Counter(data["reason"] for data in candidates)),
        "burst_proposals": dict(Counter(data["burst_decision"] for data in proposals)),
        "burst_extra_raw_bytes": sum(data["burst_estimated_raw_bytes"] for data in extra) if proposals else None,
        "preview_target_fps": dict(Counter(data["preview_target_fps"] for data in candidates
                                           if "preview_target_fps" in data)),
        "preview_map_stride": dict(Counter(data["preview_map_stride"] for data in candidates
                                           if "preview_map_stride" in data)),
        "thermal_time_s": thermal_time(samples, start, stop), "energy_j": energy,
        "camera_fps": rate(sum(writer["admission_counts"].values())) if writer["admission_counts"] else None,
        "presentation_fps": rate(display["presented"]) if display["available"] and display["submitted"] else None,
        "archive_fps": rate(writer["committed_frames"]) if writer["matches_index"] else None,
    }


def stop_timings(passes):
    return {name: distribution(entry[key] for entry in passes if entry.get(key) is not None)
            for name, key in (("save", "stop_to_save_ms"), ("ready", "stop_to_ready_ms"),
                              ("present", "stop_to_present_ms"))}


def section_report(markers):
    # CPU completion can be logged after the Metal handler. Match by operation
    # ID first. The slowest stage is from the observed p95 operation itself.
    presented = {m["section_id"]: m for m in markers if m["event"] == "pipe_section_presented"
                 and m.get("presented_us", 0) > 0 and m.get("touch_to_present_ms", 0) > 0}
    buckets = defaultdict(list)
    for m in markers:
        if m["event"] == "pipe_section":
            action = "move" if m["replacing"] else "tap"
            buckets[f"v{m['version']}_{action}"].append(m)
    stages = ("pick", "queue", "read", "normals", "smoothing", "axis", "section", "diagnostics",
              "validation", "ui", "draw")
    result = {}
    for name, records in buckets.items():
        measured = [m for m in records if m["outcome"] == "measured"]
        shown = [{**m, **presented[m["section_id"]]} for m in measured if m["section_id"] in presented]
        shown.sort(key=lambda m: m["touch_to_present_ms"])
        p95 = None
        if shown:
            sample = shown[(95 * len(shown) - 1) // 100]
            values = {key: sample[key + "_ms"] for key in stages}
            dominant = max(values, key=values.get)
            p95 = {"section_id": sample["section_id"], "stage": dominant,
                   "share_percent": round(100 * values[dominant] / sample["touch_to_present_ms"], 2),
                   "stages_ms": values}
        result[name] = {
            "outcomes": dict(Counter(m["outcome"] for m in records)),
            "compute_ms": distribution(m["compute_ms"] for m in measured),
            "touch_to_ready_ms": distribution(m["touch_to_ready_ms"] for m in measured if "touch_to_ready_ms" in m),
            "touch_to_present_ms": distribution(m["touch_to_present_ms"] for m in shown),
            "p95_operation": p95,
        }
    return result


def library_open_report(markers):
    """Card selection to enabled controls. Do not mix in post-stop or history viewers."""
    groups = defaultdict(list)
    requested = begin = None
    failed = incomplete = 0
    for item in markers:
        event = item["event"]
        if event == "library_open_requested":
            incomplete += int(requested is not None)
            requested = item["elapsed_s"]
            begin = None
            source = "unknown"
        elif requested is None:
            continue
        elif event == "open_begin" and begin is None:
            begin = item["elapsed_s"]
            frames = item.get("archived_frames", "unknown")
        elif event == "open_read_begin":
            source = "replay"
        elif event == "open_cached_overview":
            source = "cached"
        elif event == "open_end":
            if item.get("ok") is False:
                failed += 1
            elif begin is None or item.get("ok") is not True:
                incomplete += 1
            else:
                groups[f"{frames}_frames_{source}"].append(
                    ((begin - requested) * 1000, (item["elapsed_s"] - requested) * 1000))
            requested = None
        elif event in ("close_begin", "record_begin", "stop_begin"):
            incomplete += 1
            requested = None
    return {"failed": failed, "incomplete": incomplete + int(requested is not None),
            "groups": {key: {"to_open_begin_ms": distribution(a for a, _ in rows),
                             "to_ready_ms": distribution(b for _, b in rows)}
                       for key, rows in groups.items()}}


def analyze(rows, session_index, energies=None):
    recordings = defaultdict(lambda: defaultdict(list))
    stage = "launch"
    view = None
    passes, samples, markers, closings = [], [], [], []
    active_pass = None
    stage_samples = {}
    recording_samples = {}
    previous_sample_time = None
    close = None
    for row in rows:
        event = row["event"]
        stamp = row["elapsed_s"]
        data = row.get("data", {})
        recording_id = data.get("recording")
        # Legacy capture_button markers use the same name for a boolean.
        if isinstance(recording_id, str):
            recordings[recording_id][event].append((stamp, data))
        if event == "timeline":
            continue
        if event in STAGES:
            stage = event.replace("_end", "_failed") if data.get("ok") is False else STAGES[event]
            close = None
        if "live_view" in data:
            view = data["live_view"]
        if event == "record_begin":
            active_pass = {"pass_index": len(passes) + 1, "start_s": stamp, "views": [view] if view else []}
            if isinstance(recording_id, str):
                active_pass["recording_id"] = recording_id
            passes.append(active_pass)
        elif event == "view" and active_pass and view not in active_pass["views"]:
            active_pass["views"].append(view)
        elif event == "stop_begin" and active_pass:
            active_pass["duration_s"] = round(stamp - active_pass["start_s"], 3)
            active_pass = None
        elif event == "close_end" and data.get("ok"):
            close = {"elapsed_s": stamp, "samples_15_to_20_s": []}
            closings.append(close)

        if event == "sample":
            recording = active_pass if stage == "record" else None
            sample = {
                "session_index": session_index, "pass_index": recording["pass_index"] if recording else None,
                "elapsed_s": stamp, "unix_ms": row.get("unix_ms"), "stage": stage,
                "live_view": view if stage in ("preview", "record") else None,
                "full_record_interval": previous_sample_time >= recording["start_s"]
                if recording and previous_sample_time is not None else False,
                **data,
            }
            previous_sample_time = stamp
            samples.append(sample)
            stage_samples.setdefault(stage, []).append(sample)
            if recording:
                recording_samples.setdefault(recording["pass_index"], []).append(sample)
            if close and 15 <= stamp - close["elapsed_s"] <= 20 and "footprint_bytes" in data:
                close["samples_15_to_20_s"].append(data["footprint_bytes"])
        elif event != "session":
            markers.append({"event": event, "elapsed_s": stamp, **data})

    def peak(points):
        valid = [row for row in points if "footprint_bytes" in row]
        if not valid:
            return None
        sample = max(valid, key=lambda row: row["footprint_bytes"])
        fields = ("elapsed_s", "unix_ms", "stage", "pass_index", "live_view", "footprint_bytes",
                  "available_bytes", "thermal")
        return {key: sample[key] for key in fields if key in sample}

    def minimum(points, key):
        return min((row[key] for row in points if key in row), default=None)

    for entry in passes:
        recording_id = entry.get("recording_id")
        if recording_id:
            entry.update(recording_report(recordings[recording_id], rows[0]["data"],
                                          samples, (energies or {}).get(recording_id)))
        recorded = recording_samples.get(entry["pass_index"], [])
        full_intervals = [row for row in recorded if row["full_record_interval"]]
        captures = [row["capture_frames"] for row in full_intervals if "capture_frames" in row]
        entry["sample_count"] = len(recorded)
        entry["capture_frames_full_intervals"] = sum(captures) if captures else None
        entry["peak"] = peak(recorded)
        entry["min_available_bytes"] = minimum(recorded, "available_bytes")
        entry["thermal_states"] = list(dict.fromkeys(row["thermal"] for row in recorded if "thermal" in row))
        for key in ("capture_fps", "render_submission_fps"):
            rates = [row[key] for row in full_intervals if key in row]
            entry[f"median_{key}"] = round(median(rates), 2) if rates else None

    for entry in closings:
        values = entry.pop("samples_15_to_20_s")
        entry["sample_count"] = len(values)
        entry["residual_footprint_bytes"] = round(median(values)) if values else None

    summary = {
        "session": rows[0]["data"],
        "sample_count": len(samples),
        "footprint_peak": peak(samples),
        "min_available_bytes": minimum(samples, "available_bytes"),
        "lost_timeline_events": sum(row.get("lost_timeline_events", 0) for row in samples),
        "lost_markers": sum(row.get("lost_markers", 0) for row in samples),
        "stage_peaks": {stage: peak(points) for stage, points in stage_samples.items()},
        "recording_passes": passes,
        "stop_timings_ms": stop_timings(passes),
        "pipe_sections": section_report(markers),
        "library_open": library_open_report(markers),
        "close_residuals": closings,
        "markers": markers,
    }
    return summary, samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("traces", nargs="+", type=Path, help="beam-telemetry-*.ndjson files copied from the device")
    parser.add_argument("--csv", type=Path, help="write the labelled sample series to CSV")
    parser.add_argument("--energy-j", type=Path, help="JSON object mapping recording UUIDs to externally measured joules")
    args = parser.parse_args()
    try:
        sessions, samples = [], []
        energies = json.loads(args.energy_j.read_text()) if args.energy_j else {}
        if not isinstance(energies, dict) or any(type(v) not in (float, int) or not math.isfinite(v) or v < 0
                                                 for v in energies.values()):
            raise ValueError("Expected non-negative joules per recording UUID")
        for i, path in enumerate(args.traces, 1):
            summary, series = analyze(read_trace(path), session_index=i, energies=energies)
            sessions.append({"session_index": i, "source_file": path.name, **summary})
            samples.extend(series)
        known = {p["recording_id"] for s in sessions for p in s["recording_passes"] if "recording_id" in p}
        if set(energies) - known:
            raise ValueError("Energy input refers to an unknown recording")
        if args.csv:
            fields = list(dict.fromkeys(key for sample in samples for key in sample))
            inputs = args.traces + ([args.energy_j] if args.energy_j else [])
            if args.csv.resolve() in {path.resolve() for path in inputs}:
                raise ValueError("CSV path must differ from every input trace")
            with args.csv.open("w", encoding="utf-8", newline="") as stream:
                writer = csv.DictWriter(stream, fieldnames=fields)
                writer.writeheader()
                writer.writerows(samples)
        report = sessions[0] if len(sessions) == 1 else {
            "sessions": sessions,
            "pipe_sections": section_report([m for s in sessions for m in s["markers"]
                                             if m["event"].startswith("pipe_section")]),
            "stop_timings_ms": stop_timings([p for s in sessions for p in s["recording_passes"]]),
        }
        print(json.dumps(report, indent=2, ensure_ascii=False))
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.exit(2, f"{parser.prog}: {error}\n")


if __name__ == "__main__":
    main()
