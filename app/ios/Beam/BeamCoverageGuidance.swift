// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// A single live ray. Read only the center and its four support pixels, then
/// visit the published spatial blocks intersecting that ray at measured depth.
enum BeamCoverageGuidance {
    #if os(iOS)
    static func sample(_ capture: BeamCaptureFrame, uvs: [SIMD2<Float>], filter: BeamDepthFilter,
                       archiveFromSession: simd_float4x4, snapshot: BeamSpatialPointMap.Snapshot,
                       revision: Int, mapRevision: Int?, committedBlocks: Int, refreshing: Bool,
                       viewProjection: simd_float4x4, viewport: CGSize) -> BeamCoverageStatus {
        guard let mapRevision else { return .unknown }
        guard !refreshing, revision == mapRevision, committedBlocks == snapshot.publishedBlocks else { return .updating }
        let mask = Mask(projection: viewProjection * archiveFromSession.inverse, size: viewport)
        return capture.withDepth { depth -> BeamCoverageStatus in
            guard let depth else { return .weakDepth }
            return sample(depth: depth, geometry: capture.geometry(for: depth), uvs: uvs, filter: filter,
                          archiveFromSession: archiveFromSession, snapshot: snapshot, revision: revision,
                          mapRevision: mapRevision, committedBlocks: committedBlocks, refreshing: refreshing, mask: mask)
        }
    }
    #endif

    /// Match encodeCoverageMask and beamCoverageVertex, including their pixel
    /// diameter clamp. Values are measured in render target pixels.
    struct Mask {
        let projection: simd_float4x4
        let size: SIMD2<Float>
        let focal: Float

        init?(projection: simd_float4x4, size: CGSize) {
            let pixels = SIMD2(Float(size.width), Float(size.height))
            let (x, y, z, _) = projection.columns
            let f = 0.5 * max(pixels.x * simd_length(SIMD3(x.x, y.x, z.x)),
                              pixels.y * simd_length(SIMD3(x.y, y.y, z.y)))
            guard all(pixels .> 0), f.isFinite, f > 0 else { return nil }
            self.projection = projection
            self.size = pixels
            self.focal = f
        }

        func radius(_ point: SIMD4<Float>, depth: Float, tolerance: Float) -> Float? {
            let clip = projection * point
            guard clip.w > 0, clip.z >= 0, clip.z <= clip.w, abs(clip.w - depth) <= tolerance else { return nil }
            let diameter = min(256, max(4, 0.045 * focal / max(clip.w, 0.05)))
            return simd_length(size * SIMD2(clip.x, clip.y)) / (clip.w * diameter)
        }
    }

