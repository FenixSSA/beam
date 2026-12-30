// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Depth evidence for removing floating parts of the finished mesh. The sample
/// file is memory-mapped so the heap cost does not grow with the scan duration.
struct BeamSurfaceVisibility {
    /// A one-pixel ridge has a measured tangent but no reliable surface normal.
    fileprivate enum EdgeShape {
        case surface(SIMD3<Float>)
        case ridge(SIMD3<Float>)

        func agrees(with other: EdgeShape) -> Bool {
            switch (self, other) {
            case let (.surface(a), .surface(b)), let (.ridge(a), .ridge(b)):
                return abs(simd_dot(a, b)) >= 0.94
            default: return false
            }
        }
    }

    fileprivate struct View {
        let origin: SIMD3<Float>
        let capturedAt: TimeInterval
        let back: SIMD3<Float>
        let toCamera: simd_float4x4
        let focal: SIMD2<Float>
        let principal: SIMD2<Float>
        let width: Int
        let height: Int
        let offset: Int

        init(_ geometry: BeamLiDARGeometry, capturedAt: TimeInterval, offset: Int) {
            let pose = geometry.cameraToWorld.columns
            origin = SIMD3(pose.3.x, pose.3.y, pose.3.z)
            self.capturedAt = capturedAt
            back = SIMD3(pose.2.x, pose.2.y, pose.2.z)
            toCamera = geometry.cameraToWorld.inverse
            let k = geometry.intrinsics.columns
            let scale = SIMD2<Float>(geometry.depthSize) / SIMD2<Float>(geometry.imageSize)
            focal = SIMD2(k.0.x, -k.1.y) * scale
            principal = SIMD2(k.2.x, k.2.y) * scale
            width = geometry.depthSize.x
            height = geometry.depthSize.y
            self.offset = offset
        }

        func sampleIndex(_ cameraPoint: SIMD4<Float>, depth: Float) -> Int? {
            let pixel = focal * SIMD2(cameraPoint.x, cameraPoint.y) / depth + principal
            guard pixel.x >= 1, pixel.y >= 1,
                  pixel.x < Float(width - 1), pixel.y < Float(height - 1) else { return nil }
            return offset + Int(pixel.y) * width + Int(pixel.x)
        }

        /// Estimate only from the source layer. Never use a deeper return as one side
        /// of the derivative, or densify the background behind a foreground edge.
        func edgeShape(x: Int, y: Int, center: Float, read: (Int, Int) -> Float) -> EdgeShape? {
            let left = read(x - 1, y), right = read(x + 1, y)
            let top = read(x, y - 1), bottom = read(x, y + 1)
            let tolerance = max(0.018, 0.017 * center)
            let nearest = min(left, right, top, bottom)
            guard nearest == 0 || max(left, right, top, bottom) > center + tolerance else { return nil }
            for value in [left, right, top, bottom] where value > 0 && value < center - tolerance { return nil }
            let ray = (SIMD2(Float(x), Float(y)) + 0.5 - principal) / focal
            func neighbor(_ distance: Float, _ offset: SIMD2<Float>) -> SIMD3<Float>? {
                guard abs(distance - center) <= tolerance else { return nil }
                return SIMD3(ray + offset / focal, -1) * distance
            }
            let point = SIMD3(ray, -1) * center
            let l = neighbor(left, [-1, 0]), r = neighbor(right, [1, 0])
            let t = neighbor(top, [0, -1]), b = neighbor(bottom, [0, 1])
            let horizontal = (r ?? point) - (l ?? point)
            let vertical = (b ?? point) - (t ?? point)
            let ridge = (l == nil && r == nil) || (t == nil && b == nil)
            let direction: SIMD3<Float>
            if !ridge { direction = simd_cross(horizontal, vertical) }
            else if l != nil && r != nil { direction = horizontal }
            else if t != nil && b != nil { direction = vertical }
            else { return nil }
            let world = toCamera.transpose * SIMD4(direction, 0)
            let unit = simd_normalize(SIMD3(world.x, world.y, world.z))
            guard unit.x.isFinite, unit.y.isFinite, unit.z.isFinite else { return nil }
            return ridge ? .ridge(unit) : .surface(unit)
        }
    }

