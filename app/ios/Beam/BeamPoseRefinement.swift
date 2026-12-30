// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Refines camera poses for model generation using only recorded RGB-D observations.
enum BeamPoseRefinement {
    static var isAvailable: Bool { BeamPoseRegistrationAvailable() != 0 }

    private final class Observation {
        let features: OpaquePointer
        init(_ features: OpaquePointer) { self.features = features }
        deinit { BeamReleasePoseFeatures(features) }
    }

    private struct Keyframe {
        let ordinal: Int
        let pose: simd_float4x4
        let observation: Observation

        var origin: SIMD3<Float> { xyz(pose.columns.3) }
        var backward: SIMD3<Float> { xyz(pose.columns.2) }
    }

    #if os(iOS)
    /// A bounded set of RGB-D references from the enabled passes of a saved scan.
    final class SavedViews {
        private let frames: [Keyframe]

        init(reader: BeamScanStore.Reader, shouldContinue: () -> Bool) throws {
            let count = reader.summary.frameCount
            let stride = max(1, (count + 47) / 48)
            var ordinal = 0
            var frames: [Keyframe] = []
            try reader.forEachSelectedFrame(while: shouldContinue, selecting: { metadata in
                defer { ordinal += 1 }
                return metadata.hasConfidence && (ordinal.isMultiple(of: stride) || ordinal == count - 1)
            }) { frame in
                let geometry = frame.metadata.geometry
                guard let observation = frame.withPixels({
                    BeamPoseRefinement.observation(color: $0, depth: $1, geometry: geometry)
                }) else { return }
                frames.append(Keyframe(ordinal: ordinal - 1, pose: geometry.cameraToWorld, observation: observation))
            }
            self.frames = frames
        }

        var isEmpty: Bool { frames.isEmpty }

        func register(_ capture: BeamCaptureFrame) -> simd_float4x4? {
            let live = capture.withPixels { color, depth -> Observation? in
                guard let depth else { return nil }
                return BeamPoseRefinement.observation(color: color, depth: depth, geometry: capture.geometry(for: depth))
            } ?? nil
            guard let live else { return nil }
            let pose = capture.cameraToWorld
            let camera = pose.columns.3
            var best: (transform: simd_float4x4, support: Int)?
            for frame in frames {
                guard let (relative, support, _) = BeamPoseRefinement.match(live, to: frame.observation) else { continue }
                let optical = BeamPoseRefinement.opticalFromCamera
                let raw = frame.pose * optical * relative * optical * pose.inverse
                guard let transform = BeamScanAlignment.gravityAligned(raw, at: camera) else { continue }
                if let best, !BeamScanAlignment.registrationsAgree(best.transform, transform, at: camera) {
                    return nil
                }
                if support > (best?.support ?? 0) { best = (transform, support) }
            }
            return best?.transform
        }
    }

    #endif

    private struct Adjustment {
        var offset = SIMD3<Float>.zero
        var turn = SIMD3<Float>.zero

        var rotation: simd_quatf {
            let angle = simd_length(turn)
            return angle > 0.000001 ? simd_quatf(angle: angle, axis: turn / angle)
                : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
    }

    private struct Link {
        var source: Int
        var target: Int
        var targetFromSource: simd_float4x4
        var strength: Float
    }

    static func refine(frames: [BeamScanStore.Frame],
                       isCancelled: @escaping () -> Bool = { false }) throws -> [Int: simd_float4x4] {
        try refine(count: frames.count, isCancelled: isCancelled, readKeyframes: { select, visit in
            for frame in frames {
                if isCancelled() { throw CancellationError() }
                if select(frame.metadata) { try visit(frame) }
            }
        }, readMetadata: { visit in
            for frame in frames {
                if isCancelled() { throw CancellationError() }
                try visit(frame.metadata)
            }
        })
    }

    static func refine(reader: BeamScanStore.Reader,
                       isCancelled: @escaping () -> Bool) throws -> [Int: simd_float4x4] {
        try refine(reader: reader, isCancelled: isCancelled, recordInterpolation: { _ in })
    }

