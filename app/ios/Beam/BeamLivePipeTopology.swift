// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Recognizes and retains suggestions in measured scan coordinates.
struct BeamLivePipeTopology {
    struct Port: Codable, Hashable {
        let trackID: Int
        let location: BeamPipeNetwork.Port.Location
    }

    struct Joint: Codable {
        enum Kind: String, Codable { case elbow, tee }
        let kind: Kind
        let ports: [Port]
        let position: SIMD3<Float>

        var key: String {
            ([kind.rawValue] + ports.map { "\($0.trackID).\($0.location.rawValue)" }).joined(separator: "/")
        }

        var isValid: Bool {
            position.x.isFinite && position.y.isFinite && position.z.isFinite
                && ports.count == 2 && ports.allSatisfy { $0.trackID > 0 }
                && ports[0].trackID != ports[1].trackID
                && ports[1].location != .interior
                && ((ports[0].location == .interior) == (kind == .tee))
        }

        private func endpoint(_ port: Port, in measured: [Int: BeamPipeFitter.Fit]) -> SIMD3<Float>? {
            guard let fit = measured[port.trackID] else { return nil }
            return port.location == .start ? fit.start : fit.end
        }

        func path(in measured: [Int: BeamPipeFitter.Fit], forEvidence: Bool = false) -> Path? {
            guard isValid, let branchEnd = endpoint(ports[1], in: measured), let branch = measured[ports[1].trackID],
                  let run = measured[ports[0].trackID] else { return nil }
            switch kind {
            case .elbow:
                guard let elbowStart = endpoint(ports[0], in: measured),
                      simd_distance(elbowStart, branchEnd) >= 0.025 else { return nil }
                return Path(start: elbowStart, control: position, end: branchEnd,
                            radius: (run.outsideDiameter + branch.outsideDiameter) * 0.25)
            case .tee:
                let outward = simd_normalize(branch.end - branch.start) * (ports[1].location == .end ? 1 : -1)
                if forEvidence {
                    let end = position - outward * (run.outsideDiameter * 0.5)
                    let distance = max(simd_dot(end - branchEnd, outward), min(0.045, branch.outsideDiameter * 0.6))
                    return Path(start: end - outward * distance, control: nil, end: end,
                                radius: branch.outsideDiameter * 0.5)
                }
                guard simd_distance_squared(branchEnd, position) > 0.000_001 else { return nil }
                return Path(start: branchEnd, control: nil, end: position, radius: branch.outsideDiameter * 0.5)
            }
        }
    }

    struct Path {
        let start: SIMD3<Float>
        let control: SIMD3<Float>?
        let end: SIMD3<Float>
        let radius: Float

        func station(_ t: Float) -> (center: SIMD3<Float>, tangent: SIMD3<Float>) {
            if let control {
                let q = 1 - t
                return (q * q * start + 2 * q * t * control + t * t * end,
                        simd_normalize(q * (control - start) + t * (end - control)))
            }
            return (start + t * (end - start), simd_normalize(end - start))
        }
    }

    private struct Evidence {
        var samples = 0
        var firstNormal: SIMD3<Float>?
        var hasArc = false
        var latest = false

        mutating func record(_ radial: SIMD3<Float>, latest: Bool) {
            samples += 1
            self.latest = self.latest || latest
            if let firstNormal {
                if simd_dot(firstNormal, radial) <= 0.91 { hasArc = true }
            } else {
                firstNormal = radial
            }
        }

        var supported: Bool { samples >= 4 && hasArc }
    }

    private var retained: [String: Joint]
    private var previous: [String: Joint] = [:]
    private var contradicted: Set<String> = []

    init(restoring joints: [Joint] = []) {
        retained = Dictionary(uniqueKeysWithValues: joints.map { ($0.key, $0) })
    }

    var joints: [Joint] { retained.values.sorted { $0.key < $1.key } }

