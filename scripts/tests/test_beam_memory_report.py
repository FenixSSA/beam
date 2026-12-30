# SPDX-License-Identifier: Apache-2.0
"""Fixtures for opt-in camera, writer and presentation telemetry."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from beam_memory_report import analyze, read_trace


def event(elapsed, event, recording="A", **data):
    if recording is not None:
        data["recording"] = recording
    return dict(elapsed_s=elapsed, event=event, data=data)


def session(version=2):
    return event(0, "session", None, schema=version, epoch_uptime_s=100)


def summary(rows):
    return analyze(sorted(rows, key=lambda row: row["elapsed_s"]), 1)[0]


class MemoryReportTests(unittest.TestCase):
    def test_gpu_comparison_rejects_incomplete_blocks_and_fallbacks(self):
        rows = [session(), event(1, "record_begin", initial_frames=0, initial_blocks=0)]
        for sample in range(20):
            if sample == 6:
                continue
            prepared = sample % 4 in (1, 2)
            rows.append(event(1.5, "coverage_gpu", sample=sample, requested=prepared,
                              prepared=prepared and sample != 9,
                              gpu_ms=0 if sample == 15 else (2 if prepared else 3)))
        rows.append(rows[-1])  # A duplicate must not count twice or complete a pair.
        rows.append(event(2, "stop_begin"))
        result = summary(rows)["recording_passes"][0]["coverage_gpu"]
        self.assertEqual(result["excluded_groups"], 4)
        self.assertEqual(result["base_ms"]["values"], [3, 3])
        self.assertEqual(result["grid_ms"]["values"], [2, 2])
        self.assertEqual(result["saved_ms_per_frame"]["values"], [1])

    def test_library_timing_distinguishes_replay_cache_failure_and_interruption(self):
        rows = [session(), event(0.1, "open_begin", archived_frames=1), event(0.2, "open_end", ok=True),
                event(1, "library_open_requested"), event(1.3, "open_begin", archived_frames=5),
                event(1.4, "open_read_begin"), event(2, "open_end", ok=True),
                event(3, "library_open_requested"), event(3.25, "open_begin", archived_frames=5),
                event(3.3, "open_cached_overview"), event(3.5, "open_end", ok=True),
                event(4, "library_open_requested"), event(4.5, "open_begin", archived_frames=7),
                event(5, "open_end", ok=False), event(6, "library_open_requested")]
        result = summary(rows)["library_open"]
        self.assertEqual(result["incomplete"], 1)
        self.assertEqual(result["failed"], 1)
        self.assertEqual(result["groups"]["5_frames_replay"]["to_ready_ms"]["values"], [1000])
        self.assertEqual(result["groups"]["5_frames_cached"]["to_ready_ms"]["values"], [500])
        self.assertEqual(result["groups"]["5_frames_cached"]["to_open_begin_ms"]["p95"], 250)

    def test_section_stages_use_the_same_presented_operation(self):
        fields = dict(version=3, replacing=False, outcome="measured", read_ms=3, normals_ms=52, smoothing_ms=6,
                      axis_ms=3, section_ms=3, diagnostics_ms=2, validation_ms=1, compute_ms=70,
                      pick_ms=10, queue_ms=2, ui_ms=3, touch_to_ready_ms=85)
        trace = [session(), event(1, "pipe_section_presented", None, section_id="A", presented_us=1_000_000,
                                  touch_to_present_ms=100, draw_ms=15),
                 event(2, "pipe_section", None, section_id="A", **fields),
                 event(3, "pipe_section", None, section_id="B", **fields),
                 event(4, "pipe_section_presented", None, section_id="B", presented_us=0),
                 event(5, "pipe_section", None, section_id="C", version=3, replacing=True, outcome="no_axis")]
        analysis = summary(trace)["pipe_sections"]
        self.assertEqual(analysis["v3_tap"]["outcomes"], {"measured": 2})
        self.assertEqual(analysis["v3_tap"]["compute_ms"]["count"], 2)
        self.assertEqual(analysis["v3_tap"]["touch_to_present_ms"]["count"], 1)
        self.assertEqual(analysis["v3_tap"]["p95_operation"]["stage"], "normals")
        self.assertEqual(analysis["v3_tap"]["p95_operation"]["share_percent"], 52)
        self.assertEqual(analysis["v3_move"]["outcomes"], {"no_axis": 1})
        self.assertIsNone(analysis["v3_move"]["p95_operation"])

    def test_presented_vs_submitted(self):
        # Session B starts before the last callback from A. ID 1 is reused on purpose.
        trace = [
            session(), event(1, "record_begin"),
            event(1.011, "coverage_published", blocks=1, ok=True),
            event(1.033, "coverage_published", blocks=2, ok=True),
            event(1.5, "timeline", submissions=[
                [1, 1012000, 1000000, 3, 1, 2], [2, 1040000, 1030000, 3, 2, 2],
                [3, 1060000, 1050000, 3, None, 2], [4, 1080000, 1070000, 3, None, 3],
            ], presentations=[[1, 1020000], [2, 0]]),
            event(2, "stop_begin"), event(2.05, "save_end"),
            event(2.075, "viewer_ready", points=123),
            event(2.12, "viewer_presented", presented_us=2100000),
            event(2.15, "record_begin", "B"), event(2.2, "timeline", "B",
                submissions=[[1, 2170000, 2160000, 0, None, 0]], presentations=[[1, 2180000]]),
            event(2.3, "timeline", presentations=[[3, 1070000], [1, 1020000], [9, 1071000]]),
            event(2.5, "sample", None, render_submissions=5, lost_timeline_events=4),
        ]
        result = summary(trace)
        a, b = result["recording_passes"]
        display = a["display"]
        self.assertEqual(display["submitted"], 4)
        self.assertEqual(display["presented"], 2)
        self.assertEqual(display["missing_callback"], 1)
        self.assertEqual(display["unpresented"], 1)
        self.assertEqual(display["duplicate_callback"], 1)
        self.assertEqual(display["orphan_callback"], 1)
        self.assertEqual(display["interval_ms"]["p50"], 50)
        self.assertEqual(display["capture_to_present_ms"]["p95"], 20)
        self.assertEqual(display["coverage_to_first_present_ms"]["p99"], 9)
        self.assertEqual(display["coverage_without_presentation"], 1)
        self.assertEqual(a["stop_to_ready_ms"], 75)
        self.assertEqual(a["stop_to_present_ms"], 100)
        self.assertEqual(a["stop_to_save_ms"], 50)
        self.assertEqual(b["display"]["presented"], 1)
        self.assertIsNone(b["display"]["interval_ms"]["p50"])
        self.assertIsNone(b["stop_to_ready_ms"])
        self.assertEqual(result["lost_timeline_events"], 4)
        self.assertEqual(result["stop_timings_ms"]["ready"]["values"], [75])
        self.assertEqual(result["stop_timings_ms"]["present"]["count"], 1)

    def test_first_viewer_drawable_not_presented(self):
        # Build 104 delivered a zero presentedTime even with a completed GPU command.
        entry, = summary([
            session(), event(1, "record_begin"), event(2, "stop_begin"),
            event(2.1, "save_end"), event(2.3, "viewer_ready", points=140),
            event(2.4, "viewer_presented", presented_us=0),
            event(2.41, "viewer_first_render", ok=True),
        ])["recording_passes"]
        self.assertIsNone(entry["stop_to_present_ms"])
        self.assertEqual(entry["stop_to_ready_ms"], 300)
        self.assertEqual(entry["viewer_presentation"], "skipped")
        empty, = summary([
            session(), event(1, "record_begin"), event(2, "stop_begin"),
            event(2.1, "viewer_ready", points=0), event(2.2, "viewer_presented", presented_us=2200000),
        ])["recording_passes"]
        self.assertIsNone(empty["stop_to_ready_ms"])
        self.assertIsNone(empty["stop_to_present_ms"])

    def test_exclusions_and_wrong_index(self):
        rows = [
            session(), event(1, "record_begin", initial_frames=1, initial_blocks=1),
            event(1.1, "timeline", admissions=[[1, 1050000, 0, "accepted", 1, None]]),
            event(1.2, "frame_written", block=5, capture_s=101.05),
            event(1.3, "block_published", blocks=2, physical_block=5, frames=2),
            event(2, "stop_begin"), event(2.1, "save_end", committed_blocks=2, committed_frames=2),
        ]
        self.assertTrue(summary(rows)["recording_passes"][0]["matches_index"])
        rows[4]["data"]["frames"] = 3
        self.assertFalse(summary(rows)["recording_passes"][0]["matches_index"])

    def test_energy_input_and_candidate_timing(self):
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp, "trace.ndjson")
            energy = Path(temp, "energy.json")
            rows = [session(), event(1, "record_begin"), event(1.3, "candidate_score", reason="new_area",
                    status="skipped", score_ms=.52), event(2, "stop_begin")]
            file.write_text("".join(json.dumps(row) + "\n" for row in rows))
            cli = [sys.executable, "-B", str(Path(__file__).resolve().parents[1] / "beam_memory_report.py"),
                   str(file), "--energy-j", str(energy)]
            energy.write_text(json.dumps({"A": .2}))
            report = json.loads(subprocess.check_output(cli))
            entry, = report["recording_passes"]
            self.assertEqual(entry["energy_j"], .2)
            self.assertEqual(entry["stages_ms"]["score"]["values"], [.52])
            self.assertEqual(entry["candidate_reasons"], {"new_area": 1})
            for bad in ({"B": 1}, {"A": -1}, {"A": True}):
                energy.write_text(json.dumps(bad))
                self.assertNotEqual(subprocess.run(cli, capture_output=True).returncode, 0)

    def test_burst_proposals_do_not_count_as_recorded(self):
        rows = [session(), event(1, "record_begin")]
        for i, action in enumerate(("baseline", "additional", "thermal", "additional")):
            rows.append(event(1.1 + 0.25 * i, "candidate_score", reason="new_area", burst_decision=action,
                              burst_estimated_raw_bytes=10, burst_extra_raw_bytes=10, revision=i // 2,
                              preview_experiment="rate", preview_target_fps=20 if i == 2 else 32, preview_map_stride=1))
        rows.append(event(3, "stop_begin"))
        entry, = summary(rows)["recording_passes"]
        self.assertEqual(entry["burst_proposals"], {"baseline": 1, "additional": 2, "thermal": 1})
        self.assertEqual(entry["burst_extra_raw_bytes"], 20)
        self.assertEqual(entry["preview_target_fps"], {20: 1, 32: 3})
        self.assertEqual(entry["preview_map_stride"], {1: 4})
        self.assertEqual(entry["committed_frames"], 0)

    def test_gap_distance_and_thermal_time(self):
        # Delta path length in micrometres. No absolute camera positions in the trace.
        trace = [
            session(), event(0.1, "record_begin", initial_frames=5, initial_blocks=3, initial_bytes=1_000_000),
            event(0.1, "sample", None, thermal="fair", footprint_bytes=12),
            event(0.6, "sample", None, thermal="serious", footprint_bytes=64),
            event(1.1, "sample", None, thermal="critical", footprint_bytes=20),
            event(1.6, "sample", None, thermal="nominal", footprint_bytes=12),
            event(1.8, "timeline", admissions=[
                [1, 100000, 0, "accepted", 1, None], [2, 200000, 0, "accepted", 1, 0],
                [3, 300000, 0, "backpressure", 3, 200000], [4, 400000, 0, "unavailable", 2, 300000],
                [5, 500000, 0, "skipped", 2, 200000], [6, 600000, 0, "accepted", 3, 300000],
                [7, 700000, 1, "tracking", 0, None], [8, 900000, 1, "accepted", 1, None],
                [9, 1000000, 1, "accepted", 2, 0],  # queued, not committed
            ]),
            event(2.1, "stop_begin"), event(2.2, "save_end", committed_frames=9, committed_blocks=7,
                                                archive_bytes=3_000_000)
        ]
        for i, t in enumerate([0.1, 0.2, 0.6, 0.9], 4):
            trace.extend([event(t + .01, "frame_written", block=i, capture_s=t + 100, codec_ms=i),
                          event(t + .02, "block_published", blocks=i, frames=i + 2, sync_ms=.6),
                          event(t + .03, "coverage_published", blocks=i, ok=True, wal_bytes=3*i)])
        entry, = summary(trace)["recording_passes"]
        self.assertEqual(entry["admission_counts"]["accepted"], 5)
        self.assertEqual(entry["admission_counts"]["skipped"], 1)
        self.assertEqual(entry["committed_frames"], 4)
        self.assertEqual(entry["uncommitted_acceptances"], 1)
        self.assertTrue(entry["matches_index"])
        self.assertEqual(entry["record_gaps"]["distance_m"]["values"], [0, 1])
        self.assertEqual(entry["record_gaps"]["unknown"], 1)
        self.assertEqual(entry["record_gaps"]["interval_ms"]["max"], 400)
        self.assertEqual(entry["record_gaps"]["path_with_rejections_m"], 1)
        self.assertEqual(entry["thermal_time_s"], {"nominal": .5, "fair": .5, "serious": .5, "critical": .5, "unknown": 0})
        self.assertEqual(entry["peak"]["footprint_bytes"], 64)
        self.assertEqual(entry["queue_peak_frames"], 3)
        self.assertEqual(entry["wal_peak_bytes"], 21)
        self.assertEqual(entry["archive_MB_per_min"], 60)
        self.assertEqual(entry["stages_ms"]["codec"]["max"], 7)
        self.assertIsNone(entry["energy_j"])

    def test_missing_and_unsynchronised(self):
        trace = [
            session(), event(1, "record_begin"),
            event(1.1, "timeline", submissions=[[1, 1010000, 1234000, 0, None, 1]],
                  presentations=[[1, 1020000]]),
            event(1.45, "sample", None, thermal="serious"),
            event(4.5, "sample", None, thermal="nominal"), event(5, "stop_begin"),
        ]
        entry, = summary(trace)["recording_passes"]
        self.assertEqual(entry["display"]["capture_to_present_ms"]["count"], 0)
        self.assertEqual(entry["display"]["clock_mismatch"], 1)
        self.assertIsNone(entry["queue_peak_frames"])
        self.assertIsNone(entry["wal_peak_bytes"])
        self.assertIsNone(entry["matches_index"])
        self.assertIsNone(entry["archive_MB_per_min"])
        self.assertGreater(entry["thermal_time_s"]["unknown"], 3)

    def test_unavailable_simulator_outputs(self):
        rows = [session(), event(1, "record_begin"),
                event(1.4, "sample", None, render_submissions=13), event(2, "stop_begin")]
        rows[0]["data"]["presentation_supported"] = False
        entry, = summary(rows)["recording_passes"]
        self.assertIsNone(entry["presentation_fps"])
        self.assertFalse(entry["display"]["available"])
        self.assertIsNone(entry["camera_fps"])
        self.assertIsNone(entry["archive_fps"])

    def test_legacy_and_schema_check(self):
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp, "trace.ndjson")
            for version in (1, 2):
                rows = [session(version), event(1, "record_begin", None),
                        event(2, "sample", None, render_submissions=3), event(3, "stop_begin", None)]
                file.write_text("".join(json.dumps(row) + "\n" for row in rows))
                report = summary(read_trace(file))
                self.assertEqual(report["sample_count"], 1)
                self.assertNotIn("display", report["recording_passes"][0])
            file.write_text(json.dumps(session(3)))
            with self.assertRaisesRegex(ValueError, "schema"):
                read_trace(file)
