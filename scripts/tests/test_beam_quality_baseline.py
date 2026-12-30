# SPDX-License-Identifier: Apache-2.0
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import beam_quality_baseline as audit


def baseline(*arguments, **env):
    return subprocess.run([sys.executable, "-B", SCRIPTS / "beam_quality_baseline.py", *arguments],
                          capture_output=True, text=True, env={**os.environ, **env})


class SyntheticBaselineTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        (self.root / "frames.csv").write_text("scan,blocks,bytes,dt\n1,1,10,\n")
        self.scan = self.root / "sample location.beamscan"
        self.scan.mkdir()
        index = {"version": 3, "blocks": [{"frames": 1, "bytes": 10}]}
        (self.scan / "index.json").write_text(json.dumps(index))
        (self.scan / "block-0.rgbd").write_bytes(bytes(10))

    def test_copy_fingerprint_contains_no_source_name(self):
        result = baseline("copies", self.root, self.scan)
        self.assertEqual(result.returncode, 0, result.stderr)
        fingerprint = hashlib.sha256((self.scan / "index.json").read_bytes() + bytes(10)).hexdigest()
        self.assertEqual(json.loads(result.stdout), [{"ordinal": 1, "index_and_blocks_sha256": fingerprint}])

    def test_truncated_block_stops_before_metrics(self):
        (self.scan / "block-0.rgbd").write_bytes(bytes(9))
        result = baseline("copies", self.root, self.scan)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("scan 1, block 0", result.stderr)
        self.assertNotIn(self.scan.name, result.stderr)
        self.assertEqual(result.stdout, "")
        if os.environ.get("BEAM_QUALITY_BENCHMARKS"):
            replay = subprocess.run(["zsh", SCRIPTS / "beam_quality_baseline.zsh", self.root],
                                    capture_output=True, text=True)
            self.assertNotEqual(replay.returncode, 0)
            self.assertIn("scan 1, block 0", replay.stderr)
            self.assertNotIn(self.scan.name, replay.stderr)
            self.assertEqual(replay.stdout, "")

    def test_substituted_pair_rejected_even_if_totals_match(self):
        replay = self.root / "replay"
        replay.mkdir()
        for target in self.root, replay:
            (target / "frames.csv").write_bytes((self.root / "frames.csv").read_bytes())
            (target / "overview.csv").write_text("scan,points\n1,2\n")
            (target / "controlled.csv").write_text("ray,hit\n1,1\n2,0\n")
        audit.compare_rows(self.root, replay)
        (replay / "controlled.csv").write_text("ray,hit\n1,0\n2,1\n")
        with self.assertRaisesRegex(ValueError, "controlled.csv: 2 differing rows"):
            audit.compare_rows(self.root, replay)

    def test_missing_reference_requires_explicit_directory(self):
        result = baseline("tables", self.root, BEAM_QUALITY_BENCHMARKS="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("BEAM_QUALITY_BENCHMARKS", result.stderr)

    def test_changed_archive_rejected_before_extraction(self):
        with zipfile.ZipFile(self.root / audit.ARCHIVE, "w") as archive:
            archive.writestr("run.zsh", "exit 0")
        result = baseline("unpack", self.root, BEAM_QUALITY_BENCHMARKS=str(self.root))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256", result.stderr)
        self.assertNotIn(str(self.root), result.stderr)
        self.assertFalse((self.root / "run.zsh").exists())


@unittest.skipUnless(os.environ.get("BEAM_QUALITY_BENCHMARKS"), "Set BEAM_QUALITY_BENCHMARKS for the 1.20.5 audit")
class HistoricalBaselineTests(unittest.TestCase):
    def test_published_archive(self):
        result = subprocess.run(["zsh", SCRIPTS / "beam_quality_baseline.zsh", "--archive-only"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("4514 paired, 2673 above 25 mm, 207 single, 139 double misses", result.stdout)
        self.assertIn("743 paired, 268 above 25 mm, 1043 single, 3074 double misses", result.stdout)

    def test_substituted_pair_rejected_even_if_totals_match(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            before, after = root / "before", root / "after"
            for target in before, after:
                audit.unpack_reference(target, tables_only=True)
            path = after / "controlled.csv"
            lines = path.read_text().splitlines()
            a = lines[1].split(",")
            i = next(i for i in range(2, len(lines)) if lines[i].split(",")[4:] != a[4:])
            b = lines[i].split(",")
            lines[1] = ",".join(a[:4] + b[4:])
            lines[i] = ",".join(b[:4] + a[4:])
            path.write_text("\n".join(lines) + "\n")
            result = baseline("compare", before, after)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("controlled.csv: 2 differing rows", result.stderr)
