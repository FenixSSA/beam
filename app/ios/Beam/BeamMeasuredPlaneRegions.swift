// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Connected areas measured by one depth image, in the exporter's sampled grid.
struct BeamMeasuredPlaneRegions {
    struct Region {
        let normal: SIMD3<Float>
        let center: SIMD3<Float>
        let support: [SIMD3<Float>]
    }

    let regions: [Region]
    private let columns: Int
    private let rows: Int
    private let labels: [Int32]

    func region(atX x: Int, y: Int) -> Int? {
        guard x >= 0, x < columns, y >= 0, y < rows else { return nil }
        let label = labels[y * columns + x]
        return label < 0 ? nil : Int(label)
    }

    init(depth: BeamDepthPixels, geometry: BeamLiDARGeometry, step: Int, filter: BeamDepthFilter,
         isCancelled: () -> Bool) throws {
        let columns = (depth.width + step - 1) / step
        let rows = (depth.height + step - 1) / step
        self.columns = columns
        self.rows = rows
        guard columns >= 7, rows >= 7 else {
            labels = Array(repeating: -1, count: columns * rows)
            regions = []
            return
        }

        let translation = geometry.cameraToWorld.columns.3
        let camera = SIMD3(translation.x, translation.y, translation.z)
        var points = [SIMD3<Float>](repeating: SIMD3(repeating: .nan), count: columns * rows)
        for y in 0..<rows {
            if isCancelled() { throw CancellationError() }
            let sourceY = y * step
            let depthRow = depth.samples.row(sourceY)
            let confidenceRow = depth.confidence?.row(sourceY)
            for x in 0..<columns {
                let sourceX = x * step
                let meters = depthRow.loadUnaligned(fromByteOffset: sourceX * MemoryLayout<Float>.stride, as: Float.self)
                guard filter.accepts(meters, confidence: confidenceRow?.load(fromByteOffset: sourceX, as: UInt8.self)),
                      let point = geometry.worldPoint(x: sourceX, y: sourceY, depth: meters),
                      simd_length_squared(point) < 100_000 * 100_000 else { continue }
                points[y * columns + x] = point - camera
            }
        }

        var search = Search(points: points, columns: columns, rows: rows)
        let seeds = try search.seeds(isCancelled: isCancelled)
        var regions: [Region] = []
        for seed in seeds {
            if isCancelled() { throw CancellationError() }
            guard search.labels[seed.index] == -1, !search.rejectedSeed[seed.index] else { continue }
            if let region = try search.measure(seed, camera: camera, label: Int32(regions.count), isCancelled: isCancelled) {
                regions.append(region)
            }
        }
        labels = search.labels
        self.regions = regions
    }

    private struct Plane {
        let center: SIMD3<Float>
        let normal: SIMD3<Float>
        let roughness: Float
        let tangentDeviation: Float

        func residual(_ p: SIMD3<Float>) -> Float {
            simd_dot(normal, p - center)
        }

        var facesCamera: Bool { -simd_dot(normal, center) >= 0.35 * simd_length(center) }

        var isWallOrHorizontal: Bool {
            abs(normal.y) <= 0.26 || abs(normal.y) >= 0.965
        }

        var tangent: SIMD3<Float> {
            let up: SIMD3<Float> = abs(normal.y) < 0.8 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
            return simd_normalize(simd_cross(up, normal))
        }
    }

    private struct Moments {
        var count = 0
        var sum = SIMD3<Double>.zero
        var squares = SIMD3<Double>.zero
        var products = SIMD3<Double>.zero

        mutating func add(_ p: SIMD3<Float>) {
            let q = SIMD3<Double>(p)
            count += 1
            sum += q
            squares += q * q
            products += SIMD3(q.x * q.y, q.x * q.z, q.y * q.z)
        }

