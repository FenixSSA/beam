// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation
import simd

@main
enum BeamCapturePolicyTests {
    typealias Policy = BeamCapturePolicy

    static func main() throws {
        try verifyBaselineCadence()
        try verifyScore()
        try verifyBudgetedBurst()
        try verifyReplayCost()
        verifyThermalHysteresis()
        verifyPreviewCadence()
        try verifyHotRecordingParity()
        verifyDepthOnlyAccess()
        verifyPace()
        print("Diagnostic candidate scoring, archive parity, motion and capture cadence passed")
    }

    static func pose(_ x: Float = 0, degrees: Float = 0) -> simd_float4x4 {
        var matrix = simd_float4x4(simd_quatf(angle: degrees * .pi / 180, axis: SIMD3(0, 1, 0)))
        matrix.columns.3.x = x
        return matrix
    }

    static func frame(_ t: TimeInterval, _ camera: simd_float4x4, confidence: UInt8 = 2,
                      texture: Bool = false, relief: Bool = false) throws -> BeamScanStore.Frame {
        let metadata = BeamScanStore.Metadata(
            timestamp: t, cameraToWorld: BeamScanStore.archivePose(camera)!,
            intrinsics: [48, 0, 0, 0, 48, 0, 24, 18, 1], colorWidth: 48, colorHeight: 36,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
            colorPrimaries: nil, transferFunction: nil, depthWidth: 24, depthHeight: 18, hasConfidence: true)
        let luma = (0..<(48 * 36)).map { texture && $0 % 2 == 0 ? UInt8(0) : 128 }
        var pixels = Data(luma)
        pixels.append(Data(repeating: 128, count: 48 * 18))
        var depths = [Float](repeating: 2, count: 24 * 18)
        if relief {
            for row in 5...12 {
                for column in 6...16 { depths[row * 24 + column] = 0.55 }
            }
        }
        pixels.append(contentsOf: depths.withUnsafeBytes { Array($0) })
        pixels.append(Data(repeating: confidence, count: 24 * 18))
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
    }

    static func candidate(_ frame: BeamScanStore.Frame, tracking: Bool = true) -> Policy.Candidate {
        frame.withPixels { camera, depth in
            Policy.Candidate.make(geometry: frame.metadata.geometry, luma: camera.luma, depth: depth, tracking: tracking)
        }
    }

