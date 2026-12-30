// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import Foundation
import simd

/// Controlled depth-only experiment. The app's native pipe measurement reads raw frames directly.
/// Feeding the two observation sets to the same fitter here tests what their geometry would support.
@main
enum BeamSlopeCylinderTests {
    private static let width = 256, height = 192
    private static let focal: Float = 179
    private static let directions = [-60, -40, -20, 0, 20, 40, 60]

    static func main() {
        setlinebuf(stdout)
        for noise: Float in [1, 5] {
            for diameter in [57, 89, 108, 168, 273] {
                for distance: Float in [1.5, 3, 4.5] {
                    let radius = Float(diameter) / 2000
                    let label = "diameterMM=\(diameter) distanceM=\(distance) noiseMM=\(noise)"
                    var pooled = Metrics()
                    for (tilt, roll) in [(0, 0), (45, 0), (55, 0), (45, 35)] {
                        let scene = Cylinder(radius: radius, distance: distance, tilt: tilt, roll: roll)
                        let stats = scene.measure(noiseMM: noise)
                        if distance == 1.5 { precondition(!stats.original.isEmpty && stats.extra.isEmpty) }
                        stats.report("\(label) tiltDeg=\(tilt) rollDeg=\(roll)", radius: radius)
                        pooled.merge(stats)
                    }
                    // The same observations, grouped by distance to test sensitivity on mixed views.
                    let control = noise == 1 && distance == 3 && diameter >= 168
                    pooled.report("pooled=1 \(label)", radius: radius, checkFit: control)
                }
            }
        }
        let scene = Cylinder(radius: 0.084, distance: 3, tilt: 45, roll: 0)
        let edge = scene.measure(noiseMM: 1, occluded: true)
        precondition(!edge.extra.isEmpty && edge.hidden > 0 && edge.crossings == 0)
        print("occludedRays=\(edge.hidden) addedAroundOccluder=\(edge.extra.count) mixedPatches=\(edge.crossings)")
    }

    private struct Metrics {
        var original = [Float](), extra = [Float]()
        var samples = [(point: BeamPipeFitter.Sample, added: Bool)]()
        var hidden = 0, crossings = 0

        mutating func merge(_ other: Metrics) {
            original += other.original
            extra += other.extra
            samples += other.samples
        }

        func report(_ label: String, radius: Float, checkFit: Bool = false) {
            let tap = SIMD3<Float>(0, 0, radius)
            var baseline = BeamPipeFitter.Neighborhood(near: tap)
            var trial = BeamPipeFitter.Neighborhood(near: tap)
            for (point, added) in samples {
                if !added { baseline.insert(point) }
                trial.insert(point)
            }
            let before = BeamPipeFitter.fit(samples: baseline.samples, near: tap)?.outsideDiameter
            let after = BeamPipeFitter.fit(samples: trial.samples, near: tap)?.outsideDiameter
            if extra.isEmpty { precondition(before == after) }
            if checkFit {
                guard !extra.isEmpty, let before, let after else {
                    preconditionFailure("Missing paired cylinder estimates for \(label)")
                }
                precondition(max(abs(before - 2 * radius), abs(after - 2 * radius)) < 0.003, label)
            }
            func millimeters(_ estimate: Float?) -> String {
                estimate.map { String(format: "%.4f", $0 * 1000) } ?? "NA"
            }
            print("\(label) base=\(original.count) added=\(extra.count) " +
                  "baseRadialP95MM=\(millimeters(original.p95)) addedRadialP95MM=\(millimeters(extra.p95)) " +
                  "baseFitMM=\(millimeters(before)) trialFitMM=\(millimeters(after))")
        }
    }

    /// 1.2 m barrel along world Y. Tilt is measured from a broadside view, roll rotates the sensor grid.
    private struct Cylinder {
        let radius: Float
        let distance: Float
        let tilt: Int
        let roll: Int

        func measure(noiseMM: Float, occluded: Bool = false) -> Metrics {
            var result = Metrics()
            for (index, angle) in directions.enumerated() {
                let geometry = camera(angle)
                let origin = geometry.cameraToWorld.columns.3.xyz
                let inverse = geometry.cameraToWorld.inverse
                var depths = [Float](repeating: 0, count: width * height)
                var random = UInt32(index + 1)
                for y in 0..<height {
                    for x in 0..<width {
                        let ray = geometry.worldPoint(x: x, y: y, depth: 1)! - origin
                        let hit = intersection(origin, ray)
                        // A fronto-parallel strip sharply occludes the middle of the barrel.
                        if occluded && (92..<100).contains(y) {
                            if hit != nil { result.hidden += 1 }
                            depths[y * width + x] = 1.5
                        } else if let z = hit {
                            // Repeatable uniform perturbation, followed by 1 mm quantization.
                            random = random &* 1664525 &+ 1013904223
                            let noise = 2 * Float(random) / Float(UInt32.max) - 1
                            depths[y * width + x] = (z * 1000 + noiseMM * noise).rounded() / 1000
                        }
                    }
                }
                let (points, count) = observations(depths, geometry, origin)
                var visited = Set<Int>()
                for (ordinal, observation) in points.enumerated() {
                    let point = observation.point.position
                    let local = inverse * point
                    let x = Int(Float(width / 2) - local.x * focal / local.z)
                    let y = Int(Float(height / 2) + local.y * focal / local.z)
                    let pixel = y * width + x
                    precondition(visited.insert(pixel).inserted && abs(depths[pixel] + local.z) < 0.00001)
                    let isExtra = ordinal >= count
                    if occluded {
                        if isExtra && (90..<102).contains(y) { result.crossings += 1 }
                        if (92..<100).contains(y) { continue }
                    }
                    let error = abs(hypot(point.x, point.z) - radius)
                    let bound = (noiseMM + 0.5) * simd_length((origin - point.xyz) / local.z) / 1000
                    precondition(error <= bound + 1e-5, "Radial error exceeds the injected perturbation and quantization")
                    if isExtra { result.extra.append(error) } else { result.original.append(error) }
                    guard let normal = normal(x, y, depths, geometry) else { continue }
                    let sample = BeamPipeFitter.Sample(position: point.xyz, normal: normal)
                    result.samples.append((sample, isExtra))
                }
            }
            return result
        }