    fileprivate static func refine(reader: BeamScanStore.Reader, isCancelled: @escaping () -> Bool,
                                   recordInterpolation: (Int) -> Void) throws -> [Int: simd_float4x4] {
        if isCancelled() { throw CancellationError() }
        guard reader.summary.frameCount >= 2, isAvailable else { return [:] }
        var boundaries = IndexSet()
        // The stride only exceeds one for at least 60 frames. Count selected
        // frames, not physical block numbers or successful feature extractions.
        if reader.summary.frameCount >= 60 {
            let passes = try reader.capturePasses(while: { !isCancelled() })
            var offset = 0
            if reader.isHistoryPreview {
                let starts = Set(passes.map(\.id))
                try reader.forEachLocatedMetadata(while: { !isCancelled() }) { _, physical, index, _ in
                    if index == 0 && starts.contains(physical) { boundaries.insert(offset) }
                    offset += 1
                }
            } else {
                for pass in passes where pass.included {
                    boundaries.insert(offset)
                    offset += pass.frameCount
                }
            }
        }
        return try refine(count: reader.summary.frameCount, isCancelled: isCancelled, boundaries: boundaries,
                          recordInterpolation: recordInterpolation, readKeyframes: { select, visit in
            try reader.forEachSelectedFrame(while: { !isCancelled() }, selecting: select, visit)
        }, readMetadata: { visit in
            try reader.forEachMetadata(while: { !isCancelled() }, visit)
        })
    }

    private static func refine(count: Int, isCancelled: @escaping () -> Bool,
                               boundaries: IndexSet = [], recordInterpolation: (Int) -> Void = { _ in },
                               readKeyframes: (_ select: (BeamScanStore.Metadata) -> Bool,
                                               _ visit: (BeamScanStore.Frame) throws -> Void) throws -> Void,
                               readMetadata: (_ visit: (BeamScanStore.Metadata) throws -> Void) throws -> Void)
        throws -> [Int: simd_float4x4] {
        if isCancelled() { throw CancellationError() }
        guard count >= 2, isAvailable else { return [:] }
        let stride = max(count >= 60 ? 2 : 1, (count + 359) / 360)
        var ordinal = 0
        var breaks = boundaries
        var lastTime: TimeInterval?
        var keyframes: [Keyframe] = []
        var links: [Link] = []
        try readKeyframes({ metadata in
            if let lastTime, metadata.timestamp <= lastTime { breaks.insert(ordinal) }
            lastTime = metadata.timestamp
            defer { ordinal += 1 }
            return metadata.hasConfidence && (ordinal.isMultiple(of: stride) || ordinal == count - 1)
        }) { frame in
            if isCancelled() { throw CancellationError() }
            guard let observation = frame.withPixels({
                observation(color: $0, depth: $1, geometry: frame.metadata.geometry)
            }) else { return }
            let current = Keyframe(ordinal: ordinal - 1, pose: frame.metadata.geometry.cameraToWorld, observation: observation)
            for index in nearbyIndices(current, previous: keyframes) {
                if isCancelled() { throw CancellationError() }
                let previous = keyframes[index]
                guard let (inOpticalSpace, support, error) = match(current.observation, to: previous.observation) else { continue }
                let relative = previous.pose * opticalFromCamera * inOpticalSpace * opticalFromCamera * current.pose.inverse
                let shift = simd_distance(xyz(relative * current.pose.columns.3), current.origin)
                let turn = rotationVector(simd_quatf(relative))
                guard shift < 0.45, simd_length(turn) < 0.12 else { continue }
                let strength = min(4, sqrt(Float(support) / 25) * 0.020 / max(0.010, error))
                links.append(Link(source: keyframes.count, target: index, targetFromSource: relative, strength: strength))
            }
            keyframes.append(current)
        }
        if isCancelled() { throw CancellationError() }
        guard !links.isEmpty else { return [:] }
        let adjustments = solve(keyframes, links: links)
        var refined: [Int: simd_float4x4] = [:]
        for (index, frame) in keyframes.enumerated() {
            let adjustment = adjustments[index]
            if let pose = adjusted(frame.pose, by: adjustment) { refined[frame.ordinal] = pose }
        }
        // For longer scans, interpolate between nearby observations with agreeing corrections.
        if stride > 1 {
            var interpolated: [Int: Adjustment] = [:]
            for index in 1..<keyframes.count {
                let lower = keyframes[index - 1].ordinal, upper = keyframes[index].ordinal
                let a = adjustments[index - 1], b = adjustments[index]
                guard upper - lower <= stride, !breaks.intersects(integersIn: (lower + 1)..<(upper + 1)),
                      simd_distance(a.offset, b.offset) < 0.10, simd_distance(a.turn, b.turn) < 0.05 else { continue }
                for number in (lower + 1)..<upper {
                    let blend = Float(number - lower) / Float(upper - lower)
                    interpolated[number] = Adjustment(offset: a.offset + blend * (b.offset - a.offset),
                                                      turn: a.turn + blend * (b.turn - a.turn))
                }
            }
            if !interpolated.isEmpty {
                ordinal = 0
                try readMetadata { metadata in
                    defer { ordinal += 1 }
                    if isCancelled() { throw CancellationError() }
                    guard let adjustment = interpolated[ordinal] else { return }
                    refined[ordinal] = adjusted(metadata.geometry.cameraToWorld, by: adjustment)
                }
                for number in interpolated.keys where refined[number] != nil { recordInterpolation(number) }
            }
        }
        return refined
    }

