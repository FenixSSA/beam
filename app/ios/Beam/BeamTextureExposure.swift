// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import Foundation
import simd

/// Matches small sets of RGB-D observations in world space. A frame with no reliable
/// overlap keeps its original exposure. Full camera and depth images are never retained.
struct BeamTextureExposure {
    struct Adjustment {
        static let unchanged = Self(stops: 0, redGreen: 0, blueGreen: 0)

        let stops: Float
        let redGreen: Float
        let blueGreen: Float
        var field: BeamTextureGainField? = nil
    }

    private struct Photometry {
        let logLight: Float
        let logChroma: SIMD2<Float>?
    }

    private struct Surface {
        let point: SIMD3<Float>
        let normal: SIMD3<Float>
    }

    private struct Sample {
        let surface: Surface
        let photometry: Photometry
        let cell: Int
    }

    private struct Edge {
        let neighbor: Int
        let difference: SIMD3<Double>
        let weight: SIMD3<Double>
    }

    private struct Reference {
        let frame: Int
        let origin: SIMD4<Float>
        let backward: SIMD4<Float>
        let samples: [Sample]
    }

    private var recent: [Reference] = []
    private var revisits: [Reference] = []
    private var links: [[Edge]] = []
    private var localBalance = BeamLocalTextureBalance()

    mutating func observe(frame: Int, color: BeamCameraPixels, depth: BeamDepthPixels,
                          geometry: BeamLiDARGeometry, filter: BeamDepthFilter, isCancelled: () -> Bool) throws {
        guard depth.width > 4, depth.height > 4 else { return }
        let toCamera = geometry.cameraToWorld.inverse
        let focal = SIMD2(geometry.intrinsics.columns.0.x, -geometry.intrinsics.columns.1.y)
        let center = SIMD2(geometry.intrinsics.columns.2.x, geometry.intrinsics.columns.2.y)
        let imageSize = SIMD2<Float>(geometry.imageSize), depthSize = SIMD2<Float>(geometry.depthSize)
        if links.count <= frame { links.append(contentsOf: repeatElement([], count: frame + 1 - links.count)) }

        let pose = geometry.cameraToWorld.columns
        let older = revisits.compactMap { prior -> (Reference, Float)? in
            let distance = simd_distance(prior.origin, pose.3)
            let facing = simd_dot(prior.backward, pose.2)
            guard distance < 2.5, facing > 0.55 else { return nil }
            return (prior, distance + (1 - facing))
        }.sorted { $0.1 < $1.1 }.prefix(3).map { $0.0 }
        for prior in recent + older {
            if isCancelled() { throw CancellationError() }
            var ratios: [Float] = []
            var matches = BeamLocalTextureBalance.Matches()
            var redGreen: [Float] = [], blueGreen: [Float] = []
            var lower = SIMD2<Float>(repeating: 1), upper = SIMD2<Float>.zero
            for sample in prior.samples {
                let camera = toCamera * SIMD4(sample.surface.point, 1)
                let meters = -camera.z
                guard meters > 0 else { continue }
                let uv = (focal * SIMD2(camera.x, camera.y) / meters + center) / imageSize
                guard uv.x > 0.02, uv.x < 0.98, uv.y > 0.02, uv.y < 0.98 else { continue }
                let pixel = SIMD2<Int>(uv * depthSize)
                guard let match = Self.surface(x: pixel.x, y: pixel.y, depth: depth, geometry: geometry, filter: filter),
                      simd_dot(sample.surface.normal, match.normal) > 0.98,
                      abs(simd_dot(sample.surface.normal, match.point - sample.surface.point)) < 0.012,
                      simd_length_squared(match.point - sample.surface.point) < 0.04 * 0.04,
                      let light = Self.photometry(color, at: uv) else { continue }
                let lightDifference = sample.photometry.logLight - light.logLight
                ratios.append(lightDifference)
                var chromaDifference: SIMD2<Float>?
                if let oldChroma = sample.photometry.logChroma, let newChroma = light.logChroma {
                    let delta = oldChroma - newChroma
                    chromaDifference = delta
                    redGreen.append(delta.x)
                    blueGreen.append(delta.y)
                }
                matches.add(earlierCell: sample.cell, currentUV: uv, light: lightDifference, chroma: chromaDifference)
                lower = simd_min(lower, uv)
                upper = simd_max(upper, uv)
            }
            let extent = upper - lower
            guard ratios.count >= 12, extent.x > 0.12, extent.y > 0.12 else { continue }
            localBalance.connect(matches, current: frame, earlier: prior.frame)
            let difference = Self.median(ratios)
            let deviation = Self.median(ratios.map { abs($0 - difference) })
            // Reject inconsistent surfaces, moving objects, and extreme exposure changes.
            guard deviation < 0.24, abs(difference) <= 3 else { continue }
            let exposureWeight = Double(min(75, ratios.count)) / (0.07 + Double(deviation) * log(2.0))
            let colorR = Self.chromaLink(redGreen)
            let colorB = Self.chromaLink(blueGreen)
            let delta = SIMD3(Double(difference), colorR.difference, colorB.difference)
            let weight = SIMD3(exposureWeight, colorR.weight, colorB.weight)
            links[frame].append(Edge(neighbor: prior.frame, difference: delta, weight: weight))
            links[prior.frame].append(Edge(neighbor: frame, difference: -delta, weight: weight))
        }

        let step = max(2, (max(depth.width, depth.height) + 47) / 48)
        var samples: [Sample] = []
        for y in stride(from: step / 2, to: depth.height - 2, by: step) {
            if isCancelled() { throw CancellationError() }
            for x in stride(from: step / 2, to: depth.width - 2, by: step) {
                let uv = geometry.imageUV(x: x, y: y)
                guard let surface = Self.surface(x: x, y: y, depth: depth, geometry: geometry, filter: filter),
                      let light = Self.photometry(color, at: uv) else { continue }
                samples.append(Sample(surface: surface, photometry: light, cell: BeamLocalTextureBalance.cell(at: uv)))
            }
        }
        if recent.count == 5 {
            let previous = recent.removeFirst()
            if !previous.samples.isEmpty, revisits.allSatisfy({
                simd_distance($0.origin, previous.origin) >= 0.30 || simd_dot($0.backward, previous.backward) <= 0.92
            }) {
                if revisits.count == 24 { revisits.removeFirst() }
                revisits.append(previous)
            }
        }
        recent.append(Reference(frame: frame, origin: pose.3, backward: pose.2, samples: samples))
    }

