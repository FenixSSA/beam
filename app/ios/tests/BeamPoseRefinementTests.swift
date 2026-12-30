// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation
import simd

@main
enum BeamPoseRefinementTests {
    static func main() throws {
        try verifyTrajectoryRoundTrip()
        guard BeamPoseRefinement.isAvailable else {
            print("OpenCV disabled, original trajectory and derived file checks passed")
            return
        }
        let frames = try [frame(0, shift: 0), frame(1, shift: 0.14), frame(2, shift: 0.16)]
        let corrected = try BeamPoseRefinement.refine(frames: frames)
        precondition(corrected[0] == nil)
        let second = corrected[1]!
        let third = corrected[2]!
        precondition(abs(second.columns.3.x) < 0.015 && abs(third.columns.3.x) < 0.015)
        precondition(abs(second.columns.3.y) < 0.005 && abs(second.columns.3.z) < 0.005)
        precondition(abs(1 - simd_determinant(second)) < 0.001)

        let blank = try [frame(0, shift: 0, textured: false), frame(1, shift: 0.14, textured: false)]
        let flatResult = try BeamPoseRefinement.refine(frames: blank)
        precondition(flatResult.isEmpty)

        let weak = try [frame(0, shift: 0, reliable: false), frame(1, shift: 0.14, reliable: false)]
        let weakResult = try BeamPoseRefinement.refine(frames: weak)
        precondition(weakResult.isEmpty)

        let outliers = try [frame(0, shift: 0), frame(1, shift: 0.14, seed: 712)]
        let outlierResult = try BeamPoseRefinement.refine(frames: outliers)
        precondition(outlierResult.isEmpty)

        do {
            _ = try BeamPoseRefinement.refine(frames: frames, isCancelled: { true })
            fatalError("Expected cancellation")
        } catch is CancellationError {}
        try verifyArchivedKeyframeSelection()
        try verifyArchivedInterpolation()
        try verifyPassBoundaries()
        #if BEAM_POSE_EXPERIMENTS
        try verifyDistantLoopCandidates()
        try verifyPointPlaneObservability()
        #endif
        print("Beam camera pose refinement: metric scale, revisit, low confidence, unrelated images, cancellation passed")
    }

    #if BEAM_POSE_EXPERIMENTS
    /// Three intersecting analytically rendered planes, at the same calibration
    /// and depth resolution as the test frames below.
    private static func corner(_ x: Int, _ y: Int) -> Float {
        let u = (Float(x) + 0.5 - 40) / 71.25
        let v = (Float(y) + 0.5 - 30) / 71.25
        return 1.8 / (1 + 0.66 * max(0, u - 0.08, v - 0.05))
    }

    private static func verifyDistantLoopCandidates() throws {
        // The first and last views see the same corner with a 1.65 m pose
        // drift. The second bay has the same luma but incompatible depth.
        let frames = try [
            frame(0, shift: 0, depth: corner),
            frame(1, shift: 3.6, depth: { x, y in corner(x, y) + 0.28 }),
            frame(2, shift: 4.1, seed: 77, depth: corner),
            frame(3, shift: 1.65, brightness: 3, depth: corner)
        ]
        let report = try BeamPoseRefinement.compareLoops(frames: frames)
        let targets = report.probes.filter { $0.source == 3 }
        let nearby = targets.filter { !$0.distant }
        let remote = targets.filter(\.distant)
        let trueHits = remote.filter { $0.target == 0 && $0.photoVerified }
        let falseCandidates = remote.filter { $0.target != 0 }
        let falseMatches = falseCandidates.filter(\.photoVerified)
        precondition(nearby.isEmpty && trueHits.count == 1)
        precondition(!falseCandidates.isEmpty && falseMatches.isEmpty)
        let normal = try BeamPoseRefinement.refine(frames: frames)
        precondition(normal.isEmpty, "The remote diagnostic must not create a pose adjustment")
        var checks = 0
        do {
            _ = try BeamPoseRefinement.compareLoops(frames: frames) { checks += 1; return checks >= 5 }
            fatalError("Candidate search ignored cancellation")
        } catch is CancellationError {}
        print(String(format: "F06 local true=0, distant true=%d falseCandidates=%d falsePnP=%d | features=%llu B, SIFT=%.2f ms, local=%.2f ms, remote=%.2f ms (plane subset=%.2f ms)",
                     trueHits.count, falseCandidates.count, falseMatches.count, report.featureBytes,
                     report.preparationSeconds * 1000, report.localSeconds * 1000, report.distantSeconds * 1000,
                     report.planeSeconds * 1000))
    }

