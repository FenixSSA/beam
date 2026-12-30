# SPDX-License-Identifier: Apache-2.0
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    import numpy as np
except ImportError:
    np = None
if np is not None:
    import beam_slope_validation as slope


@unittest.skipIf(np is None, "The optional slope replay requires numpy")
class SlopeValidationTests(unittest.TestCase):
    def test_masks_loaded_only_from_explicit_directory(self):
        with patch.dict(os.environ, BEAM_QUALITY_BENCHMARKS=""):
            for reader in (slope.regions, slope.zones):
                with self.assertRaisesRegex(ValueError, "BEAM_QUALITY_BENCHMARKS"):
                    reader()
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, BEAM_QUALITY_BENCHMARKS=directory):
            root = Path(directory)
            (root / "beam-slope-regions.csv").write_text("scan,frame,region,vertices_xy\n1,2,pipe,0 0 2 0 1 1\n")
            (root / "beam-slope-zones.csv").write_text("scan,frame,zone,pixel_indices\n1,2,3,5 6\n")
            label, vertices = slope.regions()[1, 2][0]
            self.assertEqual(label, "pipe")
            np.testing.assert_array_equal(vertices, [[0, 0], [2, 0], [1, 1]])
            zone, indices = slope.zones()[1, 2][0]
            self.assertEqual(zone, 3)
            np.testing.assert_array_equal(indices, [5, 6])

    def test_polygon_accepts_a_depth_grid_and_sparse_rays(self):
        y, x = np.indices((3, 5))
        polygon = np.array([[0, 1], [3, 1], [3, 2], [0, 2]])
        expected = np.zeros((3, 5), dtype=bool)
        expected[1, :3] = True
        for a, b, mask in ((x, y, expected), (x.ravel(), y.ravel(), expected.ravel())):
            np.testing.assert_array_equal(slope.inside(a + .5, b + .5, polygon), mask)

    def test_two_polygons_count_as_one_view(self):
        stats = slope.Metrics()
        missing = np.array([np.nan])
        stats.add((4, 121), True, np.array([3., -54.]), missing)
        stats.add((4, 121), True, missing, missing)
        self.assertEqual(stats.summary()[:10], [1, 1, 3, 3, 2, 28.5, 51.45, 1, 1, 0])

    def test_candidate_ordinals_do_not_include_baseline_or_previous_frame(self):
        samples = np.array([True, False, True, False])
        np.testing.assert_array_equal(slope.published_pixels(samples, np.array([2, 4, 5]), 3),
                                      [False, False, True, False])

    def test_zones_reject_collisions_and_unrelated_depth(self):
        flags = np.zeros((2, 2), dtype=int)
        z = np.array([[3., 2.4], [2.9, 4.]])
        good = [(1, np.array([0, 3]))]
        np.testing.assert_array_equal(slope.zone_labels(good, flags, z), [[1, 0], [0, 1]])
        for index in (-1, 0, 1, 4):
            with self.assertRaises(ValueError):
                slope.zone_labels(good + [(2, np.array([index]))], flags, z)

    def test_future_cannot_confirm_itself_or_reuse_the_previous_pose(self):
        poses = np.repeat(np.eye(4)[None], 7, axis=0)
        poses[:, 0, 3] = [.22, .17, 0, .11, .25, -.2, -.4]
        times = np.arange(7, dtype=float)
        self.assertEqual(slope.holdout(poses, times, 2), (0, 5))
        self.assertIsNone(slope.holdout(poses, times, 0))
        self.assertIsNone(slope.holdout(poses[:5], times[:5], 2))

    def test_reference_requires_translation_and_skips_adjacent_frames(self):
        poses = np.repeat(np.eye(4)[None], 6, axis=0)
        poses[:, 0, 3] = [0, .25, .05, .16, .23, .30]
        times = np.array([0., .2, .3, .5, .7, 8.])
        self.assertEqual(slope.reference(poses, times, 0), 3)
        self.assertIsNone(slope.reference(poses, times, 5))
        poses[3:5, 2, 2] = -1
        self.assertIsNone(slope.reference(poses, times, 0))

    def test_pixel_centers_and_occlusion_sign(self):
        z = np.full((5, 6), 3., dtype=float)
        confidence = np.full_like(z, 2)
        k = (15, 15, 3.5, 2.5)
        pose = np.eye(4)
        points = slope.world(pose, k, np.array([3, 4, 5, 0]), 1, 3.)
        np.testing.assert_allclose(points[0], [0, .2, -3])
        pose[0, 3] = .2
        z[1, 2], z[1, 3], confidence[1, 4] = 2., 3.5, 1
        error, smooth = slope.compare(points, pose, k, z, confidence)
        np.testing.assert_allclose(error, [1000, -500, np.nan, np.nan])
        self.assertTrue(np.isnan(smooth).all())

    def test_sloping_plane_and_nonpositive_depth(self):
        v, u = np.indices((6, 8))
        z = 1 / (.333 - .002 * (u - 3) + .001 * (v - 2))
        k = (30, 30, 3.5, 2.5)
        p = slope.world(np.eye(4), k, 3.35, 2.2, np.array([1 / (.333 - .002 * .35 + .001 * .2)]))
        error, smooth = slope.compare(np.vstack([p, [0, 0, 0], [0, 0, 1]]), np.eye(4), k, z, np.full_like(z, 2))
        self.assertGreater(abs(error[0]), 1)
        np.testing.assert_allclose(smooth, [0, np.nan, np.nan], atol=1e-7)

    def test_matching_is_local_and_independent_of_target(self):
        x, y = np.array([0, 2, 4, 6, 88]), np.array([6, 6, 6, 6, 6])
        depth = np.array([3., 3.22, 3., 3.20, 3.])
        a, b = slope.match(x, y, depth, np.array([False, False, True, True, True]))
        np.testing.assert_array_equal(a, [0, 1])
        np.testing.assert_array_equal(b, [2, 3])
