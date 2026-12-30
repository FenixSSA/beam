// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation
import simd

@main
enum BeamArchivedPointCloudTests {
    struct View {
        var x: Float
        var background: Float
        var confidence: UInt8 = 2
        var center: Float? = nil
        var centerConfidence: UInt8 = 0
        var scatter: [SIMD2<Int>] = []
        var slope: Float = 0
        var featureSlope: Float = 0
        var featureLevel: UInt8 = 2
        var featureLuma: UInt8?
    }

    static let candidate = SIMD3<Float>(0, 0, -1)

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try verifyArchiveSamplingParity()
        try verifyProgressPhases(root)
        try verifyAdaptiveEdgeSupport(root)
        try verifySharedPoseOnWriteAndVisibility(root)
        if CommandLine.arguments.count == 2 {
            try verifyHistoricalSampling(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        } else {
            precondition(CommandLine.arguments.count == 1)
        }

        let low = View(x: 0, background: 0, center: 1)
        let high = View(x: 0, background: 2, center: 1, centerConfidence: 2)
        let supportingViews = [View(x: -0.16, background: 1, confidence: 1),
                               View(x: 0.16, background: 1, confidence: 1)]
        let clearViews = [View(x: -0.27, background: 2), View(x: -0.12, background: 2),
                          View(x: 0.28, background: 2)]

        let recovered = try record([low] + supportingViews, named: "recovered", in: root)
        let originalBytes = try archiveBytes(recovered)
        let raw = try export(recovered, as: .recorded)
        let restored = try export(recovered, as: .restored)
        let cleaned = try export(recovered, as: .verified)
        precondition(raw[candidate] == nil, "The original export should exclude the low-confidence source sample")
        precondition(restored[candidate] != nil && cleaned[candidate] == restored[candidate],
                     "Two independent depth maps must recover the source coordinate and color")
        try require(archiveBytes(recovered) == originalBytes)
        let strictRaw = try export(recovered, as: .recorded, filter: BeamDepthFilter(confidence: 2), allowingEmpty: true)
        let strict = try export(recovered, as: .verified, filter: BeamDepthFilter(confidence: 2), allowingEmpty: true)
        precondition(strict == strictRaw && strict[candidate] == nil)

        let duplicate = try record([low, supportingViews[0], View(x: -0.158, background: 1)],
                                   named: "duplicate", in: root)
        try require(export(duplicate, as: .verified)[candidate] == nil,
                     "Repeated frames from one position cannot recover a point")

        let conflicted = try record([low] + supportingViews + clearViews, named: "conflicted", in: root)
        try require(export(conflicted, as: .verified)[candidate] == nil,
                     "Reliable contradiction from separated views must block recovery")

        let phantom = try record([high] + clearViews, named: "phantom", in: root)
        try require(export(phantom, as: .recorded)[candidate] != nil)
        try require(export(phantom, as: .restored)[candidate] != nil)
        try require(export(phantom, as: .verified)[candidate] == nil,
                     "Three reliable rays that pass through the source point must remove it")
        var scattered = high
        scattered.scatter = [SIMD2(12, 12), SIMD2(12, 22), SIMD2(20, 12), SIMD2(20, 22)]
        let scatter = try record([scattered] + clearViews, named: "scatter", in: root)
        let recordedScatter = try export(scatter, as: .recorded)
        let verifiedScatter = try export(scatter, as: .verified)
        precondition(recordedScatter.keys.filter { $0.z == -1 }.count == 5)
        precondition(verifiedScatter.keys.allSatisfy { $0.z != -1 },
                     "The same visibility check must reject a group of false foreground samples")
        precondition(verifiedScatter.keys.filter { $0.z == -2 }.count > 900,
                     "A stable background must remain after removing the scatter")

        let protected = try record([high] + clearViews + [View(x: 0.13, background: 1)],
                                   named: "protected", in: root)
        try require(export(protected, as: .verified)[candidate] != nil,
                     "A confirming observation protects an existing surface")
        let ambiguous = try record([high] + Array(clearViews.prefix(2)) + [
            View(x: 0.27, background: 0), View(x: 0.43, background: 0.65),
            View(x: 0.60, background: 2, confidence: 1)
        ], named: "ambiguous", in: root)
        try require(export(ambiguous, as: .verified)[candidate] != nil,
                     "Missing returns, foreground occlusion, and medium-confidence background cannot vote for erasure")
        let edgeViews = clearViews.map { view in
            var edge = view
            // Depth landed two pixels from the projected ray at a thin foreground edge.
            edge.scatter = [SIMD2(Int(16.5 - 24 * view.x), 18)]
            return edge
        }
        let thinEdge = try record([high] + edgeViews, named: "thin-edge", in: root)
        try require(export(thinEdge, as: .verified)[candidate] != nil,
                    "A thin foreground edge two pixels away must prevent a clear-space vote")

        let limited = try export(phantom, as: .verified, filter: BeamDepthFilter(maximum: 1.2))
        precondition(limited[candidate] != nil, "The user’s scan range also bounds free-space evidence")

        let output = root.appendingPathComponent("cancelled.ply")
        try Data("old".utf8).write(to: output)
        var checks = 0
        do {
            _ = try BeamNativePointCloudExporter.export(from: phantom, to: output, processing: .verified, while: {
                checks += 1
                return checks < 12
            })
            preconditionFailure("The cancelled export unexpectedly finished")
        } catch is CancellationError {}
        try require(Data(contentsOf: output) == Data("old".utf8))
        print("Archived point cloud tests passed")
    }