        func plane() -> Plane? {
            let n = Double(count)
            let mean = sum / n
            let diagonal = squares / n - mean * mean
            let cross = products / n - SIMD3(mean.x * mean.y, mean.x * mean.z, mean.y * mean.z)
            let x = SIMD3(diagonal.x, cross.x, cross.y)
            let y = SIMD3(cross.x, diagonal.y, cross.z)
            let z = SIMD3(cross.y, cross.z, diagonal.z)
            // For a thin planar covariance, the largest cofactor gives a stable
            // normal without dividing by the smallest (near-zero) variance.
            let a = simd_cross(y, z), b = simd_cross(z, x), c = simd_cross(x, y)
            var normal = a.x >= b.y && a.x >= c.z ? a : (b.y >= c.z ? b : c)
            let length = simd_length(normal)
            guard length > 1e-12 else { return nil }
            normal /= length
            if simd_dot(normal, mean) > 0 { normal = -normal }
            let covariance = simd_double3x3(columns: (x, y, z))
            let roughness = sqrt(max(0, simd_dot(normal, covariance * normal)))
            let up: SIMD3<Double> = abs(normal.y) < 0.8 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
            let u = simd_normalize(simd_cross(up, normal))
            let v = simd_cross(normal, u)
            let uu = simd_dot(u, covariance * u), vv = simd_dot(v, covariance * v)
            let uv = simd_dot(u, covariance * v)
            let minor = (uu + vv - hypot(uu - vv, 2 * uv)) * 0.5
            return Plane(center: SIMD3<Float>(mean), normal: SIMD3<Float>(normal),
                         roughness: Float(roughness), tangentDeviation: Float(sqrt(max(0, minor))))
        }
    }

    private struct Seed {
        let index: Int
        let plane: Plane
    }

    private struct Search {
        // Keep the membership band narrower than a 9 mm discontinuity. The
        // second limit also rejects neighboring samples straddling a step.
        private static let memberTolerance: Float = 0.0042
        private static let edgeTolerance: Float = 0.005
        private static let seedRadius = 3

        let points: [SIMD3<Float>]
        let columns: Int
        let rows: Int
        var labels: [Int32]
        var rejectedSeed: [Bool]
        private var visited: [Int32]
        private var generation: Int32 = 0
        private var queue: [Int] = []

        init(points: [SIMD3<Float>], columns: Int, rows: Int) {
            self.points = points
            self.columns = columns
            self.rows = rows
            labels = Array(repeating: -1, count: points.count)
            visited = Array(repeating: 0, count: points.count)
            rejectedSeed = Array(repeating: false, count: points.count)
        }

        func seeds(isCancelled: () -> Bool) throws -> [Seed] {
            let r = Self.seedRadius
            var result: [Seed] = []
            for y in stride(from: r, to: rows - r, by: 3) {
                if isCancelled() { throw CancellationError() }
                for x in stride(from: r, to: columns - r, by: 3) {
                    let index = y * columns + x
                    guard points[index].x.isFinite else { continue }
                    var moments = Moments()
                    for row in (y - r)...(y + r) {
                        for col in (x - r)...(x + r) {
                            let p = points[row * columns + col]
                            if p.x.isFinite { moments.add(p) }
                        }
                    }
                    guard moments.count >= 37, let plane = moments.plane(), plane.facesCamera,
                          plane.isWallOrHorizontal, plane.roughness <= 0.0022, plane.tangentDeviation >= 0.004,
                          abs(plane.residual(points[index])) <= Self.memberTolerance else { continue }
                    result.append(Seed(index: index, plane: plane))
                }
            }
            return result.sorted {
                $0.plane.roughness == $1.plane.roughness ? $0.index < $1.index
                    : $0.plane.roughness < $1.plane.roughness
            }
        }

