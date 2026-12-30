// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CryptoKit
import Foundation
import simd

/// Unlike the coordinate fingerprint used by saved annotations, a preview
/// revision must change whenever its observations or their selection change.
struct BeamGeometryKey: Equatable {
    let identifier: String

    static func make(reader: BeamScanStore.Reader, filter: BeamDepthFilter,
                     algorithm: String = "weighted-visibility-overview-1", trajectoryID: String = "original",
                     while shouldContinue: () -> Bool = { true }) throws -> BeamGeometryKey {
        guard shouldContinue() else { throw CancellationError() }
        guard let fingerprint = reader.overviewFingerprint(while: shouldContinue) else {
            if !shouldContinue() { throw CancellationError() }
            throw BeamScanStore.StoreError.invalidIndex
        }
        var digest = SHA256()
        fingerprint.withUnsafeBytes { digest.update(bufferPointer: $0) }
        for value in [algorithm, trajectoryID, String(filter.minimum.bitPattern), String(filter.maximum.bitPattern),
                      String(filter.confidence)] {
            digest.update(data: Data("\(value.utf8.count):\(value)".utf8))
        }
        return Self(identifier: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

enum BeamGeometrySource {
    typealias CoverageFrame = (observations: [BeamPointObservation], camera: SIMD3<Float>,
                               visibility: BeamSurfaceVisibility.LiveView?)

    static func coverageFrame(_ frame: BeamScanStore.Frame, filter: BeamDepthFilter, map: BeamLivePointMap,
                              pose: simd_float4x4? = nil) -> CoverageFrame {
        let geometry = frame.metadata.withCameraPose(pose).geometry
        let position = geometry.cameraToWorld.columns.3
        return frame.withPixels { color, depth in
            let observations = depth.makeWeightedMapAndPreviewPointClouds(geometry: geometry, color: color,
                                                                          filter: filter, includePreview: false).observations
            let visibility = map.measureVisibility(geometry, depth: depth, filter: filter, at: frame.metadata.timestamp)
            return (observations, SIMD3(position.x, position.y, position.z), visibility)
        }
    }

    private static func replay(_ reader: BeamScanStore.Reader, filter: BeamDepthFilter,
                               trajectory: BeamScanTrajectory = .original, into map: BeamLivePointMap,
                               while shouldContinue: () -> Bool, report: (Int) -> Void) throws {
        let count = reader.summary.blockCount
        var frames = 0
        var previous: TimeInterval?
        report(0)
        for block in 0..<count {
            guard shouldContinue() else { throw CancellationError() }
            try autoreleasepool {
                try reader.readBlock(block, while: shouldContinue) { frame in
                    guard previous.map({ frame.metadata.timestamp > $0 }) ?? true else {
                        throw BeamScanStore.StoreError.damagedBlock(block)
                    }
                    previous = frame.metadata.timestamp
                    let measured = coverageFrame(frame, filter: filter, map: map, pose: trajectory.pose(at: frames))
                    map.stage(observations: measured.observations, around: measured.camera, visibility: measured.visibility)
                    if let error = map.error { throw error }
                    frames += 1
                    report(frames)
                }
                guard shouldContinue() else { throw CancellationError() }
                map.publish(throughBlockCount: block + 1, refreshing: false)
                if let error = map.error { throw error }
            }
        }
        guard frames == reader.summary.frameCount, map.committedBlockCount == count else {
            throw BeamScanStore.StoreError.invalidIndex
        }
    }

    /// Only reuse fully sealed generations. A broken or locked SQLite cache gets
    /// one fallback to an independent temporary database, never a partial prefix.
    static func restore(_ reader: BeamScanStore.Reader, filter: BeamDepthFilter,
                        into map: BeamLivePointMap, around origin: SIMD3<Float>) throws -> Int {
        let key = try BeamGeometryKey.make(reader: reader, filter: filter, while: { map.isActive })
        let count = reader.summary.blockCount
        func prepare() throws -> Int {
            map.prepare(around: origin, maximumBlockCount: count, matching: key.identifier)
            if let error = map.error { throw error }
            let reused = map.committedBlockCount
            if reused == 0 {
                try replay(reader, filter: filter, into: map, while: { map.isActive }, report: { _ in })
                map.refresh(around: origin)
            }
            if let error = map.error { throw error }
            guard map.isActive else { throw CancellationError() }
            let latest = try BeamScanStore.Reader(url: reader.url)
            guard try BeamGeometryKey.make(reader: latest, filter: filter, while: { map.isActive }) == key else {
                throw BeamScanStore.StoreError.invalidIndex
            }
            if reused == 0 { try map.seal(key.identifier, blocks: count) }
            return reused
        }
        do { return try prepare() }
        catch {
            guard map.isActive, map.error != nil else { throw error }
            map.restartInTemporaryStorage()
            return try prepare()
        }
    }

    static func block(reader: BeamScanStore.Reader, number: Int, filter: BeamDepthFilter,
                      trajectory: BeamScanTrajectory = .original, while shouldContinue: () -> Bool) throws -> [BeamMetalPoint] {
        try trajectory.validate(reader: reader, while: shouldContinue)
        var ordinal = try reader.firstFrameIndex(inSelectedBlock: number)
        var overview = BeamScanOverview()
        try reader.readBlock(number, while: shouldContinue) { frame in
            if let pose = trajectory.pose(at: ordinal) {
                let corrected = try BeamScanStore.Frame(metadata: frame.metadata.withCameraPose(pose),
                                                        packedPixels: frame.packedPixels)
                overview.include(corrected, filter: filter)
            } else {
                overview.include(frame, filter: filter)
            }
            ordinal += 1
        }
        try trajectory.validate(reader: reader, while: shouldContinue)
        return overview.points
    }

    /// Never read the mutable live-coverage DB as measurement geometry. Replay
    /// a private, bounded map in archive order and cache only its final snapshot.
    static func overview(reader: BeamScanStore.Reader, filter: BeamDepthFilter,
                         trajectory: BeamScanTrajectory = .original, cacheDirectory: URL?,
                         while shouldContinue: () -> Bool, report: (Int) -> Void) throws
        -> (points: [BeamMetalPoint], fromCache: Bool) {
        try trajectory.validate(reader: reader, while: shouldContinue)
        let key = try BeamGeometryKey.make(reader: reader, filter: filter, trajectoryID: trajectory.identifier,
                                           while: shouldContinue)
        let file = cacheDirectory?.appendingPathComponent(key.identifier).appendingPathExtension("points")
        if let file, let points = try? BeamScanOverview.readCache(file) {
            guard shouldContinue() else { throw CancellationError() }
            return (points, true)
        }

        let map = BeamLivePointMap()
        let count = reader.summary.blockCount
        try replay(reader, filter: filter, trajectory: trajectory, into: map, while: shouldContinue, report: report)
        var overview = BeamScanOverview()
        if count > 0 {
            try map.visitRebuiltBlocks(matching: count, while: shouldContinue) { overview.include($0) }
        }
        guard try BeamGeometryKey.make(reader: reader, filter: filter, trajectoryID: trajectory.identifier,
                                       while: shouldContinue) == key else {
            throw BeamScanStore.StoreError.invalidIndex
        }
        let points = overview.points
        guard shouldContinue() else { throw CancellationError() }
        if let file { try? BeamScanOverview.writeCache(points, to: file) }
        guard shouldContinue() else { throw CancellationError() }
        return (points, false)
    }
}
