# Beam licenses and attribution

## Project files

The [Apache License, Version 2.0](../LICENSE) covers original Beam contributions to the extent of their authors’ rights. Files with separate terms retain those terms. Preserve their copyright and license notices when modifying or redistributing them.

Some Beam source files carry BSD 3-Clause headers. The [project notice](../NOTICE) reproduces the BSD 3-Clause terms for these files and the [Dynamo helper](../scripts/beam_pipe_revit_dynamo.py). Revit and Dynamo are separate products. The helper consumes compatible network data independently of the iPhone app, whose network export is disabled in 2.0.0.

Beam began with research based on [RTAB-Map](https://github.com/introlab/rtabmap). The [original BSD notice](RTAB-Map-LICENSE.txt) credits Mathieu Labbe, IntRoLab, Universite de Sherbrooke and contributors. The native iOS target does not link the historical RTAB-Map source tree.

## iOS dependencies

| Component | Use and source pin | License and notices |
| --- | --- | --- |
| LASzip 3.5.0 | LAZ point cloud encoding. The [build script](../scripts/build_beam_laszip.sh) checks commit `fa089bd8b2b4ca5631e199d257374c32a125f73f` and applies an [iOS patch](../scripts/laszip-ios.patch) to the file deletion helper. | [Apache 2.0 and FastAC notices](LASzip-Notices.txt) |
| Zip 2.1.1 | Model archive packaging. [Swift Package Manager](../app/ios/Beam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) pins commit `bd19d974e8a38cc8d3a88c90c8a107386c3b8ccf`. | [MIT license](Zip-Notices.txt) |
| Minizip | Included in the pinned Zip package. | [Minizip, Info-ZIP and zlib notices](Zip-Notices.txt) |
| OpenCV 4.12.0 | Optional image matching for scan alignment and model preparation. The [build script](../scripts/build_beam_opencv.sh) verifies the source archive by SHA-256. | [Apache 2.0](OpenCV-LICENSE.txt) |

The Xcode project includes `LICENSE`, `NOTICE`, `RTAB-Map-LICENSE.txt`, `LASzip-Notices.txt`, `Zip-Notices.txt` and `OpenCV-LICENSE.txt` as app resources. When updating a dependency, update its source pin and notices together and check the resources of the built app.