    private static func nearbyIndices(_ current: Keyframe, previous keyframes: [Keyframe]) -> [Int] {
        let nearby = keyframes.indices.compactMap { index -> (Int, Float)? in
            let previous = keyframes[index]
            let distance = simd_distance(previous.origin, current.origin)
            let similarity = simd_dot(previous.backward, current.backward)
            guard distance < 1.2, similarity > 0.50 else { return nil }
            return (index, distance + 0.5 * (1 - similarity))
        }
        let localStart = max(0, keyframes.count - 5)
        let local = nearby.filter { $0.0 >= localStart }.sorted { $0.0 > $1.0 }.prefix(3)
        let revisits = nearby.filter { $0.0 < localStart }.sorted { $0.1 < $1.1 }.prefix(4)
        return (Array(local) + Array(revisits)).map { $0.0 }
    }

    #if BEAM_POSE_EXPERIMENTS
    /// Host-only paired evaluation. Every comparison uses the same selected
    /// keyframes. No transforms escape into a trajectory or the graph solver.
    struct LoopProbe {
        let source: Int
        let target: Int
        let distant: Bool
        let photoVerified: Bool
        let evidence: BeamPosePlaneEvidence?
        var ambiguous = false

        // Provisional gates for the synthetic experiment. Repeated equipment
        // needs independent context even when its 6 DoF are well constrained.
        var observable: Bool {
            guard !ambiguous, let evidence else { return false }
            return evidence.pairs >= 24 && evidence.medianMeters <= 0.015 && evidence.p90Meters <= 0.04
                && evidence.normalRatio >= 0.005 && evidence.informationRatio >= 0.001
        }
    }

    struct LoopComparison {
        var probes: [LoopProbe] = []
        var featureBytes: UInt64 = 0
        var preparationSeconds: TimeInterval = 0
        var localSeconds: TimeInterval = 0
        var distantSeconds: TimeInterval = 0
        var planeSeconds: TimeInterval = 0
    }

    static func compareLoops(reader: BeamScanStore.Reader, isCancelled: @escaping () -> Bool = { false }) throws -> LoopComparison {
        try compareLoops(count: reader.summary.frameCount, isCancelled: isCancelled) { select, visit in
            try reader.forEachSelectedFrame(while: { !isCancelled() }, selecting: select, visit)
        }
    }

    static func compareLoops(frames: [BeamScanStore.Frame], isCancelled: @escaping () -> Bool = { false }) throws -> LoopComparison {
        try compareLoops(count: frames.count, isCancelled: isCancelled) { select, visit in
            for frame in frames {
                if isCancelled() { throw CancellationError() }
                if select(frame.metadata) { try visit(frame) }
            }
        }
    }

