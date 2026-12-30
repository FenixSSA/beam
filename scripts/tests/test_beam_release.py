# SPDX-License-Identifier: Apache-2.0
"""Portable checks on the Xcode project. Device and simulator builds run separately."""
from pathlib import Path
import plistlib
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
PROJECT = (ROOT / "app/ios/Beam.xcodeproj/project.pbxproj").read_text()


class ReleaseTests(unittest.TestCase):
    def test_app_version_and_build_match(self):
        for key, pattern in (("MARKETING_VERSION", r"\d+\.\d+\.\d+"), ("CURRENT_PROJECT_VERSION", r"[1-9]\d*")):
            values = re.findall(rf"\b{key} = ([^;]+);", PROJECT)
            self.assertGreaterEqual(len(values), 2, key)
            self.assertEqual(len(set(values)), 1, key)
            self.assertRegex(values[0], f"^{pattern}$")

    def test_release_excludes_experiments_and_signing_ids(self):
        configs = re.findall(r"buildSettings = \{(.*?)\n\s*\};\s*isa = XCBuildConfiguration;\s*name = (\w+);", PROJECT, re.S)
        release = [settings for settings, name in configs if name == "Release"]
        self.assertTrue(any("MARKETING_VERSION" in settings for settings in release))
        for settings in release:
            self.assertNotRegex(settings, r"\b(BEAM_DIAGNOSTICS|BEAM_POSE_EXPERIMENTS|DEBUG)\b")
        self.assertNotRegex(PROJECT, r"\bDEVELOPMENT_TEAM = [A-Z0-9]{10};")
        self.assertNotIn("BeamSlopeExperiment.swift", PROJECT)

    def test_distribution_files(self):
        for name in ("LICENSE", "NOTICE", "licenses/Zip-Notices.txt", "licenses/LASzip-Notices.txt",
                     "licenses/OpenCV-LICENSE.txt", "licenses/RTAB-Map-LICENSE.txt"):
            self.assertGreater((ROOT / name).stat().st_size, 0)
            self.assertIn("../../" + name, PROJECT)
        manifest = ROOT / "app/ios/Beam/PrivacyInfo.xcprivacy"
        self.assertIn(manifest.name, PROJECT)
        self.assertIn("NSPrivacyAccessedAPITypes", plistlib.loads(manifest.read_bytes()))