    private static func surface(x: Int, y: Int, depth: BeamDepthPixels,
                                geometry: BeamLiDARGeometry, filter: BeamDepthFilter) -> Surface? {
        guard x >= 0, x + 2 < depth.width, y >= 0, y + 2 < depth.height else { return nil }
        func point(_ x: Int, _ y: Int) -> SIMD3<Float>? {
            let value = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
            let confidence = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
            guard confidence.map({ $0 >= 2 }) ?? true, filter.accepts(value, confidence: confidence) else { return nil }
            return geometry.worldPoint(x: x, y: y, depth: value)
        }
        guard let p = point(x, y), let right = point(x + 2, y), let down = point(x, y + 2) else { return nil }
        let dx = right - p, dy = down - p
        guard simd_length_squared(dx) < 0.075 * 0.075, simd_length_squared(dy) < 0.075 * 0.075 else { return nil }
        let cross = simd_cross(dx, dy)
        let norm = simd_length(cross)
        guard norm.isFinite, norm > 1e-8 else { return nil }
        return Surface(point: p, normal: cross / norm)
    }

    private static func photometry(_ color: BeamCameraPixels, at uv: SIMD2<Float>) -> Photometry? {
        let rgb = color.color(uv: uv)
        guard rgb.min() >= 0.085, rgb.max() <= 0.935 else { return nil }
        // Estimate light from the same midtones as before. Low-saturation samples also
        // provide color balance without letting saturated paint dominate the estimate.
        func linear(_ value: Float) -> Float { pow((value + 0.055) / 1.055, 2.4) }
        let r = linear(rgb.x), g = linear(rgb.y), b = linear(rgb.z)
        let light = log2(0.2126 * r + 0.7152 * g + 0.0722 * b)
        let chroma = rgb.max() - rgb.min() <= 0.22 && rgb.min() > 0.20
            ? SIMD2(log2(r / g), log2(b / g)) : nil
        return Photometry(logLight: light, logChroma: chroma)
    }

    private static func chromaLink(_ ratios: [Float]) -> (difference: Double, weight: Double) {
        guard ratios.count >= 16 else { return (0, 0) }
        let difference = median(ratios)
        let deviation = median(ratios.map { abs($0 - difference) })
        guard abs(difference) <= 1.8, deviation <= 0.24 else { return (0, 0) }
        return (Double(difference), Double(min(75, ratios.count)) / (0.12 + Double(deviation)))
    }

    static func median(_ values: [Float]) -> Float {
        let ordered = values.sorted(), middle = ordered.count / 2
        return (ordered[middle] + ordered[(ordered.count - 1) / 2]) * 0.5
    }