    private static func verifyPointPlaneObservability() throws {
        typealias Scene = (Int, Int) -> Float
        let wall: Scene = { _, _ in 1.8 }
        let axes: Scene = { x, _ in 1.8 + 0.032 * cos(Float(x) * 0.26) }
        let repeated: Scene = { x, y in corner(x, y) + (x < 23 ? 0.15 : 0) }
        for (name, target, source, expected) in [
            ("wall", wall, wall, false), ("axes", axes, axes, false),
            ("partial repeat", repeated, corner, false), ("corner", corner, corner, true)
        ] as [(String, Scene, Scene, Bool)] {
            let views = try [frame(0, shift: 0, depth: target), frame(1, shift: 1.45, brightness: 2, depth: source)]
            let report = try BeamPoseRefinement.compareLoops(frames: views)
            guard let probe = report.probes.first, probe.photoVerified, let plane = probe.evidence else {
                fatalError("Expected the same PnP candidate before geometric checks on \(name)")
            }
            print(String(format: "F07 %@ | pairs=%d median=%.3f mm p90=%.3f mm normals=%.6f info=%.6f | %.3f ms, %@",
                         name, plane.pairs, plane.medianMeters * 1000, plane.p90Meters * 1000, plane.normalRatio,
                         plane.informationRatio, report.planeSeconds * 1000, probe.observable ? "observable" : "rejected"))
            precondition(probe.observable == expected, name)
        }
        // Identical stations are geometrically observable but indistinguishable
        // as places when the query has two valid separated references.
        let twins = try [frame(0, shift: 0, depth: corner), frame(1, shift: 3.6, depth: corner),
                         frame(2, shift: 1.8, depth: corner)]
        let report = try BeamPoseRefinement.compareLoops(frames: twins)
        let query = report.probes.filter { $0.source == 2 }
        precondition(query.count == 2 && query.allSatisfy { $0.photoVerified && $0.ambiguous && !$0.observable })
        print("F07 identical stations: 2 plausible PnP targets, both ambiguous")
    }
    #endif