        mutating func measure(_ seed: Seed, camera: SIMD3<Float>, label: Int32,
                              isCancelled: () -> Bool) throws -> Region? {
            var plane = seed.plane
            var origin = seed.index
            for pass in 0..<3 {
                let measured = try grow(from: origin, on: plane, isCancelled: isCancelled)
                guard queue.count >= 36, let fitted = measured.plane(), fitted.facesCamera, fitted.isWallOrHorizontal,
                      fitted.roughness <= 0.0028, simd_dot(fitted.normal, plane.normal) >= 0.99 else {
                    for index in queue { rejectedSeed[index] = true }
                    return nil
                }
                if pass == 2 {
                    guard fitted.tangentDeviation >= 0.035,
                          plane.tangentDeviation >= 0.03 else {
                        for index in queue { rejectedSeed[index] = true }
                        return nil
                    }
                    // Keep the last plane used to classify the connected points.
                    let support = support(on: plane, camera: camera)
                    guard support.count >= 10 else { return nil }
                    for index in queue { labels[index] = label }
                    return Region(normal: plane.normal, center: plane.center + camera, support: support)
                }
                if abs(fitted.residual(points[origin])) > Self.memberTolerance,
                   let nearest = queue.min(by: { abs(fitted.residual(points[$0])) < abs(fitted.residual(points[$1])) }) {
                    origin = nearest
                }
                plane = fitted
            }
            return nil
        }

        private mutating func grow(from origin: Int, on plane: Plane, isCancelled: () -> Bool) throws -> Moments {
            generation += 1
            queue.removeAll(keepingCapacity: true)
            queue.append(origin)
            visited[origin] = generation
            var position = 0
            var moments = Moments()

            while position < queue.count {
                if position.isMultiple(of: 1024), isCancelled() { throw CancellationError() }
                let index = queue[position]
                position += 1
                let point = points[index]
                let residual = plane.residual(point)
                let x = index % columns
                moments.add(point)

                func addNeighbor(_ next: Int) {
                    guard labels[next] == -1, visited[next] != generation else { return }
                    let nextPoint = points[next]
                    let nextResidual = plane.residual(nextPoint)
                    guard abs(nextResidual) <= Self.memberTolerance,
                          abs(nextResidual - residual) <= Self.edgeTolerance,
                          -simd_dot(plane.normal, nextPoint) >= 0.35 * simd_length(nextPoint) else { return }
                    visited[next] = generation
                    queue.append(next)
                }

                if x > 0 { addNeighbor(index - 1) }
                if x + 1 < columns { addNeighbor(index + 1) }
                if index >= columns { addNeighbor(index - columns) }
                if index + columns < points.count { addNeighbor(index + columns) }
            }
            return moments
        }

        private func support(on plane: Plane, camera: SIMD3<Float>) -> [SIMD3<Float>] {
            var lowX = columns, highX = 0, lowY = rows, highY = 0
            for index in queue {
                let x = index % columns, y = index / columns
                lowX = min(lowX, x)
                highX = max(highX, x)
                lowY = min(lowY, y)
                highY = max(highY, y)
            }
            guard highX - lowX >= 4, highY - lowY >= 4 else { return [] }

            let bins = 12
            let width = highX - lowX + 1, height = highY - lowY + 1
            var samples = [(index: Int, error: Float)](repeating: (-1, .infinity), count: bins * bins)
            let u = plane.tangent, v = simd_cross(plane.normal, u)
            var minima = SIMD4<Float>(repeating: .infinity)
            var extrema = [Int](repeating: -1, count: 4)
            for index in queue {
                let x = (Float(index % columns - lowX) + 0.5) * Float(bins) / Float(width)
                let y = (Float(index / columns - lowY) + 0.5) * Float(bins) / Float(height)
                let bin = Int(y) * bins + Int(x)
                let offset = SIMD2(x - floor(x) - 0.5, y - floor(y) - 0.5)
                let error = simd_length_squared(offset)
                if error < samples[bin].error { samples[bin] = (index, error) }

                let projected = SIMD2(simd_dot(u, points[index]), simd_dot(v, points[index]))
                let projections = SIMD4(projected.x, -projected.x, projected.y, -projected.y)
                for i in 0..<4 where projections[i] < minima[i] {
                    minima[i] = projections[i]
                    extrema[i] = index
                }
            }

            var indices = samples.compactMap { $0.index >= 0 ? $0.index : nil }
            for edge in extrema where !indices.contains(edge) { indices.append(edge) }
            return indices.map { points[$0] + camera }
        }
    }
}
