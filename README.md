# Beam

**Version 2.0.0 · Build 122**

This is the public, source-only release of Beam. It contains no signed application package, customer scans, internal engineering notes or private diagnostic data.

Beam is an on-device LiDAR scanner for iPhone. It records color images, depth maps and camera poses in a `.beamscan` package. With the same recording, you can inspect a point cloud, measure a pipe section, build a textured mesh and export geometry for use in other tools. Beam uses Swift and ARKit for capture and Metal for visualization.

## Requirements

- A LiDAR-equipped iPhone running iOS 15.6 or later, camera access and enough free space for recordings and derived models. Live capture requires a physical device.
- For development, a Mac with full Xcode, the iPhoneOS SDK, Metal toolchain, Git and CMake. The first build needs network access to fetch dependencies. The UI test target requires iOS 17 or later.

## Build for iPhone

From the repository root, prepare the arm64 LASzip library for LAZ export. Xcode resolves the pinned Zip package through Swift Package Manager.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./scripts/build_beam_laszip.sh
```

For image matching when resuming a saved scan and aligning views during model preparation, also build OpenCV. This optional step generates the local Xcode configuration for device builds.

```sh
./scripts/build_beam_opencv.sh
```

Open [Beam.xcodeproj](app/ios/Beam.xcodeproj) in Xcode, select the **Beam** scheme and choose a signing team under **Signing & Capabilities**. Use a unique bundle identifier if your team requires one. Select the paired iPhone and run the app. Changing the bundle identifier creates a separate app library.

To check compilation without signing or installing the app, run the following command in the same shell.

```sh
xcodebuild -project app/ios/Beam.xcodeproj -scheme Beam \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build-beam-derived CODE_SIGNING_ALLOWED=NO build
```

## Capture a scan

1. Choose **New Scan**, grant camera access and tap **Record**. Move slowly, keeping some of the previous view in frame. Beam saves the first frame of each pass and then selects frames based on camera motion.
2. Use **View → LiDAR Points** to inspect the current depth samples or **Live Mesh** to check surface shape where supported. **View → Diagnostics → Saved Points** shows previous observations. Changing the overlay preserves the recording mode. Purple highlights areas that need more observations. Natural color can also mean that coverage is unknown, especially on reflective surfaces.
3. Capture details from more than one angle. Guidance waits for a persistent condition before changing advice. Watch for immediate tracking and storage warnings.
4. Tap **Stop and Save** and wait for confirmation. If a detail photo is still being saved, Beam waits for it and reports any photo failure separately. Open **View → Areas to revisit** to review up to three suggested areas. An empty list does not guarantee complete coverage.
5. To add another pass to the same scan, choose **Continue** and aim at a previously recorded area with surfaces facing different directions, such as a corner and the floor. Wait for alignment, then tap **Continue Scanning**. If tracking jumps, Beam can pause recording until alignment recovers.

For smaller new scans, enable **Settings → Capture Settings → Compact Recording**. This uses lossy HEIF compression for color images and preserves the original depth and camera poses.

## Review and measure

Open a saved scan in the library to see its point cloud. Beam caches the overview, so the first opening after an upgrade, a change to the selected passes or a cache cleanup can take longer. Use folders to organize scans and **Scan Photos** to inspect individual images.

- **View → Capture History** lets you inspect a pass or exclude it from the working cloud, model and exports. You can restore it later. Beam estimates pass boundaries from pauses in older recordings.
- **View → Build Refined Model** prepares a textured mesh and saves it for later viewing. The release build keeps the original camera poses for point clouds and measurements. Mesh preparation may refine poses when OpenCV is available.
- Use the ruler for distances. For area, place 3 to 64 points in order around the boundary of a single planar surface, then close the outline.
- Use **Section** to measure the visible outside of a pipe. On insulated pipe, this can include the insulation. A manually entered metal diameter and nominal size (DN) are separate fields. Check them again if you move the section to a different pipe.

## Export and transfer

| Output | How to use it |
| --- | --- |
| `.beamscan` | Keep the whole package to retain the recording and saved measurements. On another device, choose **Import Scan** in the library and select the package in Files. |
| OBJ | Export the refined model and keep the OBJ, material file and JPEG textures together. |
| PLY, LAS or LAZ | Choose **Export → Export Point Cloud**. LAZ uses LASzip compression. Check the active passes and geometry settings before sharing. |

The **Verified Point Cloud** option compares depth observations from different viewpoints. It can retain low-confidence samples supported by other views and remove isolated points contradicted by later observations. Missing depth and occlusion do not establish empty space. The standard cloud export remains available for comparison.

### Compatibility and recovery

Beam 2.0 reads RGB-D scan formats v1–v3. It accepts unversioned and v1–v3 measurement files. New edits to `measurements.json` use `BeamMeasurements/v4` for point provenance or `BeamMeasurements/v5` when manual pipe sizes are present. Import stops if the measurement file exceeds 4 MiB. Before downgrading, back up the entire package and any local draft separately. Give older clients a separate copy made before the upgrade to avoid losing newer annotations.

If Beam cannot safely update measurements, it tries to keep a local draft for that scan. Use **Retry** to save again or **Share Measurement Copy** to preserve a separate copy. Drafts stay on the device and are excluded from shared scans. If you see **Changes are only in memory**, save a copy before leaving.

## Limits and privacy

- Thin edges, reflections, occlusions, repeated structures and tracking drift can affect coverage, alignment and measurements. Check critical dimensions against independent measurements. Performance and heat depend on the device, scan duration and processing workload.
- Automatic live pipe detection, network editing and Revit network export are disabled in this build. Alternative cloud alignment, main-area framing, edge shading, zoom detail and automatic RGB-D re-registration during a recording are limited to diagnostic builds. Experimental sloped-surface reconstruction is outside the normal capture and export workflow.
- Capture, review and model preparation run on the device without a Beam account or upload service. Recordings may contain identifiable people, equipment, site layouts and timestamps. Review scans, exports and diagnostic logs before sharing. Files, device backups and the destinations you choose may copy or sync data outside the app.

## Contributing

Branch from `dev` and target `dev` with a focused pull request. Describe the user-visible change, the checks you ran and any device behavior you could not verify. Include a regression test for a fix. Use synthetic data or disposable copies locally. Keep real scans, photos, private identifiers, signing material, diagnostic logs and build products out of Git.

Preserve measured coordinates in meters and maintain readers for supported archive versions. Exercise affected workflows through the app, including reopening saved results. For focused checks on macOS, run the relevant suite from the repository root.

```sh
zsh scripts/test_beam_quality.zsh BeamScanStoreTests
zsh scripts/test_beam_quality.zsh BeamPipeFitterTests
```

## License

Copyright © 2026 Sergey Solovyev (FenixSSA) and Beam contributors.

Original Beam contributions are covered by the [Apache License 2.0](LICENSE) unless a file carries separate terms. Existing BSD notices and third-party licenses remain in effect. See [NOTICE](NOTICE) and the [license inventory](licenses/README.md) for attribution and dependency details.