    mutating func update(tracks: [BeamLivePipeTracker.Track], equipment: [BeamPipeEquipment],
                         near camera: SIMD3<Float>, observesFreeSpace: (SIMD3<Float>) -> Bool = { _ in false },
                         visitSamples: (_ visit: (BeamPipeFitter.Sample, Bool) -> Void) -> Void) {
        let measured = Dictionary(uniqueKeysWithValues: tracks.filter(\.isConfirmed).map { ($0.id, $0.fit) })
        let occupied = Self.equipmentPorts(equipment)
        let active = measured.filter { _, fit in Self.distanceSquared(camera, to: fit) <= 3.6 * 3.6 }
            .sorted { Self.distanceSquared(camera, to: $0.value) < Self.distanceSquared(camera, to: $1.value) }
        let nearby = Dictionary(uniqueKeysWithValues: active.prefix(64).map { ($0.key, $0.value) })
        let candidates = Self.geometry(from: nearby).filter { joint in
            !joint.ports.contains(where: occupied.contains)
                && simd_distance_squared(joint.position, camera) <= 3.6 * 3.6
        }.sorted { first, second in
            let firstDistance = simd_distance_squared(first.position, camera)
            let secondDistance = simd_distance_squared(second.position, camera)
            return firstDistance == secondDistance ? first.key < second.key : firstDistance < secondDistance
        }
        let current = Dictionary(uniqueKeysWithValues: candidates.map { ($0.key, $0) })
        var currentContradictions: Set<String> = []
        retained = retained.filter { key, joint in
            let plausible: Bool
            if joint.ports.allSatisfy({ nearby[$0.trackID] != nil }),
               simd_distance_squared(joint.position, camera) <= 3.6 * 3.6 {
                plausible = current[key].map { simd_distance($0.position, joint.position) <= 0.035 } ?? false
            } else {
                plausible = Self.isStillPlausible(joint, measured: measured, occupied: occupied)
            }
            guard plausible else { return false }
            guard Self.crossesFreeSpace(joint, measured: measured, observes: observesFreeSpace) else { return true }
            currentContradictions.insert(key)
            return !contradicted.contains(key)
        }
        contradicted = currentContradictions

        var next: [String: Joint] = [:]
        var checked = 0
        for joint in candidates where retained[joint.key] == nil {
            let conflicts = retained.values.contains { Self.conflicts($0, joint) }
                || next.values.contains { Self.conflicts($0, joint) }
            guard !conflicts, let path = joint.path(in: measured, forEvidence: true) else { continue }
            guard checked < 12 else { break }
            checked += 1
            guard !Self.crossesFreeSpace(joint, measured: measured, observes: observesFreeSpace),
                  Self.hasSurfaceSupport(on: path, visitSamples: visitSamples) else { continue }
            if let prior = previous[joint.key], simd_distance(prior.position, joint.position) <= 0.025 {
                retained[joint.key] = joint
            } else {
                next[joint.key] = joint
            }
        }
        previous = next
    }

    static func equipmentPorts(_ equipment: [BeamPipeEquipment]) -> Set<Port> {
        Set(equipment.flatMap { box in
            box.ports.map { Port(trackID: $0.axisID, location: $0.atStart ? .start : .end) }
        })
    }