    private static func verifySharedPoseOnWriteAndVisibility(_ root: URL) throws {
        // Frame zero has no accepted pixel. The next frame's only sample needs support.
        // With the recorded coincident poses, no views are independent. A correction
        // applied only at writing time therefore cannot recover this exact color.
        let archive = try record([View(x: 0, background: 3), View(x: 0, background: 0, center: 1),
                                  View(x: 0, background: 1), View(x: 0, background: 1)],
                                 named: "trajectory", in: root)
        let original = try archiveBytes(archive)
        let reader = try BeamScanStore.Reader(url: archive)
        func pose(_ x: Float) -> simd_float4x4 {
            var value = matrix_identity_float4x4
            value.columns.3.x = x
            return value
        }
        let correction = try BeamScanTrajectory(reader: reader, poses: [1: pose(0.125), 2: pose(-0.035), 3: pose(0.285)])
        let filter = BeamDepthFilter(maximum: 2)
        let target = SIMD3<Float>(0.125, 0, -1)
        let raw = try export(archive, as: .recorded, filter: filter)
        try require(export(archive, as: .verified, filter: filter, trajectory: .original) == raw)
        precondition(raw[target] == nil)
        var identifiers = Set<String>()
        let refined = try export(archive, as: .verified, filter: filter, trajectory: correction,
                                 progress: { identifiers.insert($0.trajectoryID) })
        precondition(identifiers == [correction.identifier] && correction.identifier != BeamScanTrajectory.original.identifier)
        precondition(refined[target] == SIMD3<UInt8>(repeating: 90))
        let correctedRaw = try export(archive, as: .recorded, filter: filter, trajectory: correction)
        precondition(correctedRaw[target] == nil && correctedRaw[[-0.035, 0, -1]] == SIMD3<UInt8>(repeating: 100))
        precondition(correctedRaw[[0.285, 0, -1]] == SIMD3<UInt8>(repeating: 110))
        try require(export(archive, as: .recorded, filter: filter) == raw)
        try require(archiveBytes(archive) == original)
        // Replacing a published block after the visibility pass invalidates the
        // registration input even when the old and new byte counts are identical.
        let old = Data("old cloud".utf8)
        let output = root.appendingPathComponent("stale.ply")
        try old.write(to: output)
        let block = BeamScanStore.blockURL(2, in: archive)
        let bytes = try Data(contentsOf: block)
        var replaced = false
        do {
            _ = try BeamNativePointCloudExporter.export(from: archive, to: output, processing: .verified,
                                                        trajectory: correction, progress: { state in
                if state.phase == .writing && state.completed == 0 {
                    replaced = (try? bytes.write(to: block, options: .atomic)) != nil
                }
            })
            preconditionFailure("A stale registration input was published")
        } catch BeamScanTrajectory.Failure.staleInput {}
        precondition(replaced)
        try require(Data(contentsOf: output) == old)
        print("F02 trajectory applied at the same ordinals for depth evidence and exported samples")
    }

