// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

struct BeamPipeEquipment: Codable {
    struct Port: Codable {
        let axisID: Int
        let atStart: Bool
        let position: SIMD3<Float>
        let outward: SIMD3<Float>
    }

    let center: SIMD3<Float>
    let along: SIMD3<Float>
    let up: SIMD3<Float>
    let size: SIMD3<Float>
    let ports: [Port]

    var across: SIMD3<Float> { simd_cross(along, up) }

    var corners: [SIMD3<Float>] {
        let half = size * 0.5
        let x = along * half.x, y = up * half.y, z = across * half.z
        return (0..<8).map { index in
            center + (index & 1 == 0 ? -x : x)
                + (index & 2 == 0 ? -y : y) + (index & 4 == 0 ? -z : z)
        }
    }

    var key: String {
        ports.map { "\($0.axisID):\($0.atStart)" }.sorted().joined(separator: "/")
    }

    func matchesBody(_ other: Self) -> Bool {
        simd_distance(center, other.center) <= 0.07 && ports.contains { port in
            other.ports.contains { $0.axisID == port.axisID && $0.atStart == port.atStart }
        }
    }

    var isValid: Bool {
        [center, along, up, size].allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            && abs(simd_length(along) - 1) < 0.001 && abs(simd_length(up) - 1) < 0.001
            && abs(simd_dot(along, up)) < 0.001
            && simd_reduce_min(size) >= 0.02 && simd_reduce_max(size) <= 3
            && !ports.isEmpty && Set(ports.map(\.axisID)).count == ports.count
            && ports.allSatisfy { port in
                port.axisID > 0 && simd_distance(port.position, center).isFinite
                    && simd_distance(port.position, center) <= simd_length(size)
                    && abs(simd_length(port.outward) - 1) < 0.001
            }
    }
}

enum BeamPipeEquipmentDetector {
    struct Axis {
        let id: Int
        let fit: BeamPipeFitter.Fit
    }

    private struct End {
        let axis: Axis
        let atStart: Bool
        var position: SIMD3<Float> { atStart ? axis.fit.start : axis.fit.end }
        var inward: SIMD3<Float> {
            let delta = (axis.fit.end - axis.fit.start) / axis.fit.length
            return atStart ? -delta : delta
        }
    }

    private struct Region {
        let ends: [End]
        let center: SIMD3<Float>
        let along: SIMD3<Float>
        let up: SIMD3<Float>
        let halfSize: SIMD3<Float>

        var basis: simd_float3x3 { simd_float3x3(columns: (along, up, simd_cross(along, up))) }
    }

    private struct Cell {
        var low: SIMD3<Float>
        var high: SIMD3<Float>

        mutating func include(_ point: SIMD3<Float>) {
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
    }

    static func detect(axes: [Axis], near camera: SIMD3<Float>,
                       visitPoints: (_ visit: (SIMD3<Float>) -> Void) -> Void) -> [BeamPipeEquipment] {
        let ends = axes.flatMap { axis in [End(axis: axis, atStart: true), End(axis: axis, atStart: false)] }
            .filter { simd_distance_squared($0.position, camera) <= 3.6 * 3.6 }
            .sorted { simd_distance_squared($0.position, camera) < simd_distance_squared($1.position, camera) }
            .prefix(36)
        var result: [BeamPipeEquipment] = []
        var visited: Set<String> = []
        func test(_ region: Region) {
            guard let box = fit(region, nearbyEnds: Array(ends), visited: &visited, visitPoints: visitPoints) else { return }
            if let existing = result.firstIndex(where: { box.matchesBody($0) }) {
                if box.ports.count > result[existing].ports.count { result[existing] = box }
            } else {
                result.append(box)
            }
        }
        // A gap between opposing axes bounds small elements in a through run particularly well.
        for a in ends {
            for b in ends where a.axis.id < b.axis.id && simd_dot(a.inward, b.inward) <= -0.985 {
                let delta = b.position - a.position
                let gap = simd_dot(delta, a.inward)
                guard (0.025...0.50).contains(gap), simd_length(delta - gap * a.inward) <= 0.024 else { continue }
                let width = max(a.axis.fit.outsideDiameter, b.axis.fit.outsideDiameter)
                let side = min(0.5, max(0.18, width * 1.5))
                test(region(ends: [a, b], center: (a.position + b.position) * 0.5,
                            along: a.inward, halfSize: SIMD3(gap * 0.5 + 0.055, side, side)))
            }
            if visited.count >= 4 { break }
        }
        // Use nearby ends that face a shared patch to find larger bodies, or start from an isolated end.
        for a in ends {
            let front = ends.filter { b in
                guard b.axis.id != a.axis.id, simd_dot(a.inward, b.inward) >= 0.98 else { return false }
                let delta = b.position - a.position
                let depth = simd_dot(delta, a.inward)
                return abs(depth) <= 0.14 && (0.065...0.85).contains(simd_length(delta - depth * a.inward))
            }
            let group = [a] + front
            let midpoint = group.map(\.position).reduce(.zero, +) / Float(group.count)
            let radius = group.map { simd_distance($0.position, midpoint) }.max() ?? 0
            let side = max(0.42, radius + 0.26)
            test(region(ends: group, center: midpoint + a.inward * 0.29, along: a.inward,
                        halfSize: SIMD3(0.48, side, side)))
            if visited.count >= 8 { break }
        }
        return result
    }