    private static func compareLoops(count: Int, isCancelled: @escaping () -> Bool,
                                     read: (_ select: (BeamScanStore.Metadata) -> Bool,
                                            _ visit: (BeamScanStore.Frame) throws -> Void) throws -> Void) throws -> LoopComparison {
        var report = LoopComparison()
        var keyframes: [Keyframe] = []
        let stride = max(count >= 60 ? 2 : 1, (count + 359) / 360)
        var ordinal = 0
        func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        try read({ metadata in
            defer { ordinal += 1 }
            return metadata.hasConfidence && (ordinal.isMultiple(of: stride) || ordinal == count - 1)
        }) { frame in
            if isCancelled() { throw CancellationError() }
            let start = clock()
            let observed = frame.withPixels { observation(color: $0, depth: $1, geometry: frame.metadata.geometry) }
            report.preparationSeconds += clock() - start
            guard let observed else { return }
            let current = Keyframe(ordinal: ordinal - 1, pose: frame.metadata.geometry.cameraToWorld, observation: observed)
            report.featureBytes += BeamPoseFeatureBytes(observed.features)
            let first = report.probes.count
            var passing: [(probe: Int, frame: Int)] = []
            func inspect(_ index: Int, distant: Bool) throws {
                if isCancelled() { throw CancellationError() }
                let previous = keyframes[index]
                let result = match(observed, to: previous.observation)
                var planes: BeamPosePlaneEvidence?
                if let result {
                    let planeStart = clock()
                    var evidence = BeamPosePlaneEvidence()
                    let valid = withUnsafeBytes(of: result.0) {
                        BeamInspectPosePlanes(observed.features, previous.observation.features,
                                              $0.bindMemory(to: Float.self).baseAddress, &evidence)
                    }
                    report.planeSeconds += clock() - planeStart
                    if valid != 0 { planes = evidence }
                }
                let probe = LoopProbe(source: current.ordinal, target: previous.ordinal, distant: distant,
                                      photoVerified: result != nil, evidence: planes)
                if probe.observable { passing.append((report.probes.count, index)) }
                report.probes.append(probe)
            }
            let localStart = clock()
            for index in nearbyIndices(current, previous: keyframes) { try inspect(index, distant: false) }
            report.localSeconds += clock() - localStart
            let remoteStart = clock()
            let distant = keyframes.indices.compactMap { i -> (Int, Float)? in
                guard simd_distance(keyframes[i].origin, current.origin) >= 1.2 else { return nil }
                let score = BeamPoseAppearanceScore(observed.features, keyframes[i].observation.features)
                return score >= 0.85 ? (i, score) : nil
            }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
            for (i, _) in distant.prefix(4) { try inspect(i, distant: true) }
            // Two physically separated targets with equally valid geometry
            // are not a unique place. Reject both rather than trusting order.
            for a in passing where passing.contains(where: {
                simd_distance(keyframes[a.frame].origin, keyframes[$0.frame].origin) >= 1.2
            }) { report.probes[a.probe].ambiguous = true }
            if distant.count > 4 {
                for i in first..<report.probes.count where report.probes[i].distant { report.probes[i].ambiguous = true }
            }
            report.distantSeconds += clock() - remoteStart
            keyframes.append(current)
        }
        if isCancelled() { throw CancellationError() }
        return report
    }
    #endif

