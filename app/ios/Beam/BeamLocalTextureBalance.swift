// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Residual exposure and white balance in a coarse camera-image grid. Only pairs
/// of observations of the same measured surface contribute a constraint.
struct BeamLocalTextureBalance {
    private static let columns = 8
    private static let rows = 6
    private static let cells = columns * rows

    struct Matches {
        fileprivate var groups: [Int: [SIMD3<Float>]] = [:]

        mutating func add(earlierCell: Int, currentUV: SIMD2<Float>, light: Float, chroma: SIMD2<Float>?) {
            let currentCell = BeamLocalTextureBalance.cell(at: currentUV)
            let key = currentCell * BeamLocalTextureBalance.cells + earlierCell
            groups[key, default: []].append(SIMD3(light, chroma?.x ?? .nan, chroma?.y ?? .nan))
        }
    }

    private struct Link {
        let current: Int
        let earlier: Int
        let difference: SIMD3<Float>
        let weight: SIMD3<Float>
    }

    private var links: [Link] = []

    static func cell(at uv: SIMD2<Float>) -> Int {
        let x = min(columns - 1, max(0, Int(uv.x * Float(columns))))
        let y = min(rows - 1, max(0, Int(uv.y * Float(rows))))
        return y * columns + x
    }

    mutating func connect(_ matches: Matches, current: Int, earlier: Int) {
        // Sorting the small set of occupied cells also fixes summation order across runs.
        for key in matches.groups.keys.sorted() {
            guard let samples = matches.groups[key], samples.count >= 4 else { continue }
            var difference = SIMD3<Float>.zero
            var weight = SIMD3<Float>.zero
            for channel in 0..<3 {
                let valid = samples.compactMap { $0[channel].isFinite ? $0[channel] : nil }
                guard valid.count >= 4 else { continue }
                let center = BeamTextureExposure.median(valid)
                let spread = BeamTextureExposure.median(valid.map { abs($0 - center) })
                guard abs(center) <= (channel == 0 ? 2.5 : 1.5), spread < 0.22 else { continue }
                difference[channel] = center
                weight[channel] = Float(min(24, valid.count)) / (1 + spread * 10)
            }
            guard weight.x > 0 else { continue }
            links.append(Link(current: current * Self.cells + key / Self.cells,
                              earlier: earlier * Self.cells + key % Self.cells,
                              difference: difference, weight: weight))
        }
    }

    func solve(global: [SIMD3<Float>], isCancelled: () -> Bool) throws -> [BeamTextureGainField?] {
        var fields = [BeamTextureGainField?](repeating: nil, count: global.count)
        guard !links.isEmpty else { return fields }
        let count = global.count * Self.cells
        var support = [SIMD3<Float>](repeating: .zero, count: count)
        var right = support
        for link in links {
            let frameDifference = global[link.current / Self.cells] - global[link.earlier / Self.cells]
            let residual = link.weight * (link.difference - frameDifference)
            right[link.current] += residual
            right[link.earlier] -= residual
            support[link.current] += link.weight
            support[link.earlier] += link.weight
        }

        // Neighboring knots regularize the correction field; the full-resolution photo
        // is sampled once. Unsupported channels stay at their original, globally balanced value.
        let smooth: Float = 3
        var inverse = [SIMD3<Float>](repeating: .zero, count: count)
        for i in support.indices where support[i].x > 0 {
            let x = i % Self.columns, y = i % Self.cells / Self.columns
            let adjacent = (x > 0 ? 1 : 0) + (x + 1 < Self.columns ? 1 : 0)
                         + (y > 0 ? 1 : 0) + (y + 1 < Self.rows ? 1 : 0)
            for channel in 0..<3 where support[i][channel] > 0 {
                inverse[i][channel] = 1 / (support[i][channel] + 1.25 + Float(adjacent) * smooth)
            }
        }

        var solution = [SIMD3<Float>](repeating: .zero, count: count)
        var next = solution
        for _ in 0..<36 {
            if isCancelled() { throw CancellationError() }
            next = right
            for link in links {
                next[link.current] += link.weight * solution[link.earlier]
                next[link.earlier] += link.weight * solution[link.current]
            }
            var maxChange: Float = 0
            for i in inverse.indices where inverse[i].x > 0 {
                let x = i % Self.columns, y = i % Self.cells / Self.columns
                var neighbors = SIMD3<Float>.zero
                if x > 0 { neighbors += solution[i - 1] }
                if x + 1 < Self.columns { neighbors += solution[i + 1] }
                if y > 0 { neighbors += solution[i - Self.columns] }
                if y + 1 < Self.rows { neighbors += solution[i + Self.columns] }
                let estimate = (next[i] + smooth * neighbors) * inverse[i]
                let change = 0.70 * (estimate - solution[i])
                maxChange = max(maxChange, simd_abs(change).max())
                next[i] = solution[i] + change
            }
            swap(&solution, &next)
            if maxChange < 0.001 { break }
        }

        let limit = SIMD3<Float>(0.65, 0.24, 0.24)
        for frame in global.indices {
            let start = frame * Self.cells
            let field = solution[start..<(start + Self.cells)].map { simd_clamp($0, -limit, limit) }
            guard field.contains(where: { simd_abs($0).max() >= 0.025 }) else { continue }
            fields[frame] = BeamTextureGainField(columns: Self.columns, rows: Self.rows, stops: field)
        }
        return fields
    }
}