    private static func region(ends: [End], center: SIMD3<Float>, along: SIMD3<Float>,
                               halfSize: SIMD3<Float>) -> Region {
        let vertical = SIMD3<Float>(0, 1, 0)
        let reference = abs(simd_dot(along, vertical)) < 0.92 ? vertical : SIMD3<Float>(1, 0, 0)
        let up = simd_normalize(reference - along * simd_dot(along, reference))
        return Region(ends: ends, center: center, along: along, up: up, halfSize: halfSize)
    }

    private static func fit(_ region: Region, nearbyEnds: [End], visited: inout Set<String>,
                            visitPoints: (_ visit: (SIMD3<Float>) -> Void) -> Void) -> BeamPipeEquipment? {
        let key = region.ends.map { "\($0.axis.id):\($0.atStart)" }.sorted().joined(separator: "/")
        guard visited.count < 8, visited.insert(key).inserted else { return nil }
        let basis = region.basis
        let inverse = basis.transpose
        let localEnds = region.ends.map { inverse * ($0.position - region.center) }
        let inLine = region.ends.count == 2 && simd_dot(region.ends[0].inward, region.ends[1].inward) < 0
        let minPort = localEnds.map(\.x).min() ?? 0
        let maxPort = localEnds.map(\.x).max() ?? 0
        let maxDiameter = region.ends.map { $0.axis.fit.outsideDiameter }.max() ?? 0
        let step: Float = 0.022
        let pipeIDs = Set(nearbyEnds.map { $0.axis.id })
        let nearbyAxes = pipeIDs.compactMap { id in
            nearbyEnds.first { $0.axis.id == id }?.axis.fit
        }.compactMap { fit -> (start: SIMD3<Float>, direction: SIMD3<Float>, length: Float, radius: Float)? in
            let start = inverse * (fit.start - region.center)
            let end = inverse * (fit.end - region.center)
            guard simd_reduce_min(region.halfSize - simd_min(start, end)) > -0.08,
                  simd_reduce_min(simd_max(start, end) + region.halfSize) > -0.08 else { return nil }
            return (start, (end - start) / fit.length, fit.length, 0.58 * fit.outsideDiameter)
        }
        var cells: [SIMD3<Int32>: Cell] = [:]
        visitPoints { point in
            let p = inverse * (point - region.center)
            guard abs(p.x) < region.halfSize.x, abs(p.y) < region.halfSize.y, abs(p.z) < region.halfSize.z else { return }
            if inLine {
                guard p.x >= minPort - 0.019, p.x <= maxPort + 0.019 else { return }
            } else {
                guard p.x >= minPort - 0.035 else { return }
            }
            if nearbyAxes.contains(where: { pipe in
                let offset = p - pipe.start
                let length = simd_dot(offset, pipe.direction)
                return length >= -0.018 && length <= pipe.length + 0.018
                    && simd_length_squared(offset - length * pipe.direction) < pipe.radius * pipe.radius
            }) { return }

            let id = SIMD3<Int32>(Int32(floor(p.x / step)), Int32(floor(p.y / step)), Int32(floor(p.z / step)))
            cells[id, default: Cell(low: p, high: p)].include(p)
        }
        // Connected occupied cells provide the casing envelope. Components touching the crop are incomplete.
        var best: (count: Int, box: BeamPipeEquipment)?
        while let start = cells.first?.key, let first = cells.removeValue(forKey: start) {
            var bounds = first
            var frontier = [start]
            var index = 0
            while index < frontier.count {
                let cell = frontier[index]
                index += 1
                for x: Int32 in -1...1 {
                    for y: Int32 in -1...1 {
                        for z: Int32 in -1...1 {
                            let neighbor = cell &+ SIMD3<Int32>(x, y, z)
                            if let samples = cells.removeValue(forKey: neighbor) {
                                bounds.include(samples.low)
                                bounds.include(samples.high)
                                frontier.append(neighbor)
                            }
                        }
                    }
                }
            }
            guard frontier.count >= 20, frontier.count > (best?.count ?? 0),
                  let box = equipment(bounds, in: region, nearbyEnds: nearbyEnds, maxDiameter: maxDiameter) else { continue }
            best = (frontier.count, box)
        }
        return best?.box
    }