    static func sample(depth: BeamDepthPixels, geometry: BeamLiDARGeometry, uvs: [SIMD2<Float>],
                       filter: BeamDepthFilter, archiveFromSession: simd_float4x4,
                       snapshot: BeamSpatialPointMap.Snapshot, revision: Int, mapRevision: Int?,
                       committedBlocks: Int, refreshing: Bool, mask: Mask? = nil) -> BeamCoverageStatus {
        var input = BeamCoverageStatus.Input(revision: revision, mapRevision: mapRevision, committedBlocks: committedBlocks,
                                             mappedBlocks: snapshot.publishedBlocks, refreshing: refreshing, inMap: true,
                                             visible: true, confidence: nil, supported: false, recorded: false, directions: 0)
        let initial = BeamCoverageStatus.classify(input)
        guard initial == .weakDepth else { return initial }
        guard uvs.count == 4, depth.width > 0, depth.height > 0 else { return .unknown }
        let uv = uvs[2] + 0.5 * (uvs[3] - uvs[2]) + 0.5 * (uvs[0] - uvs[2])
        guard all(uv .>= 0), all(uv .< 1) else { return .unknown }
        guard let levels = depth.confidence, levels.widthBytes >= depth.width, levels.height >= depth.height else {
            return .weakDepth
        }
        let x = min(depth.width - 1, Int(uv.x * Float(depth.width)))
        let y = min(depth.height - 1, Int(uv.y * Float(depth.height)))
        func meters(_ x: Int, _ y: Int) -> Float {
            depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
        }
        let measured = meters(x, y)
        let confidence = levels.row(y).load(fromByteOffset: x, as: UInt8.self)
        guard measured.isFinite, measured > 0, (max(1, filter.confidence)...UInt8.max).contains(confidence),
              confidence <= 2 else { return .weakDepth }
        guard filter.accepts(measured, confidence: confidence) else { return .unknown }
        guard supported(depth, x: x, y: y, measured: measured, filter: filter) else { return .weakDepth }
        input.confidence = confidence
        input.supported = true

        guard let session = geometry.worldPoint(uv: uv, depth: measured) else { return .unknown }
        let p = archiveFromSession * SIMD4(session, 1)
        let world = SIMD3(p.x, p.y, p.z)
        let tolerance = min(0.12, min(0.055, 0.025 + measured * 0.006) + max(0, measured - 2.5) * 0.021)
        if let window = snapshot.coverageWindow {
            guard known(world, tolerance: tolerance, in: window) else { return .unknown }
        } else if snapshot.blocks.reduce(0, { $0 + $1.points.count }) != snapshot.archivedPointCount {
            return .unknown
        }
        let camera = archiveFromSession * geometry.cameraToWorld
        let eye = camera.columns.3
        let ray = (world - SIMD3(eye.x, eye.y, eye.z)) / measured
        let forward = -SIMD3(camera.columns.2.x, camera.columns.2.y, camera.columns.2.z)
        let disk = max(0.0225, mask.map { 2 * (measured + tolerance) / $0.focal } ?? 0)
        let range = tolerance * simd_length(ray) + disk
        guard let lower = BeamSpatialPointMap.blockID(world - range),
              let upper = BeamSpatialPointMap.blockID(world + range) else { return .unknown }
        var fringe = false
        for block in snapshot.blocks where all(block.id .>= lower) && all(block.id .<= upper) {
            for (i, point) in block.points.enumerated() {
                let radius: Float
                if let mask {
                    guard let r = mask.radius(point.position, depth: measured, tolerance: tolerance) else { continue }
                    radius = r
                } else {
                    let delta = SIMD3(point.position.x, point.position.y, point.position.z) - world
                    let axial = simd_dot(delta, forward)
                    guard abs(axial) <= tolerance else { continue }
                    radius = simd_length(delta - axial * ray) / disk
                }
                guard radius < 1 else { continue }
                // A feathered edge cannot by itself establish a recorded or a missing surface.
                if radius > 0.78 { fringe = true; continue }
                input.recorded = true
                input.directions = block.hasDirectionalSupport(at: i) ? 2 : 1
                if input.directions == 2 { return BeamCoverageStatus.classify(input) }
            }
        }
        if fringe && !input.recorded { return .unknown }
        return BeamCoverageStatus.classify(input)
    }

    // Both the operator cue and the diagnostic denominator need the same two-axis
    // evidence as beamMeasuredDepth(requireSupport: true). Range alone is insufficient.
    fileprivate static func supported(_ depth: BeamDepthPixels, x: Int, y: Int,
                                      measured: Float, filter: BeamDepthFilter) -> Bool {
        guard let levels = depth.confidence else { return false }
        func adjacent(_ x: Int, _ y: Int) -> Bool {
            guard (0..<depth.width).contains(x), (0..<depth.height).contains(y) else { return false }
            let level = levels.row(y).load(fromByteOffset: x, as: UInt8.self)
            let z = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
            return level > 0 && level <= 2 && filter.accepts(z, confidence: level) && abs(z - measured) <= 0.025
        }
        return (adjacent(x - 2, y) || adjacent(x + 2, y)) && (adjacent(x, y - 2) || adjacent(x, y + 2))
    }

