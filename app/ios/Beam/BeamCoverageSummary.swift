// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Suggestions for revisiting *observed* patches. This is deliberately independent
/// of the live display cache and does not estimate the extent of an unseen room.
enum BeamCoverageSummary {
    enum Reason { case oneSide, weakDepth }

    struct Region: Equatable {
        let selectedBlock: Int
        let frameInBlock: Int
        let position: SIMD3<Float>
        let reason: Reason
    }

    private typealias Key = SIMD3<Int32>
    private struct Cell {
        let region: Region
        let camera: SIMD3<Float>
        var confirmed = false

        mutating func observe(_ other: Cell) {
            guard !confirmed && other.region.reason == .oneSide else { return }
            if region.reason == .weakDepth {
                self = other
                return
            }
            // Use the same 10 cm and ~3° independence gates as the live map.
            // Distinct samples on adjacent layers must not support one another.
            guard simd_distance_squared(camera, other.camera) >= 0.10 * 0.10 else { return }
            let a = simd_normalize(camera - region.position)
            let b = simd_normalize(other.camera - region.position)
            let delta = other.region.position - region.position
            confirmed = (0...0.9986).contains(simd_dot(a, b))
                && abs(simd_dot(a, delta)) <= 0.04 && abs(simd_dot(b, delta)) <= 0.04
        }
    }

    private struct Candidate {
        let region: Region
        let weight: Int
    }

    static func regions(reader: BeamScanStore.Reader, filter: BeamDepthFilter,
                        while shouldContinue: () -> Bool) throws -> [Region] {
        let revision = try BeamScanTrajectory.inputKey(reader: reader, while: shouldContinue)
        var cells: [Key: Cell] = [:]
        var visited = 0
        for block in 0..<reader.summary.blockCount {
            guard shouldContinue() else { throw CancellationError() }
            try reader.readDepthBlock(block, while: shouldContinue, selecting: { _ in true }) { frame, metadata, depth in
                try collect(depth, geometry: metadata.geometry, block: block, frame: frame,
                            filter: filter, cells: &cells, while: shouldContinue)
                visited += 1
            }
        }
        guard shouldContinue(), visited == reader.summary.frameCount else { throw CancellationError() }
        let suggestions = try group(&cells, while: shouldContinue)
        guard shouldContinue() else { throw CancellationError() }
        let current = try BeamScanStore.Reader(url: reader.url)
        guard current.committedIndexBytes == reader.committedIndexBytes,
              reader.isHistoryPreview || current.selectionKey == reader.selectionKey,
              try BeamScanTrajectory.inputKey(reader: reader.isHistoryPreview ? reader : current,
                                              while: shouldContinue) == revision else {
            throw BeamScanTrajectory.Failure.staleInput
        }
        return suggestions
    }

    private static func collect(_ depth: BeamDepthPixels, geometry: BeamLiDARGeometry, block: Int, frame: Int,
                                filter: BeamDepthFilter, cells: inout [Key: Cell],
                                while shouldContinue: () -> Bool) throws {
        let eye = geometry.cameraToWorld.columns.3
        let camera = SIMD3(eye.x, eye.y, eye.z)
        let step = max(1, (max(depth.width, depth.height) + 63) / 64)
        func sample(_ x: Int, _ y: Int) -> Float {
            depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
        }
        for y in stride(from: 0, to: depth.height, by: step) {
            guard shouldContinue() else { throw CancellationError() }
            let confidence = depth.confidence?.row(y)
            for x in stride(from: 0, to: depth.width, by: step) {
                let z = sample(x, y)
                // Weak confidence is itself actionable, but never invent a
                // position for invalid, out-of-range or isolated returns.
                guard filter.accepts(z, confidence: nil),
                      let point = geometry.worldPoint(x: x, y: y, depth: z),
                      all(abs(point) .< 100_000) else { continue }
                let key = Key((point * 10).rounded(.down))
                if cells[key]?.confirmed == true { continue }
                let tolerance = max(0.025, z * 0.02)
                func agrees(_ u: Int, _ v: Int) -> Bool {
                    guard (0..<depth.width).contains(u), (0..<depth.height).contains(v) else { return false }
                    let value = sample(u, v)
                    return filter.accepts(value, confidence: nil) && abs(value - z) <= tolerance
                }
                let horizontal = agrees(x - 1, y) || agrees(x + 1, y)
                let vertical = agrees(x, y - 1) || agrees(x, y + 1)
                guard horizontal || vertical else { continue }
                let level = confidence?.load(fromByteOffset: x, as: UInt8.self)
                let reliable = horizontal && vertical && (1...2).contains(level ?? 0)
                    && filter.accepts(z, confidence: level)
                let region = Region(selectedBlock: block, frameInBlock: frame, position: point,
                                    reason: reliable ? .oneSide : .weakDepth)
                let observation = Cell(region: region, camera: camera)
                if cells[key] != nil {
                    cells[key]?.observe(observation)
                } else {
                    // Bound memory even for malformed or very large scans. Never
                    // present a partial analysis as if all blocks were checked.
                    guard cells.count < 131_072 else { throw CocoaError(.fileReadTooLarge) }
                    cells[key] = observation
                }
            }
        }
    }

    private static func group(_ cells: inout [Key: Cell], while shouldContinue: () -> Bool) throws -> [Region] {
        let adjacent: [Key] = [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]]
        var candidates: [Candidate] = []
        var queue: [Key] = []
        var component: [Region] = []
        // Traversal order and centroid ties must not depend on Dictionary hashing.
        let keys = cells.keys.sorted {
            if $0.x != $1.x { return $0.x < $1.x }
            return $0.y != $1.y ? $0.y < $1.y : $0.z < $1.z
        }
        for key in keys {
            guard shouldContinue() else { throw CancellationError() }
            guard let seed = cells.removeValue(forKey: key), !seed.confirmed else { continue }
            queue.removeAll(keepingCapacity: true)
            component.removeAll(keepingCapacity: true)
            queue.append(key)
            component.append(seed.region)
            var center = seed.region.position
            var head = 0
            while head < queue.count {
                if head.isMultiple(of: 128) && !shouldContinue() { throw CancellationError() }
                let origin = queue[head]
                head += 1
                for delta in adjacent {
                    let next = origin &+ delta
                    guard let cell = cells[next], !cell.confirmed, cell.region.reason == seed.region.reason else { continue }
                    cells.removeValue(forKey: next)
                    queue.append(next)
                    component.append(cell.region)
                    center += cell.region.position
                }
            }
            // Unique occupied 10 cm cells approximate patch area. Repeated
            // frames cannot enlarge it. Prefer uncertain depth over a single view.
            guard component.count >= 9 else { continue }
            center /= Float(component.count)
            let representative = component.min {
                simd_distance_squared($0.position, center) < simd_distance_squared($1.position, center)
            }!
            let weight = component.count * (seed.region.reason == .weakDepth ? 2 : 1)
            candidates.append(Candidate(region: representative, weight: weight))
        }
        var result: [Region] = []
        for candidate in candidates.sorted(by: { $0.weight > $1.weight }) {
            guard result.allSatisfy({ simd_distance($0.position, candidate.region.position) >= 0.75 }) else { continue }
            result.append(candidate.region)
            if result.count == 3 { break }
        }
        return result
    }
}