    private static let opticalFromCamera = simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))

    private static func rotationVector(_ q: simd_quatf) -> SIMD3<Float> {
        let vector = q.real >= 0 ? q.imag : -q.imag
        let length = simd_length(vector)
        return length < 0.000001 ? 2 * vector : 2 * atan2(length, abs(q.real)) / length * vector
    }

    private static func adjusted(_ pose: simd_float4x4, by adjustment: Adjustment) -> simd_float4x4? {
        guard simd_length_squared(adjustment.offset) > 0.003 * 0.003
                || simd_length_squared(adjustment.turn) > 0.002 * 0.002 else { return nil }
        var result = simd_float4x4(adjustment.rotation) * pose
        result.columns.3 = pose.columns.3 + SIMD4(adjustment.offset, 0)
        return result
    }

    private static func solve(_ frames: [Keyframe], links: [Link]) -> [Adjustment] {
        var adjustments = [Adjustment](repeating: Adjustment(), count: frames.count)
        var incident = [[Int]](repeating: [], count: frames.count)
        for (index, link) in links.enumerated() {
            incident[link.source].append(index)
            incident[link.target].append(index)
        }
        let centers = frames.map(\.origin)
        let relative = links.map { link in
            (vector: xyz(link.targetFromSource * SIMD4(centers[link.source], 1)) - centers[link.target],
             rotation: simd_quatf(link.targetFromSource))
        }
        for pass in 0..<260 {
            var maxChange: Float = 0
            // Alternate traversal to avoid always propagating a correction in only one direction.
            for item in 1..<frames.count {
                let index = pass.isMultiple(of: 2) ? item : frames.count - item
                guard !incident[index].isEmpty else { continue }
                let prior: Float = 0.025
                var offsets = SIMD3<Float>.zero
                var turns = SIMD3<Float>.zero
                var weight = prior
                for edge in incident[index] {
                    let link = links[edge], observed = relative[edge]
                    let target = adjustments[link.target], source = adjustments[link.source]
                    let displacement = centers[link.target] + target.rotation.act(observed.vector) - centers[link.source]
                    let expected = target.rotation * observed.rotation
                    let turnError = rotationVector(expected.inverse * source.rotation)
                    let positionError = source.offset - target.offset - displacement
                    let error = sqrt(simd_length_squared(positionError) + 1.44 * simd_length_squared(turnError))
                    let factor = link.strength * (pass < 12 ? 1 : min(1, 0.040 / max(error, 0.001)))
                    if index == link.source {
                        offsets += factor * (target.offset + displacement)
                        turns += factor * rotationVector(expected)
                    } else {
                        offsets += factor * (source.offset - displacement)
                        turns += factor * rotationVector(source.rotation * observed.rotation.inverse)
                    }
                    weight += factor
                }
                let offset = offsets / weight
                let turn = turns / weight
                let bounded = Adjustment(offset: offset * min(1, 0.38 / max(0.001, simd_length(offset))),
                                         turn: turn * min(1, 0.12 / max(0.001, simd_length(turn))))
                maxChange = max(maxChange, simd_distance(bounded.offset, adjustments[index].offset),
                                simd_distance(bounded.turn, adjustments[index].turn))
                adjustments[index] = bounded
            }
            if pass >= 12, maxChange < 0.0001 { break }
        }
        return adjustments
    }

    private static func observation(color: BeamCameraPixels, depth: BeamDepthPixels,
                                    geometry: BeamLiDARGeometry) -> Observation? {
        guard color.width >= 80, color.height >= 60, (7...640).contains(depth.width), (7...480).contains(depth.height),
              let confidence = depth.confidence else { return nil }
        let width = min(720, color.width), height = color.height * width / color.width
        guard height >= 32 else { return nil }
        let stepX = Float(color.width) / Float(width), stepY = Float(color.height) / Float(height)
        var luma = [UInt8](repeating: 0, count: width * height)
        var bounds = (min: UInt8.max, max: UInt8.min)
        for y in 0..<height {
            let row = color.luma.row(min(color.height - 1, Int((Float(y) + 0.5) * stepY)))
            for x in 0..<width {
                let value = row.load(fromByteOffset: min(color.width - 1, Int((Float(x) + 0.5) * stepX)), as: UInt8.self)
                luma[y * width + x] = value
                bounds = (min(bounds.min, value), max(bounds.max, value))
            }
        }
        guard bounds.max - bounds.min >= 28 else { return nil }
        let count = depth.width * depth.height
        var values = [Float](repeating: 0, count: count)
        for y in 0..<depth.height {
            let samples = depth.samples.row(y), levels = confidence.row(y)
            for x in 0..<depth.width where levels.load(fromByteOffset: x, as: UInt8.self) >= 2 {
                let z = samples.loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                if (0.30...4).contains(z) { values[y * depth.width + x] = z }
            }
        }
        var stable = [UInt16](repeating: 0, count: count)
        var stableCount = 0
        for y in 1..<depth.height - 1 {
            for x in 1..<depth.width - 1 {
                let i = y * depth.width + x
                let z = values[i]
                guard z > 0 else { continue }
                let tolerance = max(0.026, 0.022 * z)
                var low = z, high = z
                for dy in -1...1 {
                    let j = i + dy * depth.width
                    low = min(low, values[j-1], values[j], values[j+1])
                    high = max(high, values[j-1], values[j], values[j+1])
                }
                guard low > 0, high - low <= tolerance else { continue }
                stable[i] = UInt16((1000 * z).rounded())
                stableCount += 1
            }
        }
        guard stableCount >= 40 else { return nil }
        let k = geometry.intrinsics.columns
        let fx = k.0.x / stepX, fy = k.1.y / stepY
        let cx = k.2.x / stepX - 0.5, cy = k.2.y / stepY - 0.5
        let features = luma.withUnsafeBufferPointer { image in
            stable.withUnsafeBufferPointer { depthValues in
                BeamMakePoseFeatures(image.baseAddress, Int32(width), Int32(height), depthValues.baseAddress,
                                     Int32(depth.width), Int32(depth.height), fx, fy, cx, cy)
            }
        }
        return features.map(Observation.init)
    }

    private static func match(_ source: Observation, to target: Observation) -> (simd_float4x4, Int, Float)? {
        var error: Float = 0
        var output = [Float](repeating: 0, count: 16)
        let support = output.withUnsafeMutableBufferPointer {
            BeamMatchPoseFeatures(source.features, target.features, $0.baseAddress, &error)
        }
        guard support > 0, output.allSatisfy(\.isFinite) else { return nil }
        return (simd_float4x4(columns: (
            SIMD4(output[0], output[1], output[2], output[3]),
            SIMD4(output[4], output[5], output[6], output[7]),
            SIMD4(output[8], output[9], output[10], output[11]),
            SIMD4(output[12], output[13], output[14], output[15])
        )), Int(support), error)
    }

    private static func xyz(_ value: SIMD4<Float>) -> SIMD3<Float> {
        SIMD3(value.x, value.y, value.z)
    }
}

