// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Associates connected, measured patches across calibrated views before mesh and texture ownership are decided.
final class BeamMultiviewPlanes {
    typealias Point = SIMD3<Float>

    struct Plane {
        let normal: Point
        let center: Point
        var group: Int = -1
    }

    struct Projection {
        fileprivate let labels: [UInt16]
        fileprivate let planes: [Plane?]
        fileprivate let camera: Point
        fileprivate let width: Int

        func plane(at index: Int) -> Plane? {
            let label = Int(labels[index])
            return label == 0 ? nil : planes[label - 1]
        }

        func projected(_ point: Point, depth: Float, at index: Int) -> (position: Point, depth: Float)? {
            let label = labels[index]
            guard let plane = plane(at: index), index >= width, index < labels.count - width,
                  index % width > 0, index % width < width - 1,
                  labels[index - 1] == label, labels[index + 1] == label,
                  labels[index - width] == label, labels[index + width] == label else { return nil }
            let ray = point - camera
            let denominator = simd_dot(plane.normal, ray)
            let residual = simd_dot(plane.normal, plane.center - point)
            guard denominator < -0.35 * simd_length(ray), abs(residual) <= 0.018 else { return nil }
            let scale = 1 + residual / denominator
            guard scale > 0, scale.isFinite else { return nil }
            return (camera + ray * scale, depth * scale)
        }
    }

    private struct View {
        let geometry: BeamLiDARGeometry
        let inverse: simd_float4x4
        let step: Int
        let width: Int
        let height: Int
        let offset: UInt64
        var observations: [Int] = []

        var camera: Point {
            let p = geometry.cameraToWorld.columns.3
            return Point(p.x, p.y, p.z)
        }

        func labelIndex(at point: Point) -> Int? {
            let local = inverse * SIMD4(point, 1)
            guard local.z < -0.001 else { return nil }
            let k = geometry.intrinsics
            let pixel = SIMD2(k.columns.0.x * local.x, -k.columns.1.y * local.y) / -local.z
                + SIMD2(k.columns.2.x, k.columns.2.y)
            let grid = ((pixel * SIMD2<Float>(geometry.depthSize) / SIMD2<Float>(geometry.imageSize))
                        - SIMD2(repeating: 0.5)) / Float(step)
            guard grid.x >= 0, grid.y >= 0, grid.x <= Float(width - 1), grid.y <= Float(height - 1) else { return nil }
            return Int(grid.y.rounded()) * width + Int(grid.x.rounded())
        }
    }

    private struct Observation {
        let view: Int
        let label: UInt16
        let plane: Plane
        let group: Int
    }

    private struct Group {
        let anchor: Plane
        var normals = SIMD3<Double>.zero
        var centers = SIMD3<Double>.zero
        var count = 0
        var broadViews = 0

        var plane: Plane {
            Plane(normal: Point(simd_normalize(normals)), center: Point(centers / Double(count)))
        }

        mutating func add(_ measured: Plane) {
            normals += SIMD3<Double>(measured.normal)
            centers += SIMD3<Double>(measured.center)
            count += 1
        }
    }

    private struct Pair: Hashable {
        let low: Int
        let high: Int

        init(_ a: Int, _ b: Int) { low = min(a, b); high = max(a, b) }
    }

    private var bridges: [Pair: Int] = [:]
    private var steps: Set<Pair> = []
    private var merged: [Int] = []

    // Raster masks are temporary and can grow on disk. Only eight decoded grids stay resident.
    private let masks: FileHandle
    private var end: UInt64 = 0
    private var views: [View] = []
    private var observations: [Observation] = []
    private var groups: [Group] = []
    private var neighbors: [SIMD3<Int32>: [Int]] = [:]
    private var cache: [Int: [UInt16]] = [:]
    private var cachedViews: [Int] = []

    init(url: URL) throws {
        try Data().write(to: url)
        masks = try FileHandle(forUpdating: url)
    }

    deinit { try? masks.close() }

