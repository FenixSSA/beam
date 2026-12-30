import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


@unittest.skipUnless(shutil.which("zsh"), "The quality driver needs zsh")
class QualityDriverTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = pathlib.Path(work.name)

    def run_suite(self, name, *arguments, **env):
        return subprocess.run(
            ["zsh", str(ROOT / "scripts/test_beam_quality.zsh"), name, *arguments],
            cwd="/", capture_output=True, text=True, env={**os.environ, "TMPDIR": str(self.root), **env},
        )

    def test_unknown_suite_fails_with_diagnostic(self):
        result = self.run_suite("BeamUnknownTests")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unknown suite", result.stdout + result.stderr)

    def test_historical_runs_require_benchmarks_and_hide_input_paths(self):
        copies = self.root / "private location"
        copies.mkdir()
        for suite in ("BeamGeometryReplayTests", "BeamArchivedPointCloudTests",
                      "BeamSlopeMapTests", "BeamSlopeValidationTests"):
            with self.subTest(suite=suite):
                result = self.run_suite(suite, copies, BEAM_QUALITY_BENCHMARKS="")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("BEAM_QUALITY_BENCHMARKS", result.stdout)
                self.assertNotIn(copies.name, result.stdout + result.stderr)

    @unittest.skipUnless(sys.platform == "darwin", "The Swift alignment test needs macOS and full Xcode")
    def test_alignment_runs_real_checks_and_records_result(self):
        result = self.run_suite("BeamScanAlignmentTests")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        path = next(line[4:] for line in result.stdout.splitlines() if line.startswith("log="))
        log = pathlib.Path(path).read_text()
        for field in ["revision=", "command=", "exit=0", "Beam scan alignment checks passed"]:
            self.assertIn(field, log)

    def test_unavailable_compiler_fails_with_recorded_status(self):
        result = self.run_suite("BeamScanAlignmentTests", DEVELOPER_DIR="/missing-beam-test-xcode")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"exit={result.returncode}", result.stdout)
        self.assertNotIn("Beam scan alignment checks passed", result.stdout)
