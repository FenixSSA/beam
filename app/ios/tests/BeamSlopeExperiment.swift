// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import Foundation
import simd

/// Shared by the macOS replays. Never linked into capture or archive generation.
enum BeamSlopeExperiment {
    static func appendCandidates(to observations: inout [BeamPointObservation], depth: BeamDepthPixels,
                                 color: BeamCameraPixels, geometry: BeamLiDARGeometry, camera: SIMD3<Float>) {
        for y in stride(from: 0, to: depth.height, by: 2) {
            for x in stride(from: 0, to: depth.width, by: 2) {
                guard let meters = candidate(depth, x: x, y: y),
                      let position = geometry.worldPoint(x: x, y: y, depth: meters) else { continue }
                let point = BeamMetalPoint(position: position, color: color.color(uv: geometry.imageUV(x: x, y: y)))
                // Rank below every production observation. Never replace a measured representative.
                let evidence = SIMD4(simd_normalize(camera - position), Float(1))
                observations.append(BeamPointObservation(point: point, evidence: evidence))
            }
        }
    }

    /// Variant 4. Consider only centers rejected along one axis, with full support on the other.
    static func candidate(_ depth: BeamDepthPixels, x: Int, y: Int) -> Float? {
        guard x >= 2, y >= 2, x + 2 < depth.width, y + 2 < depth.height,
              let levels = depth.confidence, levels.widthBytes >= depth.width, levels.height >= depth.height else { return nil }
        func z(_ dx: Int, _ dy: Int) -> Float? {
            guard levels.row(y + dy).load(fromByteOffset: x + dx, as: UInt8.self) == 2 else { return nil }
            let value = depth.samples.row(y + dy).loadUnaligned(fromByteOffset: (x + dx) * 4, as: Float.self)
            return value.isFinite && value > 0 ? value : nil
        }
        guard let center = z(0, 0), (2.5...5).contains(center),
              let l = z(-2, 0), let r = z(2, 0), let t = z(0, -2), let b = z(0, 2) else { return nil }
        let horizontal = abs(l - center) > 0.025 && abs(r - center) > 0.025
        if horizontal {
            guard abs(t - center) <= 0.025, abs(b - center) <= 0.025 else { return nil }
        } else {
            guard abs(l - center) <= 0.025, abs(r - center) <= 0.025,
                  abs(t - center) > 0.025, abs(b - center) > 0.025 else { return nil }
        }

        // Inverse depth is affine on a plane. Check all three scanlines, including intermediate pixels.
        let maxDeviation = min(0.075, center * 0.01875)
        var previousSpan: Float?
        for row in -1...1 {
            func value(_ i: Int) -> Float? { horizontal ? z(i, row) : z(row, i) }
            guard let first = value(-2), let middle = value(0), let last = value(2),
                  abs(middle - center) <= 0.025,
                  abs(first - middle) <= maxDeviation, abs(last - middle) <= maxDeviation else { return nil }
            let span = last - first
            if let previousSpan, span * previousSpan < 0 || abs(span - previousSpan) > 0.025 { return nil }
            previousSpan = span
            var previous = first
            for i in -1...1 {
                let alpha = Float(i + 2) / 4
                let predicted = 1 / ((1 - alpha) / first + alpha / last)
                guard let measured = value(i), abs(predicted - measured) <= 0.005,
                      (measured - previous) * span >= 0 else { return nil }
                previous = measured
            }
            guard (last - previous) * span >= 0 else { return nil }
        }
        return center
    }
}

/// Test-only post-pass for a single uninterrupted archive. Never feed these observations into
/// the recording loop. A zero rank in the final transaction only fills unoccupied cells.
struct BeamSlopeSupplement {
    private var recent: [BeamScanStore.Frame.DepthSample] = []
    private(set) var points: [BeamPointObservation] = []

    mutating func observe(_ frame: BeamScanStore.Frame, candidates: ArraySlice<BeamPointObservation>) {
        let m = frame.metadata
        recent.removeAll { m.timestamp - $0.metadata.timestamp > 6 }
        defer {
            if recent.count >= 48 { recent.removeFirst() }
            recent.append(frame.copyDepth())
        }
        guard !candidates.isEmpty else { return }
        let current = m.geometry.cameraToWorld
        // Pick the latest eligible view by pose alone. A miss cannot trigger a search for a better residual.
        guard let previous = recent.dropLast().reversed().first(where: { item in
            let pose = item.metadata.geometry.cameraToWorld
            let distance = simd_distance(current.columns.3, pose.columns.3)
            return (0.15...0.50).contains(distance) && simd_dot(current.columns.2, pose.columns.2) >= cos(Float.pi / 6)
        }) else { return }
        let g = previous.metadata.geometry
        let inv = g.cameraToWorld.inverse
        let (fx, fy, c) = g.intrinsics.columns
        previous.withPixels { depth in
            guard let confidence = depth.confidence else { return }
            for sample in candidates {
                let p = inv * sample.point.position
                guard p.z < 0 else { continue }
                let u = (c.x - fx.x * p.x / p.z) / Float(g.imageSize.x)
                let v = (c.y + fy.y * p.y / p.z) / Float(g.imageSize.y)
                guard (0..<1).contains(u), (0..<1).contains(v) else { continue }
                let x = Int(u * Float(depth.width)), y = Int(v * Float(depth.height))
                guard x < depth.width, y < depth.height,
                      confidence.row(y).load(fromByteOffset: x, as: UInt8.self) == 2 else { continue }
                let z = depth.samples.row(y).loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                guard z > 0, abs(z + p.z) <= 0.025 else { continue }
                points.append(BeamPointObservation(point: sample.point))
            }
        }
    }

    func publish(into map: BeamLivePointMap) throws {
        guard !points.isEmpty else { return }
        map.stage(observations: points, around: .zero)
        map.publish(refreshing: false)
        if let error = map.error { throw error }
    }
}
#endif
