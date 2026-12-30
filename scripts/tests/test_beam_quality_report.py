import json
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
from beam_quality_report import summarize


def trial(repeat, arm, value=None, status="hit", **changes):
    return dict({
        "object": "o1", "route": "r1", "target": "span", "repeat": repeat,
        "order": "AB" if repeat % 2 else "BA", "arm": arm,
        "status": status, "reference_mm": 100, "measured_mm": value
    }, **changes)


class QualityReportTests(unittest.TestCase):
    def test_missing_pairs_and_refusals(self):
        rows = [trial(1, "A", 110), trial(1, "B", 100), trial(2, "A", status="refused"),
                trial(2, "B", 120, "wrong_layer"), trial(3, "B", 99)]
        result, = summarize(rows)["groups"]
        a, b = result["arms"]["A"], result["arms"]["B"]
        self.assertEqual(a["signed_error_mm"]["median"], 10)
        self.assertEqual(a["absolute_error_mm"]["count"], 1)
        self.assertEqual(a["missing"], 1)
        self.assertEqual(a["refusal_rate"], {"numerator": 1, "denominator": 2, "fraction": 0.5})
        self.assertEqual(b["wrong_layer_rate"]["denominator"], 3)
        self.assertEqual(b["wrong_layer_rate"]["numerator"], 1)
        self.assertEqual(b["absolute_error_mm"]["p95"], 20)
        self.assertEqual(result["one_sided_hit"], {"A": 0, "B": 2})
        self.assertEqual(result["paired_changes"]["absolute_error_mm"]["median"], -10)
        self.assertIsNone(result["pairs"][2]["change"]["absolute_error_mm"])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            summarize(rows + [rows[0]])

    def test_routes_pilot_spread_and_resources(self):
        rows = []
        for repeat, a, b in [(1, 105, 104), (2, 103, 100), (3, 101, 98)]:
            rows.extend([trial(repeat, "A", a, resources={"elapsed_s": repeat + 2}),
                         trial(repeat, "B", b, resources={"elapsed_s": repeat})])
        rows.append(trial(1, "B", status="refused", route="r2"))
        rows.append(trial(1, "A", status="missing", object="o2"))
        first, second, third = summarize(rows[::-1])["groups"]
        self.assertEqual(first["series"], "pilot")
        self.assertEqual(first["completed_pairs"], 3)
        changes = first["paired_changes"]["absolute_error_mm"]
        self.assertEqual([changes[k] for k in ("min", "median", "max")], [-3, -1, 1])
        self.assertEqual(first["paired_changes"]["resources"]["elapsed_s"]["median"], -2)
        self.assertEqual(first["pairs"][0]["A"]["measured_mm"], 105)
        self.assertIsNone(second["arms"]["B"]["absolute_error_mm"]["median"])
        self.assertIsNone(third["arms"]["A"]["refusal_rate"]["fraction"])
        self.assertEqual(second["completed_pairs"], 0)

    def test_missing_resources_and_observed_refusal(self):
        rows = [trial(1, "A", 100, resources={"elapsed_s": 0}),
                trial(1, "B", status="refused", resources={"peak_memory_mb": 12}),
                trial(2, "A", status="missing"), trial(2, "B", status="missing")]
        group, = summarize(rows)["groups"]
        self.assertEqual(group["completed_pairs"], 1)
        self.assertEqual(group["pairs"][0]["change"]["refused"], 1)
        self.assertEqual(group["one_sided_hit"], {"A": 1, "B": 0})
        self.assertIsNone(group["pairs"][1]["change"]["refused"])
        self.assertEqual(group["arms"]["A"]["resources"]["elapsed_s"]["min"], 0)
        for dist in group["paired_changes"]["resources"].values():
            self.assertEqual(dist["count"], 0)
            self.assertIsNone(dist["median"])

    def test_percentile_is_nearest_rank(self):
        rows = [trial(i, "A", 100 + i) for i in range(1, 21)]
        errors = summarize(rows)["groups"][0]["arms"]["A"]["absolute_error_mm"]
        self.assertEqual([errors[k] for k in ("median", "p95", "max")], [10.5, 19, 20])

    def test_invalid_inputs(self):
        for rows in ([], [trial(1, "C", 10)], [trial(1, "A", float("nan"))],
                     [trial(0, "A", 10)], [trial(1, "A", 10, "refused")],
                     [trial(1, "A", 10), trial(1, "B", 10, reference_mm=101)],
                     [trial(1, "A", 10), trial(1, "B", 10, order="BA")]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                summarize(rows)

    def test_cli(self):
        cmd = [sys.executable, str(SCRIPTS / "beam_quality_report.py"), "-"]
        ok = subprocess.run(cmd, input=json.dumps([trial(1, "A", 100)]),
                            text=True, capture_output=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertEqual(json.loads(ok.stdout)["schema_version"], 1)
        bad = subprocess.run(cmd, input="[]", text=True, capture_output=True)
        self.assertNotEqual(bad.returncode, 0)
