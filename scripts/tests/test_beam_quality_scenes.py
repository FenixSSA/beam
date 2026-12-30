"""Independent checks on the serialized A04 synthetic RGB-D controls."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


GENERATOR = Path(__file__).resolve().parents[2] / "app/ios/tests/make_quality_scene.py"


def read_frame(root, number):
    data = (root / "quality-control.beamscan" / f"block-{number}.rgbd").read_bytes()
    header_size, pixels_size, codec = struct.unpack_from("<III", data)
    assert codec == 0 and len(data) == 12 + header_size + pixels_size
    header = json.loads(data[12:12 + header_size])
    pixels = data[12 + header_size:]
    count = header["depthWidth"] * header["depthHeight"]
    depth = struct.unpack_from(f"<{count}f", pixels, count * 3 // 2)
    return header, list(depth), pixels[-count:], pixels[:count]


class QualitySceneTests(unittest.TestCase):
    def generate(self, directory, seed=42):
        self.assertTrue(GENERATOR.is_file(), "Missing A04 RGB-D generator")
        subprocess.run([sys.executable, str(GENERATOR), str(directory), "--seed", str(seed)], check=True)
        return json.loads((directory / "quality-control.truth.json").read_text())

    def test_serialized_geometry_and_visibility(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            truth = self.generate(root)
            meta, depth, confidence, luma = read_frame(root, 0)
            self.assertEqual((meta["depthWidth"], meta["depthHeight"]), (96, 64))
            frame = truth["frames"][0]
            for x, y, layer, meters in [(48, 32, "pipe110", .445), (75, 32, "pipe85", .6275),
                                        (48, 52, "collar", .435), (28, 14, "opening", 1.2),
                                        (20, 12, "wall", .835), (22, 55, "step", .826),
                                        (18, 24, "stripe", .5)]:
                idx = 96*y+x
                self.assertEqual(frame["layer"][idx], layer)
                self.assertAlmostEqual(frame["depth_m"][idx], meters, places=5)
                self.assertAlmostEqual(depth[idx], meters, places=5)
            self.assertEqual(frame["next_layer"][96*32+48], "pipe85")
            self.assertEqual(frame["next_layer"][96*32+75], "slope")
            self.assertEqual(frame["layer"][96*5+88], "slope")
            self.assertGreater(frame["depth_m"][96*5+88], .85)
            self.assertEqual((luma[96*5+88], depth[96*5+88], confidence[96*5+88]), (255, 0, 0))
            self.assertEqual(frame["edge"][96*24+18], True)
            self.assertEqual(frame["edge"][96*14+28], False)
            for number, expected_x in enumerate([18, 17, 10, 17, 18]):
                meta, samples, _, _ = read_frame(root, number)
                self.assertEqual(meta["cameraToWorld"][12], (18-expected_x)*.005)
                self.assertAlmostEqual(samples[24*96+expected_x], .5)
                self.assertGreater(samples[24*96+expected_x-1], .8)
                self.assertGreater(samples[24*96+expected_x+1], .8)
            self.assertEqual(truth["axes"]["pipe85"]["diameter_m"], .085)
            self.assertEqual(truth["axes"]["pipe110"]["diameter_m"], .110)

    def test_independent_mutations(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frame = self.generate(root)["frames"][0]
            sys.path.insert(0, str(GENERATOR.parent))
            try:
                from make_quality_scene import check_depth
            finally:
                sys.path.pop(0)
            _, baseline, _, _ = read_frame(root, 0)
            self.assertEqual(check_depth(baseline, frame), {})
            for x, y, meters, error in [(48, 32, .835, "wrong_layer"),
                                        (48, 32, .455, "depth_error"),
                                        (18, 24, 0, "missed_stripe"),
                                        (28, 14, .835, "bridged_opening")]:
                with self.subTest(error=error):
                    mutated = baseline.copy()
                    mutated[y*96+x] = meters
                    self.assertEqual(check_depth(mutated, frame), {error: 1})

    def test_seed_reproduces_archive_and_labels(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = [Path(tmp) / str(i) for i in range(3)]
            for root, seed in zip(roots, (13, 13, 77)):
                self.generate(root, seed)
            def snapshot(root):
                return {file.relative_to(root): file.read_bytes() for file in root.rglob("*") if file.is_file()}
            self.assertEqual(snapshot(roots[0]), snapshot(roots[1]))
            self.assertNotEqual(read_frame(roots[0], 0)[3], read_frame(roots[2], 0)[3])