    private static func readPatches(_ depth: BeamDepthPixels, filter: BeamDepthFilter,
                                    includeMixedClearance: Bool = false,
                                    isCancelled: () -> Bool) throws -> [SIMD2<Float>]? {
        guard let confidence = depth.confidence, depth.width >= 3, depth.height >= 3 else { return nil }
        let width = depth.width, height = depth.height
        var measured = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            if isCancelled() { throw CancellationError() }
            let row = depth.samples.row(y)
            let levels = confidence.row(y)
            for x in 0..<width {
                let value = row.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                let level = levels.load(fromByteOffset: x, as: UInt8.self)
                if level >= 2, (0.30...4).contains(value), filter.accepts(value, confidence: level) {
                    measured[y * width + x] = value
                }
            }
        }
        // x is the measured depth. y is the nearest depth in a complete 3×3 patch.
        // For model generation, a negative y marks a patch with a depth step.
        var samples = [SIMD2<Float>](repeating: .zero, count: measured.count)
        for y in 1..<(height - 1) {
            if isCancelled() { throw CancellationError() }
            for x in 1..<(width - 1) {
                let index = y * width + x
                let center = measured[index]
                guard center > 0 else { continue }
                var low = center, high = center
                for row in -1...1 {
                    let i = index + row * width
                    low = min(low, measured[i - 1], measured[i], measured[i + 1])
                    high = max(high, measured[i - 1], measured[i], measured[i + 1])
                }
                let coherent = high - low < max(0.026, 0.022 * center)
                samples[index] = SIMD2(center, coherent ? low : (includeMixedClearance ? -low : 0))
            }
        }
        return samples
    }

    private static func readArchivePatches(_ depth: BeamDepthPixels, filter: BeamDepthFilter,
                                           isCancelled: () -> Bool) throws -> [SIMD2<Float>]? {
        guard let confidence = depth.confidence, depth.width >= 3, depth.height >= 3 else { return nil }
        let width = depth.width, height = depth.height
        var measured = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            if isCancelled() { throw CancellationError() }
            let row = depth.samples.row(y), levels = confidence.row(y)
            for x in 0..<width {
                let value = row.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                let level = levels.load(fromByteOffset: x, as: UInt8.self)
                guard level >= 1, (0.30...4).contains(value), filter.accepts(value, confidence: level) else { continue }
                measured[y * width + x] = level >= 2 ? value : -value
            }
        }

        var samples = [SIMD2<Float>](repeating: .zero, count: measured.count)
        for y in 1..<(height - 1) {
            if isCancelled() { throw CancellationError() }
            for x in 1..<(width - 1) {
                let index = y * width + x
                let signedCenter = measured[index]
                let center = abs(signedCenter)
                guard center > 0 else { continue }
                let tolerance = max(0.018, 0.017 * center)
                var matching = 0
                var nearest = signedCenter, farthest = signedCenter
                for row in -1...1 {
                    for column in -1...1 {
                        let value = measured[index + row * width + column]
                        if value != 0, abs(abs(value) - center) <= tolerance { matching += 1 }
                        nearest = min(nearest, value)
                        farthest = max(farthest, value)
                    }
                }
                // A coherent medium+ patch can confirm depth. An isolated high reading may
                // protect an existing edge but cannot promote a low-confidence point.
                let support = matching >= 5 ? center : (signedCenter > 0 ? -center : 0)
                let freeTolerance = max(0.026, 0.022 * center)
                var free = nearest > 0 && farthest - nearest < freeTolerance
                    && x >= 2 && x < width - 2 && y >= 2 && y < height - 2
                if free {
                    // A two-pixel margin keeps a narrow foreground return near the ray
                    // from being mistaken for background at a depth edge.
                    for row in -2...2 {
                        for column in -2...2 where abs(row) == 2 || abs(column) == 2 {
                            let value = measured[index + row * width + column]
                            nearest = min(nearest, value)
                            farthest = max(farthest, value)
                        }
                    }
                    free = nearest > 0 && farthest - nearest < freeTolerance
                }
                samples[index] = SIMD2(support, free ? nearest : 0)
            }
        }
        return samples
    }

    struct LiveView {
        enum Reading { case supportsSurface, freeSpace, unknown }

        private struct SurfacePatch {
            let center: SIMD3<Float>
            let normal: SIMD3<Float>
        }

        private let geometry: BeamLiDARGeometry
        private let view: View
        private let samples: [SIMD2<Float>]
        var origin: SIMD3<Float> { view.origin }

        static func isDistinct(_ geometry: BeamLiDARGeometry, from previous: LiveView?) -> Bool {
            guard let previous else { return true }
            let pose = geometry.cameraToWorld.columns
            let position = SIMD3(pose.3.x, pose.3.y, pose.3.z)
            let back = SIMD3(pose.2.x, pose.2.y, pose.2.z)
            return simd_distance_squared(position, previous.origin) >= 0.07 * 0.07
                || simd_dot(back, previous.view.back) < 0.966
        }

        init?(_ geometry: BeamLiDARGeometry, depth: BeamDepthPixels, filter: BeamDepthFilter) {
            guard let samples = try? BeamSurfaceVisibility.readPatches(depth, filter: filter, isCancelled: { false })
                else { return nil }
            self.init(geometry, samples: samples)
        }

        private init(_ geometry: BeamLiDARGeometry, samples: [SIMD2<Float>]) {
            self.geometry = geometry
            view = View(geometry, capturedAt: 0, offset: 0)
            self.samples = samples
        }

        func reading(at point: SIMD3<Float>) -> Reading {
            let p = view.toCamera * SIMD4(point, 1)
            let z = -p.z
            guard (0.30...4).contains(z), let i = view.sampleIndex(p, depth: z) else { return .unknown }
            let sample = samples[i]
            if sample.x > 0, abs(sample.x - z) <= max(0.024, 0.018 * z) { return .supportsSurface }
            if sample.y - z > max(0.06, 0.03 * z) { return .freeSpace }
            return .unknown
        }

        /// Checks a proposed pose without changing the map. Occluded and missing measurements cast no vote.
        func agreesWithRecordedCoverage(_ blocks: [BeamSpatialPointMap.Block],
                                        requiresIndependentGeometry: Bool = true) -> Bool {
            let columns = 24, rows = 18
            var matched = [Bool](repeating: false, count: columns * rows)
            var matchingPixels = [Bool](repeating: false, count: samples.count)
            var contradicted = [Bool](repeating: false, count: columns * rows)
            func cellIndex(_ pixel: Int) -> Int {
                (pixel / view.width * rows / view.height) * columns + (pixel % view.width * columns / view.width)
            }
            let blockSize = BeamSpatialPointMap.blockSize
            let visible = blocks.filter {
                canSee(center: (SIMD3<Float>($0.id) + SIMD3(repeating: 0.5)) * blockSize,
                       radius: blockSize * 0.867)
            }
            let pointCount = visible.reduce(0) { $0 + $1.points.count }
            let step = max(1, (pointCount + 29_999) / 30_000)
            for block in visible {
                for index in stride(from: 0, to: block.points.count, by: step) {
                    let point = view.toCamera * block.points[index].position
                    let depth = -point.z
                    guard (0.30...4).contains(depth), let i = view.sampleIndex(point, depth: depth) else { continue }
                    let cell = cellIndex(i)
                    let sample = samples[i]
                    if sample.x > 0, abs(sample.x - depth) <= max(0.028, 0.019 * depth) {
                        matched[cell] = true
                        matchingPixels[i] = true
                    } else if sample.y - depth > max(0.06, 0.03 * depth) {
                        contradicted[cell] = true
                    }
                }
            }

            let support = matched.count { $0 }
            let conflicts = contradicted.indices.count { contradicted[$0] && !matched[$0] }
            guard support >= 48, support >= 3 * conflicts else { return false }
            // RGB-D feature correspondences can constrain motion along a textured surface.
            // Depth-only validation requires independent geometric support in every direction.
            if !requiresIndependentGeometry { return true }

            // Pick one coherent patch per image cell, even if some of the
            // matching pixels in that cell are close to a depth boundary.
            var patches = [SurfacePatch?](repeating: nil, count: matched.count)
            for index in matchingPixels.indices where matchingPixels[index] {
                let cell = cellIndex(index)
                if patches[cell] == nil { patches[cell] = surfacePatch(at: index) }
            }
            return hasObservableAlignment(patches.compactMap { $0 })
        }

        /// A bounded point-to-plane correction in translation and yaw. Use one
        /// correspondence per image cell so a dense wall cannot dominate the fit.
        func refinedPose(against blocks: [BeamSpatialPointMap.Block]) -> simd_float4x4? {
            let size = BeamSpatialPointMap.blockSize
            let visible = blocks.filter {
                canSee(center: (SIMD3<Float>($0.id) + SIMD3(repeating: 0.5)) * size, radius: size * 0.867)
            }
            let strideLength = max(1, (visible.reduce(0) { $0 + $1.points.count } + 15_999) / 16_000)
            let columns = 24, rows = 18
            var cells = [(pixel: Int, point: SIMD3<Float>, distance: Float)?](repeating: nil, count: columns * rows)
            for block in visible {
                for index in stride(from: 0, to: block.points.count, by: strideLength) {
                    let p = view.toCamera * block.points[index].position
                    let depth = -p.z
                    guard (0.30...4).contains(depth), let pixel = view.sampleIndex(p, depth: depth),
                          samples[pixel].x > 0, abs(samples[pixel].x - depth) < 0.055 else { continue }
                    let x = pixel % view.width, y = pixel / view.width
                    let cellX = x * columns / view.width, cellY = y * rows / view.height
                    let dx = (Float(x) + 0.5) * Float(columns) / Float(view.width) - Float(cellX) - 0.5
                    let dy = (Float(y) + 0.5) * Float(rows) / Float(view.height) - Float(cellY) - 0.5
                    let distance = dx * dx + dy * dy
                    let cell = cellY * columns + cellX
                    if distance < (cells[cell]?.distance ?? .infinity) {
                        cells[cell] = (pixel, SIMD3(p.x, p.y, p.z), distance)
                    }
                }
            }
            let up = view.toCamera.columns.1
            let gravity = SIMD3(up.x, up.y, up.z)
            var patches: [SurfacePatch] = []
            var observations: [(row: SIMD4<Float>, error: Float)] = []
            for case let cell? in cells {
                guard let patch = surfacePatch(at: cell.pixel) else { continue }
                let error = simd_dot(patch.normal, cell.point - patch.center)
                guard abs(error) < 0.035 else { continue }
                let yaw = simd_dot(patch.normal, simd_cross(gravity, cell.point))
                patches.append(patch)
                observations.append((SIMD4(patch.normal, yaw), error))
            }
            guard observations.count >= 48, hasObservableAlignment(patches) else { return nil }

            var normal = simd_float4x4()
            var rhs = SIMD4<Float>.zero
            for (row, error) in observations {
                let weight = min(1, 0.012 / max(abs(error), 0.001))
                for i in 0..<4 { normal[i] += weight * row[i] * row }
                rhs += weight * error * row
            }
            guard simd_determinant(normal) > 0.01 else { return nil }
            let delta = normal.inverse * rhs
            let shift = SIMD3(delta.x, delta.y, delta.z)
            guard simd_length(shift) < 0.045, abs(delta.w) < 0.025 else { return nil }
            let before = observations.reduce(Float.zero) { $0 + abs($1.error) }
            let after = observations.reduce(Float.zero) { $0 + abs($1.error - simd_dot($1.row, delta)) }
            guard after <= before * 0.83 else { return nil }

            let camera = geometry.cameraToWorld
            let yaw = simd_float4x4(simd_quatf(angle: delta.w, axis: SIMD3(0, 1, 0)))
            var corrected = yaw * camera
            corrected.columns.3 = camera.columns.3 + camera * SIMD4(shift, 0)
            let adjusted = BeamLiDARGeometry(intrinsics: geometry.intrinsics, imageSize: geometry.imageSize,
                                             depthSize: geometry.depthSize, cameraToWorld: corrected)
            return LiveView(adjusted, samples: samples).agreesWithRecordedCoverage(blocks) ? corrected : nil
        }

        private func hasObservableAlignment(_ patches: [SurfacePatch]) -> Bool {
            guard patches.count >= 12 else { return false }
            let up = view.toCamera.columns.1
            let gravityAxis = SIMD3(up.x, up.y, up.z)
            var information = [SIMD4<Double>](repeating: .zero, count: 4)
            let witnesses = patches.map { patch in
                let yaw = simd_dot(patch.normal, simd_cross(gravityAxis, patch.center))
                // Each image cell supplies at most one unit of evidence across translation and yaw.
                return SIMD4<Double>(simd_normalize(SIMD4(patch.normal, yaw)))
            }
            for witness in witnesses {
                for row in 0..<4 {
                    information[row] += witness[row] * witness
                }
            }

            // A full-rank point-to-plane Jacobian alone can be an artifact of noise.
            // Cholesky on the shifted Gram matrix checks that every combination of
            // shifts and yaw has enough evidence, even when they nearly cancel.
            let minimumEvidence = max(0.12, 0.003 * Double(witnesses.count))
            for row in 0..<4 {
                for column in 0...row {
                    var value = information[row][column]
                    for previous in 0..<column {
                        value -= information[row][previous] * information[column][previous]
                    }
                    if row == column {
                        guard value > minimumEvidence else { return false }
                        information[row][column] = sqrt(value - minimumEvidence)
                    } else {
                        information[row][column] = value / information[column][column]
                    }
                }
            }
            // Dropping any one cell must leave this matrix positive definite.
            // In the Cholesky basis this is equivalent to a squared length below one.
            return witnesses.allSatisfy { witness in
                var projected = SIMD4<Double>.zero
                for row in 0..<4 {
                    var value = witness[row]
                    for column in 0..<row {
                        value -= information[row][column] * projected[column]
                    }
                    projected[row] = value / information[row][row]
                }
                return simd_length_squared(projected) < 1
            }
        }

        private func surfacePatch(at index: Int) -> SurfacePatch? {
            let x = index % view.width, y = index / view.width
            let depth = samples[index].x
            let spacing = (0.035 * abs(view.focal) / depth).rounded(.up)
            let step = SIMD2<Int>(spacing.clamped(lowerBound: SIMD2(repeating: 1), upperBound: SIMD2(repeating: 6)))
            guard x - 2 * step.x >= 1, x + 2 * step.x < view.width - 1,
                  y - 2 * step.y >= 1, y + 2 * step.y < view.height - 1 else { return nil }

            var samples3D: [SIMD3<Float>] = []
            samples3D.reserveCapacity(25)
            var sides = [SIMD3<Float>](repeating: .zero, count: 4)
            var counts = [Float](repeating: 0, count: 4)
            var center = SIMD3<Float>.zero
            for row in -2...2 {
                for column in -2...2 {
                    let px = x + column * step.x, py = y + row * step.y
                    let value = samples[py * view.width + px].x
                    guard value > 0 else { continue }
                    let pixelCenter = SIMD2(Float(px) + 0.5, Float(py) + 0.5)
                    let offset = (pixelCenter - view.principal) / view.focal
                    let point = SIMD3(offset * value, -value)
                    samples3D.append(point)
                    center += point
                    if column == -2 {
                        sides[0] += point
                        counts[0] += 1
                    }
                    if column == 2 {
                        sides[1] += point
                        counts[1] += 1
                    }
                    if row == -2 {
                        sides[2] += point
                        counts[2] += 1
                    }
                    if row == 2 {
                        sides[3] += point
                        counts[3] += 1
                    }
                }
            }
            guard samples3D.count >= 20, counts.allSatisfy({ $0 >= 4 }) else { return nil }
            center /= Float(samples3D.count)
            let across = sides[1] / counts[1] - sides[0] / counts[0]
            let down = sides[3] / counts[3] - sides[2] / counts[2]
            let cross = simd_cross(across, down)
            guard simd_length_squared(cross) > 0.00001 else { return nil }
            let normal = simd_normalize(cross)
            // Require a common surface in depth along the rays. A depth step
            // between parallel surfaces must not count as a new surface normal.
            let tolerance = max(0.025, 0.012 * depth)
            guard samples3D.allSatisfy({ point in
                let incidence = abs(simd_dot(normal, point) / point.z)
                return incidence >= 0.15 && abs(simd_dot(normal, point - center)) <= tolerance * incidence
            }) else { return nil }
            return SurfacePatch(center: center, normal: normal)
        }

        /// Conservative frustum test for the sphere enclosing a map block.
        func canSee(center: SIMD3<Float>, radius: Float) -> Bool {
            let p = view.toCamera * SIMD4(center, 1)
            let z = -p.z
            guard z + radius >= 0.30, z - radius <= 4 else { return false }
            let pixel = view.focal * SIMD2(p.x, p.y) + view.principal * z
            let limits = SIMD2(Float(view.width), Float(view.height))
            let lower = radius * simd_lengthPerAxis(view.focal, view.principal)
            let upper = radius * simd_lengthPerAxis(view.focal, limits - view.principal)
            return all(pixel .>= -lower) && all(pixel - limits * z .<= upper)
        }

        private func simd_lengthPerAxis(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> {
            let squared = a * a + b * b
            return SIMD2(sqrt(squared.x), sqrt(squared.y))
        }
    }

    final class Builder {
        private let url: URL
        private let file: FileHandle
        private let archiveEvidence: Bool
        private var views: [View] = []
        private var offset = 0

        init(url: URL, archiveEvidence: Bool = false) throws {
            self.url = url
            self.archiveEvidence = archiveEvidence
            try Data().write(to: url)
            file = try FileHandle(forWritingTo: url)
        }

        deinit { try? file.close() }

        func observe(_ geometry: BeamLiDARGeometry, depth: BeamDepthPixels, filter: BeamDepthFilter,
                     capturedAt: TimeInterval = 0, isCancelled: () -> Bool) throws {
            let view = View(geometry, capturedAt: capturedAt, offset: offset)
            if let previous = views.last,
               simd_distance_squared(view.origin, previous.origin) < 0.055 * 0.055,
               simd_dot(view.back, previous.back) >= 0.966 { return }
            let patches = try archiveEvidence
                ? BeamSurfaceVisibility.readArchivePatches(depth, filter: filter, isCancelled: isCancelled)
                : BeamSurfaceVisibility.readPatches(depth, filter: filter, includeMixedClearance: true,
                                                    isCancelled: isCancelled)
            guard let samples = patches else { return }
            try samples.withUnsafeBytes { try file.write(contentsOf: Data($0)) }
            views.append(view)
            offset += samples.count
        }

        func finish() throws -> BeamSurfaceVisibility? {
            try file.close()
            guard views.count >= 2 else { return nil }
            let data = try NSData(contentsOf: url, options: .alwaysMapped)
            guard data.length == offset * MemoryLayout<SIMD2<Float>>.stride else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return BeamSurfaceVisibility(views: views, data: data)
        }
    }

    struct Query {
        private typealias FreeView = (origin: SIMD3<Float>, capturedAt: TimeInterval, coherent: Bool)

        fileprivate let views: [View]
        fileprivate let data: NSData
        fileprivate let source: SIMD3<Float>
        fileprivate let capturedAt: TimeInterval

        func supports(_ position: SIMD3<Float>) -> Bool {
            let samples = data.bytes.assumingMemoryBound(to: SIMD2<Float>.self)
            return views.contains { view in
                let p = view.toCamera * SIMD4(position, 1)
                let z = -p.z
                guard (0.30...4).contains(z), let index = view.sampleIndex(p, depth: z) else { return false }
                return samples[index].x > 0 && abs(samples[index].x - z) <= max(0.021, 0.015 * z)
            }
        }

        func rejects(_ position: SIMD3<Float>) -> Bool {
            let samples = data.bytes.assumingMemoryBound(to: SIMD2<Float>.self)
            var freeViews: [FreeView] = []
            for view in views.reversed() {
                let p = view.toCamera * SIMD4(position, 1)
                let z = -p.z
                guard (0.30...4).contains(z), let index = view.sampleIndex(p, depth: z) else { continue }

                let sample = samples[index]
                guard sample.x > 0 else { continue }
                // Only clear views after the last observation of the surface can override it.
                if abs(sample.x - z) <= max(0.021, 0.015 * z) {
                    return hasIndependentLaterViews(freeViews, at: position)
                }
                // Across a depth step, require every pixel to be well beyond the surface.
                let coherent = sample.y - z > max(0.04, 0.022 * z)
                if coherent || -sample.y - z > 0.12 {
                    freeViews.append((view.origin, view.capturedAt, coherent))
                }
            }
            // With no independent support, two coherent patches still suffice.
            let coherent = freeViews.reversed().lazy.filter { $0.coherent }
            if let closest = coherent.min(by: {
                simd_distance_squared($0.origin, source) < simd_distance_squared($1.origin, source)
            }), coherent.contains(where: { simd_distance_squared(closest.origin, $0.origin) >= 0.10 * 0.10 }) {
                return true
            }
            return hasIndependentLaterViews(freeViews, at: position)
        }

        private func hasIndependentLaterViews(_ freeViews: [FreeView], at position: SIMD3<Float>) -> Bool {
            let later = freeViews.prefix { $0.capturedAt > capturedAt }
            guard later.count >= 3 else { return false }
            let rays = later.map { (origin: $0.origin, direction: simd_normalize($0.origin - position)) }
            func independent(_ a: Int, _ b: Int) -> Bool {
                simd_distance_squared(rays[a].origin, rays[b].origin) >= 0.10 * 0.10
                    && simd_dot(rays[a].direction, rays[b].direction) <= 0.9961947 // 5 degrees of parallax
            }
            for a in 0..<(rays.count - 2) {
                for b in (a + 1)..<(rays.count - 1) where independent(a, b) {
                    for c in (b + 1)..<rays.count where independent(a, c) && independent(b, c) {
                        return true
                    }
                }
            }
            return false
        }
    }

    struct ArchiveQuery {
        fileprivate let views: [View]
        fileprivate let data: NSData

        func restores(_ position: SIMD3<Float>) -> Bool {
            restores(position, edge: nil)
        }

        /// Experimental supplement to the regular archive grid. All points keep
        /// the original depth and UV. No interpolation across missing returns.
        func visitConfirmedEdges(geometry: BeamLiDARGeometry, depth: BeamDepthPixels, filter: BeamDepthFilter,
                                 isCancelled: () -> Bool, visit: (SIMD3<Float>, SIMD2<Float>) -> Void) throws {
            guard let levels = depth.confidence, depth.width >= 3, depth.height >= 3 else { return }
            let source = View(geometry, capturedAt: 0, offset: 0)
            func read(_ x: Int, _ y: Int) -> Float {
                let confidence = levels.row(y).load(fromByteOffset: x, as: UInt8.self)
                let z = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                return confidence >= 1 && (0.30...4).contains(z) && filter.accepts(z, confidence: confidence) ? z : 0
            }
            for y in 1..<(depth.height - 1) {
                if isCancelled() { throw CancellationError() }
                let row = levels.row(y)
                for x in stride(from: 1, to: depth.width - 1, by: y.isMultiple(of: 2) ? 2 : 1) {
                    guard row.load(fromByteOffset: x, as: UInt8.self) >= 2 else { continue }
                    let z = read(x, y)
                    guard z > 0, let feature = source.edgeShape(x: x, y: y, center: z, read: read) else { continue }
                    let uv = geometry.imageUV(x: x, y: y)
                    guard let point = geometry.worldPoint(uv: uv, depth: z),
                          restores(point, edge: feature), !rejects(point) else { continue }
                    visit(point, uv)
                }
            }
        }

        private func restores(_ position: SIMD3<Float>, edge: EdgeShape?) -> Bool {
            var supports: UInt32 = 0
            var clear: UInt32 = 0
            let samples = data.bytes.assumingMemoryBound(to: SIMD2<Float>.self)
            for i in views.indices {
                let view = views[i]
                let camera = view.toCamera * SIMD4(position, 1)
                let depth = -camera.z
                guard (0.30...4).contains(depth), let index = view.sampleIndex(camera, depth: depth) else { continue }
                let sample = samples[index]
                if let edge, sample.x != 0, abs(abs(sample.x) - depth) <= max(0.012, 0.01 * depth) {
                    let pixel = index - view.offset
                    // Negative support encodes a high-confidence but narrow feature.
                    // Only a locally consistent tangent or normal can promote it.
                    let observed = view.edgeShape(x: pixel % view.width, y: pixel / view.width,
                                                  center: abs(sample.x)) { x, y in
                        abs(samples[view.offset + y * view.width + x].x)
                    }
                    if let observed, edge.agrees(with: observed) { supports |= UInt32(1) << i }
                } else if edge == nil, sample.x > 0, abs(sample.x - depth) <= max(0.030, 0.015 * depth) {
                    supports |= UInt32(1) << i
                } else if sample.y - depth > max(0.06, 0.03 * depth) {
                    clear |= UInt32(1) << i
                }
            }
            return supports.nonzeroBitCount >= 2
                && !hasIndependentViews(clear, at: position, count: 2)
                && hasIndependentViews(supports, at: position, count: 2)
        }

        func rejects(_ position: SIMD3<Float>) -> Bool {
            var clear: UInt32 = 0
            let samples = data.bytes.assumingMemoryBound(to: SIMD2<Float>.self)
            for i in views.indices {
                let view = views[i]
                let camera = view.toCamera * SIMD4(position, 1)
                let depth = -camera.z
                guard (0.30...4).contains(depth), let index = view.sampleIndex(camera, depth: depth) else { continue }
                let sample = samples[index]
                // A measured foreground, missing depth, or unreliable patch gives no clear vote.
                if sample.x != 0, abs(abs(sample.x) - depth) <= max(0.030, 0.018 * depth) { return false }
                if sample.y - depth > max(0.06, 0.03 * depth) { clear |= UInt32(1) << i }
            }
            return hasIndependentViews(clear, at: position, count: 3)
        }

        private func hasIndependentViews(_ votes: UInt32, at position: SIMD3<Float>, count: Int) -> Bool {
            guard votes.nonzeroBitCount >= count else { return false }
            func independent(_ a: Int, _ b: Int) -> Bool {
                let first = views[a].origin, second = views[b].origin
                guard simd_distance_squared(first, second) >= 0.10 * 0.10 else { return false }
                return simd_dot(simd_normalize(first - position), simd_normalize(second - position)) <= 0.9961947
            }
            var remaining = votes
            while remaining != 0 {
                let a = remaining.trailingZeroBitCount
                remaining &= remaining - 1
                var secondViews = remaining
                while secondViews != 0 {
                    let b = secondViews.trailingZeroBitCount
                    secondViews &= secondViews - 1
                    guard independent(a, b) else { continue }
                    if count == 2 { return true }
                    var thirdViews = secondViews
                    while thirdViews != 0 {
                        let c = thirdViews.trailingZeroBitCount
                        thirdViews &= thirdViews - 1
                        if independent(a, c), independent(b, c) { return true }
                    }
                }
            }
            return false
        }
    }

    private let views: [View]
    private let data: NSData

    func query(from cameraToWorld: simd_float4x4, capturedAt: TimeInterval) -> Query? {
        let p = cameraToWorld.columns.3
        let source = SIMD3(p.x, p.y, p.z)
        let independent = views.filter { simd_distance_squared($0.origin, source) >= 0.065 * 0.065 }
        guard independent.count >= 2 else { return nil }
        return Query(views: independent, data: data, source: source, capturedAt: capturedAt)
    }

    func archiveQuery(from cameraToWorld: simd_float4x4) -> ArchiveQuery? {
        let p = cameraToWorld.columns.3
        let origin = SIMD3(p.x, p.y, p.z)
        let candidates = views.compactMap { view -> (view: View, rank: Float)? in
            let distance = simd_distance_squared(view.origin, origin)
            guard (0.065 * 0.065...1.35 * 1.35).contains(distance) else { return nil }
            return (view, abs(distance.squareRoot() - 0.24))
        }.sorted { $0.rank < $1.rank }
        var selected: [View] = []
        for (view, _) in candidates {
            // Keep diverse views and bound the per-point work, even on very long recordings.
            guard !selected.contains(where: {
                simd_distance_squared($0.origin, view.origin) < 0.065 * 0.065 && simd_dot($0.back, view.back) > 0.966
            }) else { continue }
            selected.append(view)
            if selected.count == UInt32.bitWidth { break }
        }
        guard selected.count >= 2 else { return nil }
        return ArchiveQuery(views: selected, data: data)
    }
}