extension BeamScanTrajectory {
    static var cacheDirectory: URL? {
        #if os(iOS)
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(BeamStorageMaintenance.Cache.trajectories.rawValue, isDirectory: true)
        #else
        nil // Host checks supply an isolated temporary cache.
        #endif
    }

    static func refined(reader: BeamScanStore.Reader, cacheDirectory: URL? = Self.cacheDirectory,
                        isCancelled: @escaping () -> Bool) throws -> Self {
        if isCancelled() { throw CancellationError() }
        guard BeamPoseRefinement.isAvailable, reader.summary.frameCount >= 2 else { return .original }
        let input = try inputKey(reader: reader, while: { !isCancelled() })
        let cache = cacheDirectory?.appendingPathComponent(input).appendingPathExtension("json")
        if let cache, let result = try? load(from: cache, reader: reader, while: { !isCancelled() }),
           result.mode == .refined, result.inputKey == input {
            if isCancelled() { throw CancellationError() }
            return result
        }
        if isCancelled() { throw CancellationError() }
        var interpolated = Set<Int>()
        let poses = try BeamPoseRefinement.refine(reader: reader, isCancelled: isCancelled) { interpolated.insert($0) }
        let result = try Self(reader: reader, poses: poses, interpolated: interpolated, while: { !isCancelled() })
        guard result.mode == .original || result.inputKey == input else { throw Failure.staleInput }
        // Keep the original scan and any previous complete cache intact if
        // cancellation, low storage or a concurrent cache purge interrupts us.
        if let cache, result.mode == .refined {
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? result.write(to: cache, while: { !isCancelled() })
        }
        if isCancelled() { throw CancellationError() }
        return result
    }
}