    private static func geometry(from measured: [Int: BeamPipeFitter.Fit]) -> [Joint] {
        var network = BeamPipeNetwork()
        let ids = measured.keys.sorted()
        let pairs: [(UUID, Int)] = ids.map { id in
            let tail = UInt32(truncatingIfNeeded: id)
            let uuid = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                  UInt8(truncatingIfNeeded: tail >> 24), UInt8(truncatingIfNeeded: tail >> 16),
                                  UInt8(truncatingIfNeeded: tail >> 8), UInt8(truncatingIfNeeded: tail)))
            return (uuid, id)
        }
        let byUUID = Dictionary(uniqueKeysWithValues: pairs)
        network.segments = pairs.compactMap { uuid, id in
            measured[id].map { BeamPipeNetwork.Segment(id: uuid, measurement: $0) }
        }
        return network.proposedJoints.compactMap { joint in
            guard let kind = Joint.Kind(rawValue: joint.kind.rawValue) else { return nil }
            let ports = joint.ports.compactMap { port in byUUID[port.segmentID].map { Port(trackID: $0, location: port.location) } }
            guard ports.count == joint.ports.count else { return nil }
            return Joint(kind: kind, ports: ports, position: joint.position)
        }
    }

    private static func isStillPlausible(_ joint: Joint, measured: [Int: BeamPipeFitter.Fit],
                                         occupied: Set<Port>) -> Bool {
        guard joint.isValid, !joint.ports.contains(where: occupied.contains) else { return false }
        var parts: [Int: BeamPipeFitter.Fit] = [:]
        for port in joint.ports {
            guard let fit = measured[port.trackID] else { return false }
            parts[port.trackID] = fit
        }
        return geometry(from: parts).contains {
            $0.key == joint.key && simd_distance($0.position, joint.position) <= 0.035
        }
    }

    private static func conflicts(_ a: Joint, _ b: Joint) -> Bool {
        a.ports.contains { port in
            b.ports.contains(port)
                && (port.location != .interior || simd_distance(a.position, b.position) < 0.06)
        }
    }

    private static func distanceSquared(_ point: SIMD3<Float>, to fit: BeamPipeFitter.Fit) -> Float {
        let delta = fit.end - fit.start
        let fraction = simd_clamp(simd_dot(point - fit.start, delta) / simd_length_squared(delta), 0, 1)
        return simd_distance_squared(point, fit.start + fraction * delta)
    }

    private static func crossesFreeSpace(_ joint: Joint, measured: [Int: BeamPipeFitter.Fit],
                                         observes: (SIMD3<Float>) -> Bool) -> Bool {
        guard let path = joint.path(in: measured) else { return false }
        let stations: [Float] = joint.kind == .tee ? [0.25, 0.60, 1] : [0.25, 0.50, 0.75]
        return stations.contains { observes(path.station($0).center) }
    }

    static func observesFreeSpace(at point: SIMD3<Float>, depth: BeamDepthPixels,
                                  geometry: BeamLiDARGeometry) -> Bool {
        guard let confidence = depth.confidence else { return false }
        let camera = simd_inverse(geometry.cameraToWorld) * SIMD4(point, 1)
        let meters = -camera.z
        guard (0.30...3.6).contains(meters) else { return false }
        let intrinsics = geometry.intrinsics.columns
        let uv = SIMD2((intrinsics.0.x * camera.x / meters + intrinsics.2.x) / Float(geometry.imageSize.x),
                       (intrinsics.2.y - intrinsics.1.y * camera.y / meters) / Float(geometry.imageSize.y))
        guard (0..<1).contains(uv.x), (0..<1).contains(uv.y) else { return false }
        let x = Int(uv.x * Float(depth.width)), y = Int(uv.y * Float(depth.height))
        guard x >= 1, x < depth.width - 1, y >= 1, y < depth.height - 1 else { return false }

        func sample(x: Int, y: Int) -> Float? {
            let level = confidence.row(y).load(fromByteOffset: x, as: UInt8.self)
            let value = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
            return level >= 2 && (0.30...5).contains(value) ? value : nil
        }

        let minimum = meters + max(0.045, meters * 0.025)
        guard let centralDepth = sample(x: x, y: y), centralDepth >= minimum else { return false }
        var valid = 0, beyond = 0
        for row in (y - 1)...(y + 1) {
            for column in (x - 1)...(x + 1) {
                guard let value = sample(x: column, y: row) else { continue }
                valid += 1
                if value >= minimum { beyond += 1 }
            }
        }
        return valid >= 5 && beyond * 5 >= valid * 4
    }

    private static func hasSurfaceSupport(on path: Path,
                                           visitSamples: (_ visit: (BeamPipeFitter.Sample, Bool) -> Void) -> Void) -> Bool {
        let stations = [Float(0.18), 0.34, 0.50, 0.66, 0.82].map { path.station($0) }
        let span = simd_distance(path.start, path.end)
        let axialTolerance = max(0.006, min(0.018, span * 0.12))
        let radialTolerance = max(0.007, min(0.018, path.radius * 0.27))
        let searchLength = span + path.radius + 0.03
        var evidence = [Evidence](repeating: Evidence(), count: stations.count)
        visitSamples { sample, fresh in
            guard simd_distance_squared(sample.position, path.start) <= searchLength * searchLength else { return }
            for (i, station) in stations.enumerated() {
                let offset = sample.position - station.center
                let axial = simd_dot(offset, station.tangent)
                guard abs(axial) <= axialTolerance else { continue }
                let radial = offset - axial * station.tangent
                let distance = simd_length(radial)
                guard distance > 0.001, abs(distance - path.radius) <= radialTolerance,
                      abs(simd_dot(sample.normal, radial)) >= 0.86 * distance else { continue }
                let outward = simd_dot(sample.normal, radial) >= 0 ? sample.normal : -sample.normal
                evidence[i].record(outward, latest: fresh)
            }
        }
        return evidence.first?.supported == true && evidence.last?.supported == true
            && evidence.filter(\.supported).count >= 4
            && evidence[1...3].contains { $0.latest && $0.supported }
    }
}