    /// Same origin, depth tolerance and little-endian bit layout as beamCoverageUnknown.
    private static func known(_ world: SIMD3<Float>, tolerance: Float, in window: BeamSpatialPointMap.CoverageWindow) -> Bool {
        let bounds = window.originAndSide
        let side = Int(bounds.w)
        let scale = 1 / BeamSpatialPointMap.blockSize
        let local = world * scale - SIMD3<Float>(SIMD3(bounds.x, bounds.y, bounds.z))
        guard side > 0, side <= 1024, window.omittedBlocks.count >= (side * side * side + 31) / 32,
              all(local .>= 0), all(local .< Float(side)) else { return false }
        let pad = tolerance * scale
        let lower = SIMD3<Int>(simd_max(.zero, local - pad).rounded(.down))
        let upper = SIMD3<Int>(simd_min(SIMD3(repeating: Float(side) - 0.0001), local + pad).rounded(.down))
        for z in lower.z...upper.z {
            for y in lower.y...upper.y {
                for x in lower.x...upper.x {
                    let i = (z * side + y) * side + x
                    if window.omittedBlocks[i >> 5] & (1 << (i & 31)) != 0 { return false }
                }
            }
        }
        return true
    }
}

#if os(macOS) || DEBUG || BEAM_DIAGNOSTICS
/// Independent metric check on 144 rays. Keep all range-valid hits for comparison
/// with older runs, including those that do not have reliable surface evidence.
struct BeamCoverageProbe {
    static let side = 12
    let valid: Int
    let saved: Int
    let supported: Int
    let savedSupported: Int

    var reading: String {
        "saved=\(saved);new=\(valid - saved);valid=\(valid);total=\(Self.side * Self.side);" +
            "supported=\(supported);savedSupported=\(savedSupported)"
    }

    static func sample(depth: BeamDepthPixels, geometry: BeamLiDARGeometry, uvs: [SIMD2<Float>],
                       filter: BeamDepthFilter, blocks: [BeamSpatialPointMap.Block],
                       archiveFromSession: simd_float4x4) -> Self {
        guard let confidence = depth.confidence, uvs.count == 4 else {
            return Self(valid: 0, saved: 0, supported: 0, savedSupported: 0)
        }
        var points = [SIMD3<Float>]()
        var supported = Set<Int>()
        for row in 0..<side {
            for column in 0..<side {
                let displayX = 0.18 + (Float(column) + 0.5) / Float(side) * 0.64
                let displayY = 0.23 + (Float(row) + 0.5) / Float(side) * 0.49
                let uv = uvs[2] + displayX * (uvs[3] - uvs[2]) + displayY * (uvs[0] - uvs[2])
                guard uv.x >= 0, uv.x < 1, uv.y >= 0, uv.y < 1 else { continue }
                let x = Int(uv.x * Float(depth.width)), y = Int(uv.y * Float(depth.height))
                let meters = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                let level = confidence.row(y).load(fromByteOffset: x, as: UInt8.self)
                guard (1...2).contains(level), filter.accepts(meters, confidence: level),
                      let world = geometry.worldPoint(x: x, y: y, depth: meters) else { continue }
                let p = archiveFromSession * SIMD4(world, 1)
                if BeamCoverageGuidance.supported(depth, x: x, y: y, measured: meters, filter: filter) {
                    supported.insert(points.count)
                }
                points.append(SIMD3(p.x, p.y, p.z))
            }
        }
        let saved = matches(points, in: blocks)
        return Self(valid: points.count, saved: saved.count, supported: supported.count,
                    savedSupported: supported.intersection(saved).count)
    }

    private static func matches(_ probes: [SIMD3<Float>], in blocks: [BeamSpatialPointMap.Block]) -> Set<Int> {
        guard !probes.isEmpty, !blocks.isEmpty else { return [] }
        let radius: Float = 0.04
        func cell(_ p: SIMD3<Float>) -> SIMD3<Int32> { SIMD3<Int32>((p / radius).rounded(.down)) }
        var neighbors = [SIMD3<Int32>: [Int]]()
        for (i, probe) in probes.enumerated() {
            let center = cell(probe)
            for x: Int32 in -1...1 {
                for y: Int32 in -1...1 {
                    for z: Int32 in -1...1 { neighbors[center &+ SIMD3(x, y, z), default: []].append(i) }
                }
            }
        }
        var matched = Set<Int>()
        for block in blocks {
            for point in block.points {
                let p = SIMD3(point.position.x, point.position.y, point.position.z)
                guard let candidates = neighbors[cell(p)] else { continue }
                for i in candidates where simd_distance_squared(probes[i], p) <= radius * radius { matched.insert(i) }
                if matched.count == probes.count { return matched }
            }
        }
        return matched
    }
}
#endif