        private func camera(_ azimuth: Int) -> BeamLiDARGeometry {
            let a = Float(azimuth) * .pi / 180, t = Float(tilt) * .pi / 180, r = Float(roll) * .pi / 180
            let back = SIMD3(sin(a) * cos(t), sin(t), cos(a) * cos(t))
            let right = SIMD3(cos(a), 0, -sin(a))
            let up = simd_cross(back, right)
            let pose = simd_float4x4(columns: (
                SIMD4(cos(r) * right + sin(r) * up, 0), SIMD4(cos(r) * up - sin(r) * right, 0),
                SIMD4(back, 0), SIMD4(distance * back, 1)
            ))
            let lens = simd_float3x3(columns: ([focal, 0, 0], [0, focal, 0], [Float(width / 2), Float(height / 2), 1]))
            return BeamLiDARGeometry(intrinsics: lens, imageSize: [width, height], depthSize: [width, height], cameraToWorld: pose)
        }

        // Ray depth is optical Z. Solve in double precision to avoid cancellation on thin distant pipes.
        private func intersection(_ origin: SIMD3<Float>, _ ray: SIMD3<Float>) -> Float? {
            let o = SIMD2(Double(origin.x), Double(origin.z)), d = SIMD2(Double(ray.x), Double(ray.z))
            let a = simd_dot(d, d), b = simd_dot(o, d)
            let discriminant = b * b - a * (simd_dot(o, o) - Double(radius) * Double(radius))
            guard discriminant >= 0 && a > 0 else { return nil }
            let z = Float((-b - sqrt(discriminant)) / a)
            return z > 0 && abs(origin.y + z * ray.y) < 0.6 ? z : nil
        }

        // Central differences and discontinuity cutoff used by BeamNativePipeSample, without oracle normals.
        private func normal(_ x: Int, _ y: Int, _ depths: [Float], _ geometry: BeamLiDARGeometry) -> SIMD3<Float>? {
            guard x > 0 && x + 1 < width && y > 0 && y + 1 < height else { return nil }
            let z = depths[y * width + x]
            func sample(_ x: Int, _ y: Int) -> SIMD3<Float>? {
                let depth = depths[y * width + x]
                guard abs(depth - z) <= max(0.018, z * 0.012) else { return nil }
                return geometry.worldPoint(x: x, y: y, depth: depth)
            }
            guard let l = sample(x - 1, y), let r = sample(x + 1, y),
                  let t = sample(x, y - 1), let b = sample(x, y + 1) else { return nil }
            let cross = simd_cross(r - l, t - b)
            return simd_length(cross) > 0.000001 ? simd_normalize(cross) : nil
        }
    }

    private static func observations(_ depths: [Float], _ geometry: BeamLiDARGeometry,
                                     _ origin: SIMD3<Float>) -> ([BeamPointObservation], Int) {
        depths.withUnsafeBytes { raw in
            [UInt8](repeating: 2, count: width * height).withUnsafeBytes { high in
                let samples = BeamPixelPlane(address: raw.baseAddress!, rowBytes: width * 4, widthBytes: width * 4, height: height)
                let flags = BeamPixelPlane(address: high.baseAddress!, rowBytes: width, widthBytes: width, height: height)
                let depth = BeamDepthPixels(samples: samples, confidence: flags)
                // Constant color. Only the geometry is evaluated.
                let color = BeamCameraPixels(luma: flags, chroma: flags, width: width, height: height, format: 0)
                var points = depth.makeWeightedMapAndPreviewPointClouds(geometry: geometry, color: color,
                                                                        filter: .init(confidence: 2), includePreview: false).observations
                let count = points.count
                BeamSlopeExperiment.appendCandidates(to: &points, depth: depth, color: color, geometry: geometry, camera: origin)
                return (points, count)
            }
        }
    }
}

private extension Array where Element == Float {
    var p95: Float? { isEmpty ? nil : sorted()[Int(ceil(0.95 * Double(count))) - 1] }
}

private extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
#endif