    private static func equipment(_ bounds: Cell, in region: Region, nearbyEnds: [End],
                                  maxDiameter: Float) -> BeamPipeEquipment? {
        let size = bounds.high - bounds.low
        let inLine = region.ends.count == 2 && simd_dot(region.ends[0].inward, region.ends[1].inward) < 0
        let acrossMinimum = max(maxDiameter * 1.18, inLine ? 0.07 : 0.10)
        let cutoff = region.halfSize - SIMD3(repeating: 0.015)
        guard size.x >= (inLine ? 0.03 : 0.055), min(size.y, size.z) >= acrossMinimum,
              simd_reduce_min(cutoff - bounds.high) > 0,
              simd_reduce_min(bounds.low + cutoff) > 0 else { return nil }

        let basis = region.basis
        let inverse = basis.transpose
        func intersection(for end: End) -> (distance: Float, port: BeamPipeEquipment.Port)? {
            let point = inverse * (end.position - region.center)
            let direction = inverse * end.inward
            var nearest: (distance: Float, landing: SIMD3<Float>)?
            for axis in 0..<3 where abs(direction[axis]) >= 0.40 {
                let edge = direction[axis] > 0 ? bounds.low[axis] : bounds.high[axis]
                let t = (edge - point[axis]) / direction[axis]
                let landing = point + direction * t
                let margin = SIMD3<Float>(repeating: 0.012)
                guard abs(t) <= 0.09, abs(t) < (nearest?.distance ?? .infinity),
                      simd_reduce_min(landing - bounds.low + margin) >= 0,
                      simd_reduce_min(bounds.high - landing + margin) >= 0 else { continue }
                nearest = (abs(t), landing)
            }
            guard let nearest else { return nil }
            let port = BeamPipeEquipment.Port(axisID: end.axis.id, atStart: end.atStart,
                position: region.center + basis * nearest.landing, outward: -end.inward)
            return (nearest.distance, port)
        }

        var ports: [BeamPipeEquipment.Port] = []
        var seen: Set<Int> = []
        for end in region.ends {
            // Only the seed has to reach the casing. Neighboring pipes can pass around it.
            if let match = intersection(for: end), seen.insert(end.axis.id).inserted { ports.append(match.port) }
        }
        guard seen.contains(region.ends[0].axis.id), !inLine || ports.count == 2 else { return nil }
        for match in nearbyEnds.compactMap(intersection).sorted(by: { $0.distance < $1.distance }) {
            if seen.insert(match.port.axisID).inserted { ports.append(match.port) }
        }
        let center = region.center + basis * ((bounds.low + bounds.high) * 0.5)
        let box = BeamPipeEquipment(center: center, along: region.along, up: region.up, size: size, ports: ports)
        return box.isValid ? box : nil
    }
}