    func observe(_ geometry: BeamLiDARGeometry, depth: BeamDepthPixels, step: Int,
                 filter: BeamDepthFilter, isCancelled: () -> Bool) throws {
        let measured = try BeamMeasuredPlaneRegions(depth: depth, geometry: geometry, step: step,
                                                    filter: filter, isCancelled: isCancelled)
        let width = (depth.width + step - 1) / step, height = (depth.height + step - 1) / step
        let number = views.count
        var view = View(geometry: geometry, inverse: geometry.cameraToWorld.inverse,
                        step: step, width: width, height: height, offset: end)
        guard !measured.regions.isEmpty else { views.append(view); return }
        var mask = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                if let label = measured.region(atX: x, y: y) { mask[y * width + x] = UInt16(label + 1) }
            }
        }
        var used: Set<Int> = []
        for (index, region) in measured.regions.enumerated() {
            if isCancelled() { throw CancellationError() }
            let plane = Plane(normal: region.normal, center: region.center)
            let cells = Set(region.support.map { p in SIMD3<Int32>((p / 0.30).rounded(.down)) })
            var votes: [Int: Int] = [:]
            for cell in cells {
                for id in neighbors[cell] ?? [] { votes[id, default: 0] += 1 }
            }
            let ranked = votes.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            var bestScore: Float = -1
            var bestGroup: Int?
            var common: Set<Int> = []
            for (id, _) in ranked.prefix(20) {
                let candidate = observations[id]
                guard candidate.view != number else { continue }
                let previous = views[candidate.view]
                let moved = simd_distance(previous.camera, view.camera) >= 0.008
                    || simd_dot(previous.geometry.cameraToWorld.columns.2, geometry.cameraToWorld.columns.2) < 0.9999
                let anchor = groups[candidate.group].anchor
                guard moved, simd_dot(plane.normal, candidate.plane.normal) > 0.994,
                      simd_dot(plane.normal, anchor.normal) > 0.992,
                      abs(simd_dot(anchor.normal, plane.center - anchor.center)) < 0.018,
                      abs(simd_dot(candidate.plane.normal, plane.center - candidate.plane.center)) < 0.021 else { continue }
                let labels = try labels(for: candidate.view)
                var errors: [Float] = []
                var low = Point(repeating: .infinity), high = Point(repeating: -.infinity)
                for p in region.support {
                    guard let pixel = previous.labelIndex(at: p), labels[pixel] == candidate.label else { continue }
                    low = simd_min(low, p)
                    high = simd_max(high, p)
                    errors.append(abs(simd_dot(candidate.plane.normal, p - candidate.plane.center)))
                }
                guard errors.count >= 6, simd_distance(low, high) >= 0.11 else { continue }
                errors.sort()
                // Crossing noisy measurements coincide over a measured band. A parallel
                // return from another physical layer stays displaced over the entire overlap.
                let close = errors[errors.count / 4], median = errors[errors.count / 2]
                guard close <= 0.004, median <= 0.010, errors[errors.count * 9 / 10] < 0.019 else { continue }
                let score = Float(errors.count) / Float(region.support.count) / (1 + 120 * median)
                if score > bestScore, !used.contains(candidate.group) {
                    bestScore = score
                    bestGroup = candidate.group
                }
                if errors.count >= 10, score >= 0.075 { common.insert(candidate.group) }
            }
            let group = bestGroup ?? groups.count
            if bestGroup == nil { groups.append(Group(anchor: plane)) }
            groups[group].add(plane)
            if Self.isBroad(region) { groups[group].broadViews += 1 }
            used.insert(group)
            for other in common where group != other { bridges[Pair(group, other), default: 0] += 1 }
            let id = observations.count
            observations.append(Observation(view: number, label: UInt16(index + 1), plane: plane, group: group))
            view.observations.append(id)
            for cell in cells {
                var ids = neighbors[cell] ?? []
                // Keep the first observation and recent viewpoints from each occupied part of space.
                if ids.count == 12 { ids.remove(at: 1) }
                ids.append(id)
                neighbors[cell] = ids
            }
        }
        if view.observations.count > 1 {
            try recordBoundaries(view, mask: mask, depth: depth, isCancelled: isCancelled)
        }
        try masks.seek(toOffset: end)
        let data = mask.withUnsafeBytes { Data($0) }
        try masks.write(contentsOf: data)
        end += UInt64(data.count)
        views.append(view)
        remember(mask, view: number)
    }

    private func recordBoundaries(_ view: View, mask: [UInt16], depth: BeamDepthPixels,
                                  isCancelled: () -> Bool) throws {
        let width = view.width, height = view.height, step = view.step
        let geometry = view.geometry
        // Hold onto steps observed simultaneously on the two sides of a boundary.
        // Later views that bridge a real discontinuity cannot collapse it into one sheet.
        var evidence: [Pair: (joined: Int, split: Int)] = [:]
        func boundary(_ ia: Int, _ ib: Int) {
            let a = Int(mask[ia]), b = Int(mask[ib])
            guard a > 0, b > 0, a != b else { return }
            let ap = observations[view.observations[a - 1]], bp = observations[view.observations[b - 1]]
            guard simd_dot(ap.plane.normal, bp.plane.normal) > 0.985 else { return }
            func position(_ i: Int) -> Point? {
                let x = (i % width) * step, y = (i / width) * step
                let z = depth.samples.row(y).loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                return geometry.worldPoint(x: x, y: y, depth: z)
            }
            guard let p = position(ia), let q = position(ib) else { return }
            let gap = abs(simd_dot((ap.plane.normal + bp.plane.normal) * 0.5, p - q))
            let pair = Pair(ap.group, bp.group)
            if gap < 0.003 { evidence[pair, default: (0, 0)].joined += 1 }
            if gap > 0.006 { evidence[pair, default: (0, 0)].split += 1 }
        }
        for y in 0..<height {
            if isCancelled() { throw CancellationError() }
            for x in 0..<width {
                let i = y * width + x
                if x > 0 { boundary(i, i - 1) }
                if y > 0 { boundary(i, i - width) }
            }
        }
        for (pair, counts) in evidence {
            if counts.split >= 3, counts.split > counts.joined { steps.insert(pair) }
            if counts.joined >= 6, counts.joined > counts.split * 4 { bridges[pair, default: 0] += 1 }
        }
    }

    private static func isBroad(_ region: BeamMeasuredPlaneRegions.Region) -> Bool {
        // Two independent tangential dimensions protect narrow planar-looking strips on pipes and fittings.
        let n = region.normal
        let axis: Point = abs(n.y) < 0.8 ? Point(0, 1, 0) : Point(1, 0, 0)
        let u = simd_normalize(simd_cross(n, axis)), v = simd_cross(n, u)
        var sum = SIMD2<Float>.zero, squares = SIMD2<Float>.zero, cross: Float = 0
        for p in region.support {
            let uv = SIMD2(simd_dot(p - region.center, u), simd_dot(p - region.center, v))
            sum += uv
            squares += uv * uv
            cross += uv.x * uv.y
        }
        let count = Float(region.support.count)
        let mean = sum / count, covariance = squares / count - mean * mean
        let xy = cross / count - mean.x * mean.y
        let trace = covariance.x + covariance.y
        let difference = hypot(covariance.x - covariance.y, 2 * xy)
        return trace - difference >= 2 * 0.065 * 0.065 && trace + difference >= 2 * 0.11 * 0.11
    }

    private func remember(_ mask: [UInt16], view: Int) {
        if cachedViews.count == 8 { cache.removeValue(forKey: cachedViews.removeFirst()) }
        cachedViews.append(view)
        cache[view] = mask
    }

    private func labels(for number: Int) throws -> [UInt16] {
        if let mask = cache[number] { return mask }
        let view = views[number]
        let count = view.width * view.height
        try masks.seek(toOffset: view.offset)
        guard let data = try masks.read(upToCount: count * 2), data.count == count * 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var result = [UInt16](repeating: 0, count: count)
        _ = result.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        remember(result, view: number)
        return result
    }

    func finish(isCancelled: () -> Bool) throws {
        if isCancelled() { throw CancellationError() }
        merged = Array(groups.indices)
        var members = groups.indices.map { [$0] }
        let pairs = bridges.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            if $0.key.low != $1.key.low { return $0.key.low < $1.key.low }
            return $0.key.high < $1.key.high
        }
        for (pair, confirmations) in pairs where confirmations >= 2 {
            if isCancelled() { throw CancellationError() }
            let a = merged[pair.low], b = merged[pair.high]
            guard a != b else { continue }
            let left = groups[a].plane, right = groups[b].plane
            let delta = right.center - left.center
            guard simd_dot(left.normal, right.normal) > 0.996,
                  max(abs(simd_dot(left.normal, delta)), abs(simd_dot(right.normal, delta))) < 0.022,
                  !members[a].contains(where: { i in members[b].contains { j in steps.contains(Pair(i, j)) } }) else { continue }
            groups[a].normals += groups[b].normals
            groups[a].centers += groups[b].centers
            groups[a].count += groups[b].count
            groups[a].broadViews += groups[b].broadViews
            for index in members[b] { merged[index] = a }
            members[a] += members[b]
            members[b].removeAll()
        }
        bridges.removeAll()
        steps.removeAll()
        neighbors.removeAll()
        cache.removeAll()
        cachedViews.removeAll()
    }

    func projection(for number: Int) throws -> Projection? {
        let view = views[number]
        let planes = view.observations.map { id -> Plane? in
            let key = merged[observations[id].group]
            let group = groups[key]
            guard group.broadViews >= 2 else { return nil }
            var plane = group.plane
            plane.group = key
            return plane
        }
        guard planes.contains(where: { $0 != nil }) else { return nil }
        return try Projection(labels: labels(for: number), planes: planes, camera: view.camera, width: view.width)
    }
}