    private static func verifyAdaptiveEdgeSupport(_ root: URL) throws {
        // The same one-pixel-wide foreground stripe projects to an odd column in all three views.
        func stripe(_ shift: Int, moved: Int = 0, width: Int = 1, slope: Float = 0, level: UInt8 = 2) -> View {
            var pixels: [SIMD2<Int>] = []
            for dx in 0..<width {
                for y in 4...28 { pixels.append(SIMD2(17 - shift + moved + dx, y)) }
            }
            return View(x: Float(shift) / 24, background: 2, scatter: pixels, featureSlope: slope,
                        featureLevel: level, featureLuma: 230)
        }
        func adaptive(_ views: [View], _ name: String) throws -> [SIMD3<Float>: SIMD3<UInt8>] {
            try export(record(views, named: name, in: root), as: .verified, sampling: .adaptive)
        }
        let center = SIMD3<Float>(1.0 / 24, 0, -1)
        let stable = [stripe(0), stripe(-4), stripe(4)]
        let archive = try record(stable, named: "odd-column", in: root)
        let coarse = try export(archive, as: .verified)
        let full = try export(archive, as: .verified, sampling: .full)
        let added = try export(archive, as: .verified, sampling: .adaptive)
        precondition(!coarse.keys.contains { $0.z == -1 } && full[center] != nil)
        precondition(added[center] == SIMD3<UInt8>(repeating: 230))
        precondition(added.keys.filter { $0.z == -1 }.count >= 21)
        precondition(added.keys.filter { $0.z == -2 }.count == coarse.count)
        precondition(added.allSatisfy { full[$0.key] == $0.value }, "Unsupported position or color")
        let raw = try export(archive, as: .recorded)
        try require(export(archive, as: .recorded, sampling: .adaptive) == raw)
        let noise = View(x: 0, background: 2, scatter: [SIMD2(17, 16)], featureLuma: 230)
        try require(adaptive([noise, stripe(-4), stripe(4)], "noise")[center] == nil)
        try require(adaptive([stripe(0), stripe(0), stripe(0)], "stationary")[center] == nil)
        try require(adaptive([stripe(0), stripe(-4), stripe(-4)], "single-baseline")[center] == nil)
        try require(adaptive([stripe(0), stripe(-4, moved: -2), stripe(4, moved: 2)], "moving")[center] == nil)
        try require(adaptive([stripe(0), stripe(-4), View(x: 0.16, background: 0.65)], "occluded")[center] == nil)
        try require(adaptive([stripe(0), stripe(-4), stripe(4, level: 0)], "weak")[center] == nil)
        try require(adaptive(stable + [View(x: -0.30, background: 2), View(x: 0.30, background: 2)],
                             "contradiction")[center] == nil)
        let duplicate = [stripe(0, width: 2), stripe(-4, width: 2), stripe(4, width: 2)]
        try require(adaptive(duplicate, "coherent-normal")[center] != nil)
        let tilted = [stripe(0, width: 2, slope: -0.016), stripe(-4, width: 2, slope: 0.016),
                      stripe(4, width: 2, slope: 0.016)]
        try require(adaptive(tilted, "normal-conflict")[center] == nil)
        for tilt: Float in [0, 0.004] {
            let wall = try record([Float(0), -0.16, 0.16].map { View(x: $0, background: 2, slope: tilt) },
                                  named: "plane-\(tilt)", in: root)
            try require(export(wall, as: .verified, sampling: .adaptive) == export(wall, as: .verified))
        }
        print("G02 odd foreground, independent support, normal, confidence, occlusion and motion checks passed")
    }