    static func verifyBaselineCadence() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for diagnostic in [false, true] {
            let url = folder.appendingPathComponent("scan-\(diagnostic).beamscan")
            let store = try BeamScanStore(url: url, framesPerBlock: 1)
            let offers: [(Double, simd_float4x4, BeamScanStore.Admission)] = [
                (0, pose(), .accepted), (0.499, pose(1), .skipped), (0.5, pose(0.0799), .skipped),
                (0.5, pose(0.08), .accepted), (1, pose(0.08, degrees: 5.99), .skipped),
                (1, pose(0.08, degrees: 6), .accepted), (2, pose(0.08, degrees: 6), .skipped),
            ]
            var reference: Policy.Candidate?
            for (time, transform, expected) in offers {
                let input = try frame(time, transform)
                let actual = store.offerStatus(at: time, cameraPose: transform) { input }
                precondition(actual == expected, "Cadence failed at \(time)")
                if diagnostic {
                    let sample = candidate(input)
                    _ = Policy.score(sample, against: reference)
                    if actual == .accepted { reference = sample }
                }
                store.waitForPendingWrites()
            }
            let done = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 5) == .success)
            let saved = try result!.get()
            precondition(saved.frameCount == 3 && saved.blockCount == 3)
            var times: [Double] = []
            try BeamScanStore.Reader(url: url).forEachFrame { times.append($0.metadata.timestamp) }
            precondition(times == [0, .init(0.5), 1])
        }
    }

    static func verifyScore() throws {
        let base = candidate(try frame(1, pose()))
        let shift = candidate(try frame(2, pose(1.2), texture: true))
        let same = Policy.score(base, against: base)
        precondition(same.overlap == 1 && same.novelty == 0 && same.sharpness == 0 && same.confident == 1)
        let changed = Policy.score(shift, against: base)
        precondition(changed.novelty! > 0.4 && changed.sharpness > 0 && changed.reason == "new_area")
        let lost = candidate(try frame(2, pose(1.2)), tracking: false)
        let unsafe = Policy.score(lost, against: base)
        precondition(unsafe.reason == "tracking" && unsafe.novelty == nil)
        let weak = candidate(try frame(2, pose(1.2), confidence: 0))
        precondition(Policy.score(weak, against: base).reason == "weak_depth")
        precondition(Policy.score(base, against: weak).overlap == nil)
        precondition(Policy.score(base, against: nil).reason == "no_reference")
    }

    static func verifyPace() {
        for (speed, angle, expected) in [(0.84 as Float, 0 as Float, false), (0.86, 0, true),
                                         (0, 34.8, false), (0, 35.2, true)] {
            var pace = BeamCapturePace()
            var warned = false
            for n in 0...60 {
                let t = Float(n) / 30
                if pace.observe(at: Double(t), pose: pose(speed * t, degrees: angle * t)) { warned = true }
            }
            precondition(warned == expected)
        }
    }

    static func verifyBudgetedBurst() throws {
        let recording = UUID()
        let base = candidate(try frame(0, pose()))
        let textured = candidate(try frame(0.25, pose(degrees: 27), texture: true))
        let wall = candidate(try frame(0.25, pose(degrees: 27)))
        let valve = candidate(try frame(0.25, pose(1.1), relief: true))
        let lost = candidate(try frame(0.25, pose(1.1), texture: true), tracking: false)
        var policy = Policy.Burst(recording: recording, revision: 2, enabled: true)
        func decide(_ time: Double, _ current: Policy.Candidate, status: String = "skipped", queued: Int? = 0,
                    disk: Bool = true, bytes: Int = 12_000_000, thermal: ProcessInfo.ThermalState = .nominal,
                    revision: Int = 2, session: UUID? = nil) -> Policy.CaptureDecision {
            let budget = Policy.Budget(recording: session ?? recording, revision: revision, timestamp: time,
                                       status: status, queued: queued, diskNormal: disk, frameBytes: bytes, thermal: thermal)
            return policy.decide(candidate: Policy.score(current, against: base), budget: budget)
        }
        precondition(decide(0, base, status: "accepted") == .baseline)
        precondition(decide(0.25, wall) == .skip("flat"))
        precondition(decide(0.26, lost) == .skip("tracking"))
        precondition(decide(0.27, textured, queued: 3) == .skip("queue"))
        precondition(decide(0.28, textured, queued: nil) == .skip("queue"))
        precondition(decide(0.29, textured, disk: false) == .skip("disk"))
        precondition(decide(0.30, textured, thermal: .serious) == .skip("thermal"))
        precondition(decide(0.31, textured, thermal: .critical) == .skip("thermal"))
        precondition(decide(0.32, textured, revision: 1) == .skip("stale"))
        precondition(decide(0.33, textured, session: UUID()) == .skip("stale"))
        precondition(decide(0.34, textured, status: "waiting") == .skip("waiting"))
        precondition(decide(0.35, textured, bytes: Int.max) == .skip("bytes"))
        precondition(decide(0.36, textured) == .additional, "First eligible unique view was delayed")
        precondition(decide(0.37, valve) == .skip("interval"))
        precondition(decide(0.60, textured) == .skip("repeat"))
        precondition(decide(0.61, valve, bytes: 20_000_000) == .skip("bytes"))
        precondition(decide(0.62, valve) == .additional, "Close relief can be useful even with flat color")
        precondition(decide(0.90, textured) == .skip("burst_limit"))
        precondition(decide(1.00, base, status: "accepted") == .baseline)
        precondition(decide(2.70, textured) == .additional)
        precondition(policy.additionalFrames == 3 && policy.additionalBytes == 36_000_000)
        policy = Policy.Burst(recording: recording, revision: 2, enabled: false)
        precondition(decide(0, base, status: "accepted") == .baseline)
        precondition(decide(0.25, valve) == .skip("disabled"))
        precondition(policy.additionalFrames == 0 && policy.additionalBytes == 0)
    }

    static func verifyThermalHysteresis() {
        for mode in [Policy.PreviewExperiment.off, .rate, .detail] {
            var policy = Policy.PreviewThermal(experiment: mode)
            func check(_ t: Int, _ state: ProcessInfo.ThermalState, _ level: Int) {
                let recommendation = policy.observe(state, at: Double(t))
                precondition(recommendation.framesPerSecond == (mode == .rate ? [32, 20, 15][level] : 32))
                precondition(recommendation.mapStride == (mode == .detail ? [1, 2, 4][level] : 1))
            }
            check(0, .nominal, 0)
            check(1, .fair, 0)
            check(2, .serious, 1)
            for t in 3...16 { check(t, t.isMultiple(of: 2) ? .serious : .fair, 1) }
            check(17, .critical, 2)
            for t in 18...37 { check(t, .serious, 2) }
            check(38, .serious, 1)
            for t in 39...58 { check(t, .fair, 1) }
            check(59, .nominal, 0)
            check(60, .serious, 1)
            check(61, .nominal, 1)
            check(100, .nominal, 1)
            policy.stop()
            check(0, .nominal, 0)
        }
    }

    static func verifyPreviewCadence() {
        // Render opportunities arrive at 30 Hz, even when ARKit supplies 60 frames/s.
        func slots(_ state: ProcessInfo.ThermalState, enabled: Bool) -> [Int] {
            var cadence = Policy.PreviewCadence(enabled: enabled)
            var indices = [Int]()
            for frame in 0..<300 {
                let jitter = Double((frame * 11) % 7) * 0.00003
                let t = 1_000_000 + Double(frame) / 30 + jitter
                if cadence.shouldDraw(at: t, thermal: state) { indices.append(frame) }
            }
            return indices
        }
        precondition(slots(.serious, enabled: false).count == 300)
        precondition(slots(.fair, enabled: true).count == 300)
        let hot = slots(.serious, enabled: true)
        precondition(hot.count == 200, "Do not turn 20 fps into either 30 or 15")
        precondition(zip(hot.dropFirst(), hot).allSatisfy { (1...2).contains($0 - $1) })
        precondition(slots(.critical, enabled: true) == Array(stride(from: 0, to: 300, by: 2)))
        var cadence = Policy.PreviewCadence(enabled: true)
        precondition(cadence.shouldDraw(at: 0, thermal: .critical))
        precondition(!cadence.shouldDraw(at: 0.033, thermal: .nominal))
        precondition(cadence.shouldDraw(at: 5, thermal: .fair))
        precondition(!cadence.shouldDraw(at: 5.033, thermal: .fair))
        precondition(cadence.shouldDraw(at: 1, thermal: .fair))
        cadence.stop()
        precondition(cadence.shouldDraw(at: 1.033, thermal: .fair))
        precondition(cadence.shouldDraw(at: 1.066, thermal: .fair))
    }

    static func verifyHotRecordingParity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = try (0..<180).map { i in
            try frame(Double(i) / 30, pose(Float(i) * 0.01, degrees: Float(i)), texture: true, relief: i >= 120)
        }
        for enabled in [false, true] {
            let url = root.appendingPathComponent("thermal-\(enabled).beamscan")
            let store = try BeamScanStore(url: url, framesPerBlock: 1)
            var cadence = Policy.PreviewCadence(enabled: enabled)
            var shown = 0
            var accepted = [Int]()
            var skippedDisplay = [Int]()
            for (i, item) in input.enumerated() {
                let t = item.metadata.timestamp
                let result = store.offerStatus(at: t, cameraPose: item.metadata.geometry.cameraToWorld) { item }
                if result == .accepted { accepted.append(i) }
                store.waitForPendingWrites()
                if cadence.shouldDraw(at: t, thermal: i < 90 ? .serious : .critical) {
                    shown += 1
                } else {
                    skippedDisplay.append(i)
                }
            }
            let done = DispatchSemaphore(value: 0)
            store.finish { _ in done.signal() }
            precondition(done.wait(timeout: .now() + 5) == .success)
            precondition(shown == (enabled ? 105 : 180))
            precondition(accepted == Array(stride(from: 0, to: 180, by: 15)))
            if enabled { precondition(!Set(accepted).isDisjoint(with: skippedDisplay)) }
            var index = 0
            try BeamScanStore.Reader(url: url).forEachFrame { saved in
                let original = input[accepted[index]]
                precondition(saved.packedPixels == original.packedPixels)
                precondition(saved.metadata.timestamp == original.metadata.timestamp)
                precondition(saved.metadata.cameraToWorld == original.metadata.cameraToWorld)
                index += 1
            }
            precondition(index == accepted.count)
        }
    }

    static func verifyDepthOnlyAccess() {
        func buffer(_ format: OSType, width: Int = 7) -> CVPixelBuffer {
            var result: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, width, 5, format, nil, &result) == kCVReturnSuccess)
            return result!
        }
        let depth = buffer(kCVPixelFormatType_DepthFloat32)
        let confidence = buffer(kCVPixelFormatType_OneComponent8)
        func write<T>(_ value: T, to target: CVPixelBuffer) {
            precondition(CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(target, []) }
            let offset = 4 * CVPixelBufferGetBytesPerRow(target) + 6 * MemoryLayout<T>.stride
            CVPixelBufferGetBaseAddress(target)!.storeBytes(of: value, toByteOffset: offset, as: T.self)
        }
        write(Float(2.125), to: depth)
        write(UInt8(2), to: confidence)
        BeamDepthPixels.withLockedBuffers(depth, confidence: confidence) { pixels in
            precondition(pixels?.width == 7 && pixels?.height == 5)
            precondition(pixels?.samples.row(4).loadUnaligned(fromByteOffset: 24, as: Float.self) == 2.125)
            precondition(pixels?.confidence?.row(4).load(fromByteOffset: 6, as: UInt8.self) == 2)
        }
        BeamDepthPixels.withLockedBuffers(confidence, confidence: depth) { precondition($0 == nil) }
        BeamDepthPixels.withLockedBuffers(nil, confidence: confidence) { precondition($0 == nil) }
        let wrongSize = buffer(kCVPixelFormatType_OneComponent8, width: 6)
        BeamDepthPixels.withLockedBuffers(depth, confidence: wrongSize) {
            precondition($0 != nil && $0?.confidence == nil)
        }
    }

    static func verifyReplayCost() throws {
        let recording = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(recording.uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try (0...8).map { try frame(Double($0) / 4, pose(degrees: Float($0 * 22)), texture: true) }
        func finish(_ store: BeamScanStore) throws -> BeamScanStore.Summary {
            let done = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 5) == .success)
            return try result!.get()
        }
        let referenceURL = root.appendingPathComponent("reference.beamscan")
        let standard = try BeamScanStore(url: referenceURL, framesPerBlock: 1)
        let admissions = source.map { input in
            let admission = standard.offerStatus(at: input.metadata.timestamp,
                                                 cameraPose: input.metadata.geometry.cameraToWorld) { input }
            standard.waitForPendingWrites()
            return admission
        }
        _ = try finish(standard)
        var referenceTimes = [TimeInterval]()
        try BeamScanStore.Reader(url: referenceURL).forEachFrame { referenceTimes.append($0.metadata.timestamp) }
        func replay(enabled: Bool, mode: Policy.PreviewExperiment) throws -> (times: [Double], bytes: Int64, cues: [Bool]) {
            let url = root.appendingPathComponent(UUID().uuidString + ".beamscan")
            let store = try BeamScanStore(url: url, framesPerBlock: 1, minimumFrameInterval: 0)
            var burst = Policy.Burst(recording: recording, revision: 1, enabled: enabled)
            var preview = Policy.PreviewThermal(experiment: mode)
            var reference: Policy.Candidate?
            var expected = [BeamScanStore.Frame]()
            var pace = BeamCapturePace()
            var cues = [Bool]()
            for (i, input) in source.enumerated() {
                let t = input.metadata.timestamp
                let thermal: ProcessInfo.ThermalState = i >= 6 ? .serious : .nominal
                _ = preview.observe(thermal, at: t)
                cues.append(pace.observe(at: t, pose: input.metadata.geometry.cameraToWorld))
                let base = admissions[i] == .accepted
                let budget = Policy.Budget(recording: recording, revision: 1, timestamp: t,
                                           status: String(describing: admissions[i]), queued: 0, diskNormal: true,
                                           frameBytes: input.packedPixels.count, thermal: thermal)
                let current = candidate(input)
                let decision = burst.decide(candidate: Policy.score(current, against: reference), budget: budget)
                if base { reference = current }
                guard decision == .baseline || decision == .additional else { continue }
                expected.append(input)
                precondition(store.offer(at: t) { input })
                store.waitForPendingWrites()
            }
            let saved = try finish(store)
            var times = [Double]()
            try BeamScanStore.Reader(url: url).forEachFrame { item in
                let original = expected[times.count]
                precondition(item.packedPixels == original.packedPixels)
                precondition(item.metadata.timestamp == original.metadata.timestamp)
                precondition(item.metadata.cameraToWorld == original.metadata.cameraToWorld)
                times.append(item.metadata.timestamp)
            }
            precondition(times.count == expected.count && times.count == saved.frameCount)
            return (times, saved.byteCount, cues)
        }
        let baseline = try replay(enabled: false, mode: .off)
        let extra = try replay(enabled: true, mode: .off)
        precondition(baseline.times == referenceTimes && referenceTimes == [0, 0.5, 1, 1.5, 2])
        precondition(extra.times == [0, 0.25, 0.5, 0.75, 1, 1.5, 2] && extra.bytes > baseline.bytes)
        for mode in [Policy.PreviewExperiment.rate, .detail] {
            let standard = try replay(enabled: false, mode: mode)
            let experimental = try replay(enabled: true, mode: mode)
            precondition(standard.times == baseline.times && experimental.times == extra.times)
            precondition(standard.cues == baseline.cues && experimental.cues == baseline.cues)
        }
        print("Synthetic replay | base", baseline.times.count, baseline.bytes, "bytes | burst", extra.times.count,
              extra.bytes, "bytes | delta", extra.bytes - baseline.bytes, "bytes")
    }
}
