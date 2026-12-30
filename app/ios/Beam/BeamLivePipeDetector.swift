// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

struct BeamLivePipeDetector {
    private var recent: [Observation] = []

    mutating func update(depth: BeamDepthPixels, geometry: BeamLiDARGeometry) -> [BeamPipeFitter.Fit] {
        recent.append(Self.observe(depth: depth, geometry: geometry, limit: 32))
        if recent.count > 7 { recent.removeFirst() }
        return Self.fits(observations: recent, seedLimit: 32)
    }

    func visitEquipmentPoints(_ visit: (SIMD3<Float>) -> Void) {
        for observation in recent {
            for sample in observation.samples { visit(sample.position) }
        }
    }

    func visitSurfaceSamples(_ visit: (BeamPipeFitter.Sample, Bool) -> Void) {
        for (index, observation) in recent.enumerated() {
            let latest = index == recent.count - 1
            for sample in observation.samples { visit(sample, latest) }
        }
    }

    private struct Observation {
        let samples: [BeamPipeFitter.Sample]
        let seeds: [SIMD3<Float>]
    }

    private static func observe(depth: BeamDepthPixels, geometry: BeamLiDARGeometry, limit: Int) -> Observation {
        typealias Sample = BeamPipeFitter.Sample
        let step = 1
        let width = (depth.width + step - 1) / step
        let height = (depth.height + step - 1) / step
        let c = geometry.cameraToWorld.columns.3
        let camera = SIMD3(c.x, c.y, c.z)
        let filter = BeamDepthFilter(minimum: 0.30, maximum: 3.6, confidence: 2)
        guard width >= 11, height >= 11 else { return Observation(samples: [], seeds: []) }
        var points = [SIMD3<Float>?](repeating: nil, count: width * height)
        var meters = [Float](repeating: 0, count: points.count)
        for y in 0..<height {
            let row = depth.samples.row(y * step)
            let confidence = depth.confidence?.row(y * step)
            for x in 0..<width {
                let d = row.loadUnaligned(fromByteOffset: x * step * 4, as: Float.self)
                let confidence = confidence?.load(fromByteOffset: x * step, as: UInt8.self)
                guard filter.accepts(d, confidence: confidence) else { continue }
                let i = y * width + x
                meters[i] = d
                points[i] = geometry.worldPoint(x: x * step, y: y * step, depth: d)
            }
        }
        var normals = [Sample?](repeating: nil, count: points.count)
        var samples: [Sample] = []
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                guard let p = points[i],
                      let a = points[i - 1], let b = points[i + 1],
                      let u = points[i - width], let d = points[i + width] else { continue }
                let depthThreshold = max(0.022, meters[i] * 0.016)
                guard max(abs(meters[i] - meters[i - 1]), abs(meters[i] - meters[i + 1]),
                          abs(meters[i] - meters[i - width]), abs(meters[i] - meters[i + width])) < depthThreshold else { continue }
                let cross = simd_cross(b - a, u - d)
                let magnitude = simd_length(cross)
                guard magnitude > 0.000001 else { continue }
                let n = cross * (simd_dot(cross, camera - p) >= 0 ? 1 / magnitude : -1 / magnitude)
                let sample = Sample(position: p, normal: n)
                normals[i] = sample
                samples.append(sample)
            }
        }
        var scored: [(weight: Float, i: Int)] = []
        for y in 5..<(height - 5) {
            for x in 5..<(width - 5) {
                let i = y * width + x
                guard let s = normals[i] else { continue }
                var curvature: Float = 0
                for offset in [4, 4 * width, 3 * (width + 1), 3 * (width - 1)] {
                    guard let a = normals[i - offset], let b = normals[i + offset] else { continue }
                    let tangent = b.position - a.position
                    let span = simd_length(tangent)
                    guard (0.025...0.145).contains(span),
                          simd_dot(a.normal, s.normal) > 0.45, simd_dot(b.normal, s.normal) > 0.45 else { continue }
                    let rise = simd_dot(s.normal - a.normal, tangent / span)
                    let fall = simd_dot(b.normal - s.normal, tangent / span)
                    guard rise > 0.07, fall > 0.07 else { continue }
                    curvature = max(curvature, min(rise, fall))
                }
                if curvature > 0 { scored.append((curvature, i)) }
            }
        }
        scored.sort { $0.weight == $1.weight ? $0.i < $1.i : $0.weight > $1.weight }
        var seeds: [SIMD3<Float>] = []
        for s in scored {
            if let point = normals[s.i]?.position,
               seeds.allSatisfy({ simd_distance_squared($0, point) > 0.11 * 0.11 }) {
                seeds.append(point)
                if seeds.count >= limit { break }
            }
        }
        return Observation(samples: samples, seeds: seeds)
    }

    private static func fits(observations: [Observation], seedLimit: Int) -> [BeamPipeFitter.Fit] {
        guard let active = observations.last else { return [] }
        var fits: [BeamPipeFitter.Fit] = []
        // Only observations near the chosen seed contribute to the bounded fit.
        for seed in active.seeds.prefix(seedLimit) {
            if fits.contains(where: { contains(surface: seed, on: $0) }) { continue }
            var neighborhood = BeamPipeFitter.Neighborhood(near: seed)
            for frame in observations {
                frame.samples.forEach { neighborhood.insert($0) }
            }
            guard let fit = BeamPipeFitter.fit(samples: neighborhood.samples, near: seed) else { continue }
            if !fits.contains(where: { compatible($0, fit) }) { fits.append(fit) }
        }
        return fits
    }

    private static func contains(surface point: SIMD3<Float>, on fit: BeamPipeFitter.Fit) -> Bool {
        let d = simd_normalize(fit.end - fit.start)
        let along = simd_dot(point - fit.start, d)
        guard (-0.02...(fit.length + 0.02)).contains(along) else { return false }
        return abs(simd_distance(point, fit.start + d * along) - fit.outsideDiameter * 0.5) < 0.012
    }

    private static func compatible(_ a: BeamPipeFitter.Fit, _ b: BeamPipeFitter.Fit) -> Bool {
        let d = simd_normalize(a.end - a.start)
        let e = simd_normalize(b.end - b.start)
        guard abs(simd_dot(d, e)) > 0.966 else { return false }
        let p = simd_dot(b.start - a.start, d)
        let q = simd_dot(b.end - a.start, d)
        let overlap = min(a.length, max(p, q)) - max(0, min(p, q))
        guard overlap >= -0.025 else { return false }
        let t = min(a.length, max(0, (p + q) * 0.5))
        let at = a.start + d * t
        let distance = simd_length(simd_cross(at - b.start, e))
        let limit = max(0.016, min(0.042, min(a.outsideDiameter, b.outsideDiameter) * 0.31))
        return distance <= limit
    }
}