    private static func verifyPassBoundaries() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".beamscan")
        defer { try? FileManager.default.removeItem(at: archive) }
        let frames = try (0..<62).map { i in
            try frame(i, shift: i == 0 ? 0 : 0.14, hasConfidence: [0, 2, 4, 8, 61].contains(i))
        }
        let reader = try writeArchive(frames, to: archive)
        let active = Array(frames[..<6]) + Array(frames[8...])
        let control = try BeamPoseRefinement.refine(frames: active)
        precondition(control[5] != nil, "Control must interpolate across unmarked break")
        let cache = archive.deletingPathExtension().appendingPathExtension("cache")
        defer { try? FileManager.default.removeItem(at: cache) }
        let trajectory = try BeamScanTrajectory.refined(reader: reader, cacheDirectory: cache, isCancelled: { false })
        precondition(trajectory.pose(at: 3) != nil && trajectory.pose(at: 6) != nil)
        precondition(trajectory.pose(at: 5) == nil, "Interpolation crossed excluded or restarted pass")
        precondition(trajectory.evidence(at: 3) == .interpolated && trajectory.evidence(at: 6) == .registered)
        let file = cache.appendingPathComponent(trajectory.inputKey).appendingPathExtension("json")
        let original = try Data(contentsOf: file)
        let sentinel = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: sentinel], ofItemAtPath: file.path)
        let hit = try BeamScanTrajectory.refined(reader: reader, cacheDirectory: cache, isCancelled: { false })
        let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        precondition(hit.identifier == trajectory.identifier && modified == sentinel)
        var calls = 0
        do {
            try hit.write(to: file, while: { calls += 1; return calls < 3 })
            fatalError("Cancelled trajectory write published")
        } catch is CancellationError {}
        let retained = try Data(contentsOf: file)
        precondition(original == retained)
        try Data("partial".utf8).write(to: file)
        let repaired = try BeamScanTrajectory.refined(reader: reader, cacheDirectory: cache, isCancelled: { false })
        let checked = try BeamScanTrajectory.load(from: file, reader: reader)
        precondition(checked.identifier == repaired.identifier && repaired.evidence(at: 3) == .interpolated)
        print("F01 pass-aware trajectory cache hit, cancellation and corrupt cache recovery passed")
        var restart = active
        restart[5] = try frame(0, shift: 0.14, hasConfidence: false)
        let guarded = try BeamPoseRefinement.refine(frames: restart)
        precondition(guarded[3] != nil && guarded[5] == nil)
    }

    private static func verifyTrajectoryRoundTrip() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".beamscan")
        let file = archive.deletingPathExtension().appendingPathExtension("json")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: archive)
        }
        let frames = try (0..<62).map { try frame($0, shift: 0, textured: false) }
        let reader = try writeArchive(frames, to: archive)
        let empty = try BeamScanTrajectory(reader: reader, poses: [:])
        precondition(empty.identifier == "original" && empty.pose(at: 1) == nil)
        if !BeamPoseRefinement.isAvailable {
            let original = try BeamScanTrajectory.refined(reader: reader, isCancelled: { false })
            precondition(original.mode == .original)
        }
        var pose = matrix_identity_float4x4
        pose.columns.3.x = 0.018
        let custom = try BeamScanTrajectory(reader: reader, poses: [6: pose])
        precondition(custom.mode == .refined && custom.pose(at: 5) == nil)
        try custom.write(to: file)
        let loaded = try BeamScanTrajectory.load(from: file, reader: reader)
        precondition(loaded.identifier == custom.identifier && loaded.pose(at: 6) == pose)
        let preview = try reader.previewing(0..<6)
        do {
            _ = try BeamScanTrajectory.load(from: file, reader: preview)
            preconditionFailure("A different selection reused corrections")
        } catch BeamScanTrajectory.Failure.staleInput {}
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        json["entries"] = []
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        do {
            _ = try BeamScanTrajectory.load(from: file, reader: reader)
            preconditionFailure("Truncated trajectory accepted")
        } catch BeamScanTrajectory.Failure.invalidDocument {}
        do {
            _ = try BeamScanTrajectory(reader: reader, poses: [60: pose])
            preconditionFailure("Off-by-one ordinal accepted")
        } catch BeamScanTrajectory.Failure.invalidDocument {}
        do {
            _ = try BeamScanTrajectory.refined(reader: reader, isCancelled: { true })
            preconditionFailure("Missed cancellation")
        } catch is CancellationError {}
    }

    private static func verifyArchivedKeyframeSelection() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".beamscan")
        defer { try? FileManager.default.removeItem(at: archive) }
        let frames = try (0..<62).map { try frame($0, shift: 0.14, textured: false, hasConfidence: $0 != 2) }
        let reader = try writeArchive(frames, to: archive)
        let original = try BeamPoseRefinement.refine(reader: reader, isCancelled: { false })
        precondition(original.isEmpty)
        try damageEncodedPixels(in: archive.appendingPathComponent("block-1.rgbd"))
        try damageEncodedPixels(in: archive.appendingPathComponent("block-2.rgbd"))
        try damageEncodedPixels(in: archive.appendingPathComponent("block-6.rgbd"))
        let selective = try BeamPoseRefinement.refine(reader: reader, isCancelled: { false })
        precondition(selective.isEmpty)
        do {
            try reader.forEachFrame { _ in }
            preconditionFailure("Strict frame traversal must still reject a damaged payload")
        } catch BeamScanStore.StoreError.damagedBlock {}
        try damageEncodedPixels(in: archive.appendingPathComponent("block-61.rgbd"))
        do {
            _ = try BeamPoseRefinement.refine(reader: reader, isCancelled: { false })
            preconditionFailure("The last included frame must be selected even when outside the stride")
        } catch BeamScanStore.StoreError.damagedBlock {}
        var didCheckCancellation = false
        do {
            _ = try BeamPoseRefinement.refine(reader: reader, isCancelled: {
                defer { didCheckCancellation = true }
                return didCheckCancellation
            })
            preconditionFailure("Cancelled refinement must throw")
        } catch is CancellationError {}
    }

    private static func verifyArchivedInterpolation() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".beamscan")
        defer { try? FileManager.default.removeItem(at: archive) }
        let frames = try (0..<62).map { i in
            try frame(i, shift: i == 0 ? 0 : 0.14, hasConfidence: [0, 2, 4, 6, 61].contains(i))
        }
        let reader = try writeArchive(frames, to: archive)
        let active = Array(frames[..<6]) + Array(frames[8...])
        let expected = try BeamPoseRefinement.refine(frames: active)
        precondition(expected[3] != nil && expected[59] != nil, "Fixture must interpolate frame 3 and refine the final frame")
        let original = try BeamPoseRefinement.refine(reader: reader, isCancelled: { false })
        precondition(original == expected, "Reader must index the chosen passes in logical frame order")
        try damageEncodedPixels(in: archive.appendingPathComponent("block-3.rgbd"))
        let interpolated = try BeamPoseRefinement.refine(reader: reader, isCancelled: { false })
        precondition(interpolated == expected, "Interpolation must depend on the archived matrix, not the pixel payload")
    }

    private static func writeArchive(_ frames: [BeamScanStore.Frame], to archive: URL) throws -> BeamScanStore.Reader {
        let writer = try BeamScanStore(url: archive, framesPerBlock: 1)
        for sample in frames {
            precondition(writer.offer(at: sample.metadata.timestamp) { sample })
            writer.waitForPendingWrites()
        }
        let completion = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        writer.finish {
            result = $0
            completion.signal()
        }
        completion.wait()
        _ = try result!.get()
        let history = """
        {"version":1,"starts":[{"block":0,"inferred":false},{"block":6,"inferred":false},{"block":8,"inferred":false}],"excluded":[6]}
        """
        try Data(history.utf8).write(to: archive.appendingPathComponent("capture-history.json"), options: .atomic)
        let reader = try BeamScanStore.Reader(url: archive)
        precondition(reader.summary.frameCount == 60)
        return reader
    }

    private static func damageEncodedPixels(in block: URL) throws {
        var bytes = try Data(contentsOf: block)
        let offset = bytes.withUnsafeBytes {
            precondition($0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) != 0, "Fixture must use compression")
            return 12 + Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)))
        }
        bytes.replaceSubrange(offset..<bytes.count, with: repeatElement(UInt8(0xff), count: bytes.count - offset))
        try bytes.write(to: block)
    }

    private static func frame(_ i: Int, shift: Float, textured: Bool = true, reliable: Bool = true,
                              seed: UInt32 = 31, hasConfidence: Bool = true, brightness: Int = 0,
                              depth: (Int, Int) -> Float = { _, _ in 1.8 }) throws -> BeamScanStore.Frame {
        let width = 320, height = 240, dw = 80, dh = 60
        let meta = BeamScanStore.Metadata(timestamp: Double(i) + 1,
            cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, shift,0,0,1],
            intrinsics: [285,0,0, 0,285,0, 160,120,1], colorWidth: width, colorHeight: height,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
            depthWidth: dw, depthHeight: dh, hasConfidence: hasConfidence)
        var random = seed
        let columns = width / 5
        let blocks = (0..<(columns * (height / 5))).map { _ in
            random = 1664525 &* random &+ 1013904223
            return UInt8(clamping: Int(random >> 24) + brightness)
        }
        var bytes = Data(capacity: width * height * 3 / 2 + dw * dh * 5)
        for y in 0..<height {
            for x in 0..<width { bytes.append(textured ? blocks[y / 5 * columns + x / 5] : 128) }
        }
        bytes.append(Data(repeating: 128, count: width * height / 2))
        for i in 0..<(dw * dh) {
            var bits = depth(i % dw, i / dw).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { bytes.append(contentsOf: $0) }
        }
        if hasConfidence { bytes.append(Data(repeating: reliable ? 2 : 1, count: dw * dh)) }
        return try BeamScanStore.Frame(metadata: meta, packedPixels: bytes)
    }
}