    /// Weighted least squares in exposure stops. A weak prior to the original
    /// exposure anchors each disconnected group and limits drift on long routes.
    func adjustments(isCancelled: () -> Bool) throws -> [Adjustment] {
        let exposure = try solve(component: 0, limit: 1.35, isCancelled: isCancelled)
        let redGreen = try solve(component: 1, limit: 0.70, isCancelled: isCancelled)
        let blueGreen = try solve(component: 2, limit: 0.70, isCancelled: isCancelled)
        let global = exposure.indices.map { SIMD3(exposure[$0], redGreen[$0], blueGreen[$0]) }
        let fields = try localBalance.solve(global: global, isCancelled: isCancelled)
        return exposure.indices.map {
            Adjustment(stops: exposure[$0], redGreen: redGreen[$0], blueGreen: blueGreen[$0], field: fields[$0])
        }
    }

    private func solve(component: Int, limit: Double, isCancelled: () -> Bool) throws -> [Float] {
        let diagonal = links.map { $0.reduce(8.0) { $0 + $1.weight[component] } }
        var residual = links.map { $0.reduce(0.0) { $0 + $1.weight[component] * $1.difference[component] } }
        var solution = Array(repeating: 0.0, count: links.count)
        var direction = zip(residual, diagonal).map { $0 / $1 }
        var energy = zip(residual, direction).reduce(0.0) { $0 + $1.0 * $1.1 }
        let tolerance = max(1e-14, energy * 1e-10)
        var product = solution
        for _ in 0..<160 {
            if isCancelled() { throw CancellationError() }
            if energy <= tolerance { break }
            var curvature = 0.0
            for i in links.indices {
                let adjacent = links[i].reduce(0.0) { $0 + $1.weight[component] * direction[$1.neighbor] }
                product[i] = diagonal[i] * direction[i] - adjacent
                curvature += direction[i] * product[i]
            }
            guard curvature > 0 else { break }
            let step = energy / curvature
            var nextEnergy = 0.0
            for i in links.indices {
                solution[i] += step * direction[i]
                residual[i] -= step * product[i]
                nextEnergy += residual[i] * residual[i] / diagonal[i]
            }
            let beta = nextEnergy / energy
            for i in links.indices { direction[i] = residual[i] / diagonal[i] + beta * direction[i] }
            energy = nextEnergy
        }
        return solution.map { Float(max(-limit, min(limit, $0))) }
    }

    static func adjustedImage(_ image: CIImage, adjustment: Adjustment, support: CIImage? = nil) -> CIImage {
        let balanced = globallyAdjustedImage(image, adjustment: adjustment)
        return adjustment.field?.applying(to: balanced, support: support) ?? balanced
    }

    private static func globallyAdjustedImage(_ image: CIImage, adjustment: Adjustment) -> CIImage {
        let stops = abs(adjustment.stops) < 0.01 ? 0 : adjustment.stops
        let hasChroma = max(abs(adjustment.redGreen), abs(adjustment.blueGreen)) >= 0.01
        if !hasChroma {
            guard stops != 0 else { return image }
            if stops < 0 { return image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops]) }
        }

        // Work per pixel in linear light. Normalize the chromatic gain to preserve
        // luminance, and taper it out in deep shadows and near clipping.
        let gain = exp2(stops), knee = 0.5 / gain
        let slope = gain * (1 - knee) / 0.5
        let colorGain = SIMD3(exp2(adjustment.redGreen), 1, exp2(adjustment.blueGreen))
        let luminanceWeights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let side = 16
        var values = [SIMD4<Float>]()
        values.reserveCapacity(side * side * side)
        for b in 0..<side {
            for g in 0..<side {
                for r in 0..<side {
                    let rgb = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(side - 1)
                    var balanced = rgb
                    if hasChroma {
                        let luminosity = simd_dot(rgb, luminanceWeights)
                        let strength = min(1, max(0, (rgb.max() - 0.035) / 0.09))
                            * min(1, max(0, (0.94 - rgb.max()) / 0.24))
                        let corrected = rgb * (SIMD3<Float>(repeating: 1) + strength * (colorGain - 1))
                        if luminosity > 0 {
                            balanced = corrected * (luminosity / simd_dot(corrected, luminanceWeights))
                        }
                    }
                    let peak = rgb.max()
                    var scale = gain
                    if stops > 0, peak > knee {
                        let t = (peak - knee) / (1 - knee)
                        scale = (0.5 + 0.5 * slope * t / (1 + (slope - 1) * t)) / peak
                    }
                    let balancedPeak = balanced.max()
                    if balancedPeak > 0 { scale = min(scale, 1 / balancedPeak) }
                    values.append(SIMD4(balanced * scale, 1))
                }
            }
        }
        return image.applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": side, "inputCubeData": values.withUnsafeBytes { Data($0) }
        ])
    }
}
