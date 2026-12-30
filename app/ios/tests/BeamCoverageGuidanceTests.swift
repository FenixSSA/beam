// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamCoverageGuidanceTests {
    private typealias Snapshot = BeamSpatialPointMap.Snapshot
    private static let size = 32
    private static let pixels = size * size
    private static let center = (size + 1) * (size / 2)
    private static let quad: [SIMD2<Float>] = [[0, 1], [1, 1], [0, 0], [1, 0]]
    private static let plain = [Float](repeating: 1, count: pixels)
    private static let strong = [UInt8](repeating: 2, count: pixels)

    static func main() throws {
        verifyCoverageStates()
        verifyProbeSeparatesWeakDepth()
        try verifyPublishedDirections()
        try verifyWindow()
        print("K01 K02 center ray, live mask, support, published revisions and directional evidence passed")
    }

    private static func image<T>(depth: [Float] = plain, levels: [UInt8]? = strong, offset: Float = 0,
                                 body: (BeamLiDARGeometry, BeamDepthPixels) -> T) -> T {
        var pose = matrix_identity_float4x4
        pose.columns.3.x = offset
        let geometry = BeamLiDARGeometry(intrinsics: simd_float3x3(columns: ([24, 0, 0], [0, 24, 0], [16, 16, 1])),
                                         imageSize: .init(repeating: size), depthSize: .init(repeating: size), cameraToWorld: pose)
        return depth.withUnsafeBytes { raw in
            (levels ?? []).withUnsafeBytes { flags in
                let samples = BeamPixelPlane(address: raw.baseAddress!, rowBytes: size * 4, widthBytes: size * 4, height: size)
                let confidence = levels.map { _ in
                    BeamPixelPlane(address: flags.baseAddress!, rowBytes: size, widthBytes: size, height: size)
                }
                return body(geometry, .init(samples: samples, confidence: confidence))
            }
        }
    }

    private static func status(_ snapshot: Snapshot = .init(), depth: [Float] = plain, levels: [UInt8]? = strong,
                               uvs: [SIMD2<Float>] = quad, filter: BeamDepthFilter = .init(), committed: Int? = nil,
                               mapRevision: Int? = 2, refreshing: Bool = false, offset: Float = 0,
                               mask: BeamCoverageGuidance.Mask? = nil) -> BeamCoverageStatus {
        var transform = matrix_identity_float4x4
        transform.columns.3.x = offset
        return image(depth: depth, levels: levels) { geometry, pixels in
            BeamCoverageGuidance.sample(depth: pixels, geometry: geometry, uvs: uvs, filter: filter,
                                        archiveFromSession: transform, snapshot: snapshot, revision: 2,
                                        mapRevision: mapRevision, committedBlocks: committed ?? snapshot.publishedBlocks,
                                        refreshing: refreshing, mask: mask)
        }
    }

    private static func point(_ position: SIMD3<Float>) -> BeamMetalPoint {
        BeamMetalPoint(position: position, color: .zero)
    }

    private static func verifyProbeSeparatesWeakDepth() {
        let ramp = (0..<pixels).map { 3 + Float($0 % size) * 0.03 }
        func sample(_ values: [Float], mapped: Bool) -> BeamCoverageProbe {
            image(depth: values) { geometry, pixels in
                var points = [BeamMetalPoint]()
                if mapped {
                    for i in values.indices {
                        let world = geometry.worldPoint(x: i % size, y: i / size, depth: values[i])!
                        points.append(point(world))
                    }
                }
                return .sample(depth: pixels, geometry: geometry, uvs: quad, filter: .init(confidence: 2),
                               blocks: [.init(id: .zero, revision: 1, points: points)],
                               archiveFromSession: matrix_identity_float4x4)
            }
        }
        let wall = sample(plain, mapped: true)
        precondition(wall.valid == 144 && wall.supported == 144 && wall.savedSupported == 144)
        let empty = sample(plain, mapped: false)
        precondition(empty.supported == 144 && empty.savedSupported == 0, "A real gap must remain visible")
        let slope = sample(ramp, mapped: true)
        precondition(slope.valid == 144 && slope.saved == 144)
        precondition(slope.supported == 0 && slope.savedSupported == 0, "A nearby point cannot validate a weak ray")
        var mixed = ramp
        for i in mixed.indices where i % size < 16 { mixed[i] = 1 }
        let partial = sample(mixed, mapped: true)
        precondition(partial.valid == 144 && partial.saved == 144)
        precondition(partial.supported == 72 && partial.savedSupported == 72)
    }

    private static func verifyCoverageStates() {
        precondition(status(mapRevision: nil) == .unknown)
        precondition(status(mapRevision: 3) == .updating)
        precondition(status(committed: 1) == .updating)
        precondition(status(refreshing: true) == .updating)
        precondition(status(uvs: []) == .unknown)
        precondition(status(levels: nil) == .weakDepth)
        precondition(status() == .unrecorded)
        precondition(status(filter: .init(maximum: 0.7)) == .unknown)
        var levels = strong
        levels[center] = 0
        precondition(status(levels: levels, filter: .init(confidence: 0)) == .weakDepth)
        levels = strong
        levels[center - 2] = 0
        precondition(status(levels: levels) == .unrecorded)
        levels[center + 2] = 0
        precondition(status(levels: levels) == .weakDepth)
        var depths = plain
        depths[center - size * 2] = 1.026
        depths[center + size * 2] = 0.97
        precondition(status(depth: depths) == .weakDepth)
        depths = plain
        depths[center] = .nan
        precondition(status(depth: depths) == .weakDepth)
        var stability = BeamCoverageStatus.Stability()
        let session = UUID()
        for i in 0...18 {
            let current = status(depth: i == 14 ? depths : plain)
            let label = stability.observe(current, recording: session, at: 1 + 0.1 * Double(i))
            if i >= 12 { precondition(label == .unrecorded) }
        }
        let mask = BeamCoverageGuidance.Mask(projection: simd_float4x4(columns: (
            [1.5, 0, 0, 0], [0, 1.5, 0, 0], [0, 0, -1, -1], [0, 0, -0.01, 0]
        )), size: CGSize(width: 640, height: 640))!
        func snapshot(_ p: SIMD3<Float>) -> Snapshot {
            .init(blocks: [.init(id: BeamSpatialPointMap.blockID(p)!, revision: 1, points: [point(p)])],
                  archivedPointCount: 1, publishedBlocks: 1)
        }
        precondition(status(snapshot([0, 0, -1.024]), mask: mask) == .oneSide)
        precondition(status(snapshot([0, 0, -1.05]), mask: mask) == .unrecorded)
        precondition(status(snapshot([0, 0, -0.72]), mask: mask) == .unrecorded)
        precondition(status(snapshot([0.020, 0, -1]), mask: mask) == .unknown)
        precondition(status(snapshot([0.024, 0, -1]), mask: mask) == .unrecorded)
        precondition(status(snapshot([-1.7, 0, -1]), offset: -1.7) == .oneSide)
        let cropped = quad.map { $0 + SIMD2<Float>(0.125, 0) }
        precondition(status(snapshot([1.0 / 6.0, 0, -1]), uvs: cropped) == .oneSide)
        precondition(status(.init(archivedPointCount: 7, publishedBlocks: 2)) == .unknown)
    }

    private static func verifyPublishedDirections() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("live.sqlite")
        do {
            let model = BeamLivePointMap(cacheURL: url)
            let sample = BeamPointObservation(point: point([0, 0, -1]), evidence: [0, 0, 1, 13_000])
            for (i, x) in [Float(0), 0, 0.15].enumerated() {
                let visibility = image(offset: x) { geometry, pixels in
                    BeamSurfaceVisibility.LiveView(geometry, depth: pixels, filter: BeamDepthFilter())!
                }
                model.stage(observations: i == 0 ? [sample] : [], around: SIMD3(x, 0, 0), visibility: visibility)
                precondition(status(model.workingSnapshot, committed: i + 1) == .updating)
                model.publish(throughBlockCount: i + 1)
                precondition(model.error == nil)
                precondition(status(model.workingSnapshot) == (i < 2 ? .oneSide : .recorded))
            }
        }
        let reopened = BeamLivePointMap(cacheURL: url)
        reopened.prepare(around: .zero, maximumBlockCount: 3)
        precondition(status(reopened.workingSnapshot) == .recorded)
    }

    private static func verifyWindow() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        let map = try BeamSpatialPointMap(url: url, maximumWorkingBlocks: 1)
        let partial = try map.update([point([0, 0, -0.5]), point([0, 0, -1])], around: .zero)
        precondition(partial.coverageWindow != nil && status(partial) == .unknown)
        precondition(status(partial, offset: 1.5) == .unrecorded)
        precondition(status(partial, offset: -0.01) == .unknown)
        precondition(status(partial, offset: 10) == .unknown)
        let shown = try map.snapshot(around: [0, 0, -1])
        precondition(status(shown) == .oneSide)
    }
}