    private static func verifyProgressPhases(_ root: URL) throws {
        typealias Exporter = BeamNativePointCloudExporter
        typealias Progress = Exporter.ExportProgress
        let archive = try record([View(x: 0, background: 2), View(x: -0.16, background: 2),
                                  View(x: 0.16, background: 2)], named: "export", in: root)
        let original = try archiveBytes(archive)
        let prior = Data("previous result".utf8)
        let formats = Exporter.supportsLAZ ? ["ply", "las", "laz"] : ["ply", "las"]
        #if os(macOS) && BEAM_MAC_LAZ_TEST
        precondition(Exporter.supportsLAZ, "The test build did not enable the LAZ codec")
        #endif
        for format in formats {
            let destination = root.appendingPathComponent("result.\(format)")
            for processing: Exporter.Processing in [.recorded, .verified] {
                try prior.write(to: destination)
                var expected: [Progress.Phase] = processing == .verified ? [.visibility, .writing] : [.writing]
                if format == "laz" { expected.append(.compression) }
                for phase in expected {
                    var cancelled = false
                    do {
                        _ = try Exporter.export(from: archive, to: destination, processing: processing, progress: { state in
                            if state.phase == phase && (state.total == nil || state.completed == 1) { cancelled = true }
                        }, while: { !cancelled })
                        preconditionFailure("Ignored cancellation of \(phase)")
                    } catch is CancellationError { precondition(cancelled) }
                    try require(Data(contentsOf: destination) == prior)
                    try require(!FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".point-cloud-") })
                }
                var events: [Progress] = []
                do {
                    _ = try Exporter.export(from: archive, to: destination, filter: BeamDepthFilter(minimum: 3),
                                            processing: processing, progress: { events.append($0) })
                    preconditionFailure("Empty selection reported success")
                } catch Exporter.ExportError.emptyCloud {}
                precondition(!events.contains { $0.phase == .compression || ($0.phase == .writing && $0.completed == $0.total) })
                try require(Data(contentsOf: destination) == prior)
                for sampling: ArchiveSampling in [.stride2, .full] {
                    events = []
                    let count = try Exporter.export(from: archive, to: destination, processing: processing, sampling: sampling,
                                                    progress: { events.append($0) })
                    precondition(count == (sampling == .full ? 3072 : 768))
                    var phases: [Progress.Phase] = []
                    for event in events where phases.last != event.phase { phases.append(event.phase) }
                    precondition(phases == expected)
                    for phase in expected {
                        let series = events.filter { $0.phase == phase }
                        if phase == .compression {
                            precondition(series.count == 1 && series[0].completed == 0 && series[0].total == nil)
                        } else {
                            precondition(series.allSatisfy { $0.total == 3 })
                            precondition(series.map(\.completed) == [0, 1, 2, 3])
                        }
                    }
                    try verifyExportFile(destination, count: count, step: sampling == .full ? 1 : 2)
                }
            }
        }
        let priorFile = root.appendingPathComponent("full-disk.ply")
        try prior.write(to: priorFile)
        do {
            _ = try Exporter.export(from: archive, to: priorFile, writeBytes: { file, data in
                try file.write(contentsOf: data.prefix(3))
                throw POSIXError(.ENOSPC)
            })
            preconditionFailure("Truncated output published")
        } catch let error as POSIXError where error.code == .ENOSPC {}
        try require(Data(contentsOf: priorFile) == prior)
        do {
            _ = try Exporter.export(from: archive, to: priorFile, writeBytes: { file, data in
                try file.write(contentsOf: data.dropLast())
            })
            preconditionFailure("A short write was missed")
        } catch Exporter.ExportError.invalidOutput {}
        try require(Data(contentsOf: priorFile) == prior)
        try require(Exporter.export(from: archive, to: priorFile) == 768)
        try require(archiveBytes(archive) == original)
        print("E06/E07 phases, cancellation, short writes and atomic replacement: \(formats)")
    }

    private static func verifyExportFile(_ file: URL, count: Int, step: Int) throws {
        let bytes = try Data(contentsOf: file)
        let ply = file.pathExtension == "ply"
        let start: Int
        if ply {
            start = bytes.range(of: Data("end_header\n".utf8))!.upperBound
            let header = String(decoding: bytes.prefix(start), as: UTF8.self)
            precondition(header.contains("format binary_little_endian 1.0\n") && header.contains("element vertex \(count)\n"))
            precondition(header.contains("meters (Y up)"))
        } else {
            precondition(bytes.prefix(4) == Data("LASF".utf8) && bytes[24] == 1 && bytes[25] == 2)
            let compressed = file.pathExtension == "laz"
            precondition(bytes[104] == (compressed ? 130 : 2))
            start = bytes.withUnsafeBytes { raw in
                func value(_ offset: Int) -> Double { raw.loadUnaligned(fromByteOffset: offset, as: Double.self) }
                precondition(raw.loadUnaligned(fromByteOffset: 107, as: UInt32.self) == count)
                precondition(raw.loadUnaligned(fromByteOffset: 105, as: UInt16.self) == 26)
                for axis in 0..<3 {
                    precondition(value(131 + 8 * axis) == 0.001 && value(155 + 8 * axis) == 0)
                }
                precondition(value(211) == -2 && value(219) == -2)
                precondition(abs(value(187) - (-16.0 / 12 - 0.16)) <= 0.0005)
                precondition(abs(value(179) - (Double(16 - step) / 12 + 0.16)) <= 0.0005)
                precondition(abs(value(203) + Double(16 - step) / 12) <= 0.0005)
                precondition(abs(value(195) - 16.0 / 12) <= 0.0005)
                return Int(raw.loadUnaligned(fromByteOffset: 96, as: UInt32.self))
            }
            if compressed {
                precondition(start > 227 && bytes.count > start && bytes.range(of: Data("laszip encoded".utf8)) != nil)
                #if os(macOS) && BEAM_MAC_LAZ_TEST
                let reader = Process()
                reader.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
                    .appendingPathComponent("check-laz")
                reader.arguments = [file.path, String(step)]
                try reader.run()
                reader.waitUntilExit()
                precondition(reader.terminationStatus == 0, "LAZ records differ from measured XYZ or RGB")
                #endif
                return
            }
            precondition(start == 227)
        }
        let stride = ply ? 15 : 26
        precondition(bytes.count == start + count * stride)
        bytes.withUnsafeBytes { raw in
            let side = 32 / step
            for i in 0..<count {
                let view = i / (side * side), offset = start + i * stride
                let shift: [Double] = [0, -0.16, 0.16]
                let xyz = [Double(i % side * step - 16) / 12 + shift[view], Double(16 - i / side % side * step) / 12, -2]
                for axis in 0..<3 {
                    let coordinate = offset + axis * 4
                    let meters = ply ? Double(raw.loadUnaligned(fromByteOffset: coordinate, as: Float.self))
                                     : Double(raw.loadUnaligned(fromByteOffset: coordinate, as: Int32.self)) * 0.001
                    precondition(abs(meters - xyz[axis]) <= (ply ? 1e-6 : 0.0005))
                    let expected = 80 + 10 * view
                    if ply {
                        precondition(raw[offset + 12 + axis] == expected)
                    } else {
                        let color = raw.loadUnaligned(fromByteOffset: offset + 20 + 2 * axis, as: UInt16.self)
                        precondition(color == expected * 257)
                    }
                }
            }
        }
    }

    private static func verifyArchiveSamplingParity() throws {
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
            for hasConfidence in [true, false] {
                let metadata = BeamScanStore.Metadata(
                    timestamp: 1, cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, -2, 3, 1],
                    intrinsics: [8, 0, 0, 0, 8, 0, 4, 3, 1], colorWidth: 8, colorHeight: 6,
                    colorFormat: format, yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                    depthWidth: 5, depthHeight: 3, hasConfidence: hasConfidence)
                let meters: [Float] = [.nan, 0, 0.1, 0.5, 0.6, 1.1, 1, 1.2, 2.1, -1, 1, 0.9, 1, .infinity, 2]
                let levels: [UInt8] = [1, 2, 0, 1, 2, 1, 2, 0, 2, 1, 2, 1, 0, 1, 1]
                var packed = Data(0..<48)
                packed.append(Data(repeating: 128, count: 24))
                meters.withUnsafeBytes { packed.append(contentsOf: $0) }
                if hasConfidence { packed.append(contentsOf: levels) }
                let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: packed)
                for confidence: UInt8 in [0, 1, 2] {
                    let filter = BeamDepthFilter(minimum: 0.5, maximum: 1.2, confidence: confidence)
                    for sampling: ArchiveSampling in [.stride2, .full] {
                        let actual = countSamples(frame, sampling: sampling, filter: filter)
                        let expected = meters.indices.filter { i in
                            (sampling == .full || (i % 5 % 2 == 0 && i / 5 % 2 == 0)) &&
                            meters[i] >= 0.5 && meters[i] <= 1.2 && (!hasConfidence || levels[i] >= confidence)
                        }
                        precondition(actual == expected.count, "An edge, invalid depth or confidence was misclassified")
                        if sampling == .stride2 { precondition(actual == frame.makePointCloud(filter: filter).count) }
                    }
                }
            }
        }
    }

    private static func countSamples(_ frame: BeamScanStore.Frame, sampling: ArchiveSampling,
                                     filter: BeamDepthFilter = BeamDepthFilter()) -> Int {
        let geometry = frame.metadata.geometry
        return frame.withPixels { color, depth in
            let points = depth.makeArchivePointCloud(geometry: geometry, color: color, filter: filter, sampling: sampling)
            var index = 0
            depth.visitArchivePoints(geometry: geometry, filter: filter, sampling: sampling) { xyz, uv, needsSupport in
                if needsSupport { return }
                precondition(index < points.count && points[index].position == SIMD4(xyz, 1))
                precondition(points[index].color == SIMD4(color.color(uv: uv), 1))
                index += 1
            }
            precondition(index == points.count)
            return index
        }
    }

    private static func verifyHistoricalSampling(_ root: URL) throws {
        let scans = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "beamscan" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }
        precondition(scans.count == 15, "G01 needs all 15 audit copies")
        var a = 0, b = 0, frameCount = 0
        for (index, scan) in scans.enumerated() {
            let reader = try BeamScanStore.Reader(url: scan)
            var strideCount = 0, fullCount = 0
            try reader.forEachFrame { frame in
                strideCount += countSamples(frame, sampling: .stride2)
                fullCount += countSamples(frame, sampling: .full)
                frameCount += 1
            }
            a += strideCount
            b += fullCount
            print("G01 scan \(index + 1): A=\(strideCount) B=\(fullCount)")
            fflush(stdout)
        }
        print("G01 \(frameCount) frames A=\(a) B=\(b)")
        precondition(frameCount == 4_287 && a == 38_818_651 && b == 155_573_120)
    }

    private static func record(_ views: [View], named name: String, in root: URL) throws -> URL {
        let archive = root.appendingPathComponent(name).appendingPathExtension("beamscan")
        let store = try BeamScanStore(url: archive, framesPerBlock: 1, maximumPendingFrames: max(4, views.count))
        let size = 32
        for (index, view) in views.enumerated() {
            let timestamp = Double(index + 1)
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp, cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, view.x, 0, 0, 1],
                intrinsics: [24, 0, 0, 0, 24, 0, 16.5, 16.5, 1], colorWidth: size, colorHeight: size,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
                colorPrimaries: nil, transferFunction: nil, depthWidth: size, depthHeight: size, hasConfidence: true
            )
            var depths = [Float](repeating: view.background, count: size * size)
            if view.slope != 0 {
                for i in depths.indices { depths[i] += Float(i % size - 16) * view.slope }
            }
            var levels = [UInt8](repeating: view.confidence, count: size * size)
            if let center = view.center {
                depths[16 * size + 16] = center
                levels[16 * size + 16] = view.centerConfidence
            }
            var bytes = Data(repeating: UInt8(80 + index * 10), count: size * size)
            for pixel in view.scatter {
                let index = pixel.y * size + pixel.x
                depths[index] = 1 + Float(pixel.x - view.scatter[0].x) * view.featureSlope
                levels[index] = view.featureLevel
                if let luma = view.featureLuma { bytes[index] = luma }
            }
            bytes.append(Data(repeating: 128, count: size * size / 2))
            depths.withUnsafeBytes { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: levels)
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: bytes)
            precondition(store.offer(at: timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { summary in result = summary; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        let summary = try result!.get()
        precondition(summary.frameCount == views.count)
        return archive
    }

    private static func export(_ archive: URL, as processing: BeamNativePointCloudExporter.Processing,
                               filter: BeamDepthFilter = BeamDepthFilter(), sampling: ArchiveSampling = .stride2,
                               trajectory: BeamScanTrajectory = .original,
                               progress: (BeamNativePointCloudExporter.ExportProgress) -> Void = { _ in },
                               allowingEmpty: Bool = false)
        throws -> [SIMD3<Float>: SIMD3<UInt8>] {
        let file = archive.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension("ply")
        defer { try? FileManager.default.removeItem(at: file) }
        let count: Int
        do {
            count = try BeamNativePointCloudExporter.export(from: archive, to: file, filter: filter,
                                                            processing: processing, sampling: sampling,
                                                            trajectory: trajectory, progress: progress)
        } catch BeamNativePointCloudExporter.ExportError.emptyCloud where allowingEmpty {
            return [:]
        }
        let bytes = try Data(contentsOf: file)
        let header = bytes.range(of: Data("end_header\n".utf8))!.upperBound
        precondition(bytes.count == header + count * 15)
        return bytes.withUnsafeBytes { raw in
            var points: [SIMD3<Float>: SIMD3<UInt8>] = [:]
            for index in stride(from: header, to: bytes.count, by: 15) {
                func coordinate(_ offset: Int) -> Float {
                    Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: index + offset, as: UInt32.self)))
                }
                points[SIMD3(coordinate(0), coordinate(4), coordinate(8))] = SIMD3(raw[index + 12], raw[index + 13], raw[index + 14])
            }
            return points
        }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String = "Unexpected export result") throws {
        let verified = try condition()
        precondition(verified, message)
    }

    private static func archiveBytes(_ url: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
}
