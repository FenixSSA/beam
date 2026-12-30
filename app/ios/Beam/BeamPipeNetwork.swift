/*
 * Copyright (c) 2026, Beam contributors
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *  * Redistributions of source code must retain the above copyright notice,
 *    this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright notice,
 *    this list of conditions and the following disclaimer in the documentation
 *    and/or other materials provided with the distribution.
 *  * Neither the name of the copyright holder nor the names of its contributors
 *    may be used to endorse or promote products derived from this software without
 *    specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
 * LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */

import Foundation
import simd

/// Frame mapping from the saved scan to right-handed project XYZ (Z up).
struct BeamPipeProjectPlacement: Codable, Equatable {
    var translationMeters: SIMD3<Double> = .zero
    var yawDegrees: Double = 0

    var isValid: Bool {
        [translationMeters.x, translationMeters.y, translationMeters.z, yawDegrees].allSatisfy(\.isFinite)
    }

    func project(_ point: SIMD3<Float>) -> SIMD3<Double> {
        projectDirection(point) + translationMeters
    }

    func projectDirection(_ direction: SIMD3<Float>) -> SIMD3<Double> {
        let yaw = yawDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        let x = Double(direction.x)
        let y = -Double(direction.z)
        return SIMD3(cos(yaw) * x - sin(yaw) * y, sin(yaw) * x + cos(yaw) * y, Double(direction.y))
    }
}

struct BeamPipeNetwork: Codable {
    struct Segment: Codable, Identifiable {
        let id: UUID
        let measurement: BeamPipeFitter.Fit
        var nominalDiameterMeters: Float?
        private(set) var surface: BeamPipeDiameterInfo.Surface?
        private(set) var metalOutsideDiameterMeters: Float?
        var axisOverride: AxisOverride?
        var detectionID: Int?

        var axis: AxisOverride { axisOverride ?? AxisOverride(start: measurement.start, end: measurement.end) }
        var start: SIMD3<Float> { axis.start }
        var end: SIMD3<Float> { axis.end }
        var length: Float { simd_distance(start, end) }

        // Keep the existing nominal field compatible with v2–v5 sidecars.
        var diameterInfo: BeamPipeDiameterInfo? {
            get {
                let info = BeamPipeDiameterInfo(surface: surface, metalOutsideDiameterMeters: metalOutsideDiameterMeters,
                                                nominalDiameterMeters: nominalDiameterMeters)
                return info.isEmpty ? nil : info
            }
            set {
                surface = newValue?.surface
                metalOutsideDiameterMeters = newValue?.metalOutsideDiameterMeters
                nominalDiameterMeters = newValue?.nominalDiameterMeters
            }
        }

        init(id: UUID = UUID(), measurement: BeamPipeFitter.Fit, nominalDiameterMeters: Float? = nil) {
            self.id = id
            self.measurement = measurement
            self.nominalDiameterMeters = nominalDiameterMeters
        }
    }

    struct AxisOverride: Codable {
        let start: SIMD3<Float>
        let end: SIMD3<Float>

        func aligned(parallelTo reference: AxisOverride) -> AxisOverride? {
            let delta = end - start
            let referenceDelta = reference.end - reference.start
            let length = simd_length(delta)
            let referenceLength = simd_length(referenceDelta)
            guard length.isFinite, referenceLength.isFinite, length > 0, referenceLength > 0 else { return nil }
            let direction = referenceDelta / referenceLength
            let alignment = simd_dot(delta / length, direction)
            // A reference should share the run's direction, including a measured slope.
            guard abs(alignment) >= cos(Float.pi / 9) else { return nil }
            let midpoint = start + delta * 0.5
            let half = direction * (alignment >= 0 ? length * 0.5 : -length * 0.5)
            return AxisOverride(start: midpoint - half, end: midpoint + half)
        }
    }

    struct Port: Codable, Hashable {
        enum Location: String, Codable { case start, end, interior }
        let segmentID: UUID
        let location: Location
    }

    struct Joint: Codable, Equatable, Identifiable {
        enum Kind: String, Codable { case elbow, tee, reducer }
        let id: String
        let kind: Kind
        let position: SIMD3<Float>
        let ports: [Port]
        let misalignmentMeters: Float
    }

    struct Equipment: Codable, Identifiable {
        let id: UUID
        let measurement: BeamPipeEquipment
    }

    var segments: [Segment] = []
    private var confirmedEquipment: [Equipment]?

    var equipment: [Equipment] { confirmedEquipment ?? [] }
    var hasGeometry: Bool { !segments.isEmpty || !equipment.isEmpty }
    private(set) var acceptedJoints: [Joint] = []
    var placement = BeamPipeProjectPlacement()
    private(set) var hiddenDetectionIDs: [Int]?
    private(set) var hiddenEquipmentKeys: [String]?

    var usesDetectionEdits: Bool {
        hiddenDetectionIDs != nil || hiddenEquipmentKeys != nil || segments.contains { $0.detectionID != nil }
    }

    var usesSurfaceDetails: Bool {
        segments.contains { $0.surface != nil || $0.metalOutsideDiameterMeters != nil }
    }

    mutating func hideDetection(_ id: Int) {
        hiddenDetectionIDs = Set(hiddenDetectionIDs ?? []).union([id]).sorted()
    }

    mutating func hideEquipment(_ key: String) {
        hiddenEquipmentKeys = Set(hiddenEquipmentKeys ?? []).union([key]).sorted()
    }

    var axes: [BeamPipeFitter.Fit] {
        segments.map { segment in
            BeamPipeFitter.Fit(start: segment.start, end: segment.end,
                               outsideDiameter: segment.measurement.outsideDiameter,
                               radialRMSError: segment.measurement.radialRMSError,
                               angularCoverageDegrees: segment.measurement.angularCoverageDegrees)
        }
    }

    mutating func append(_ measurement: BeamPipeFitter.Fit, projectAxis: AxisOverride? = nil,
                         detectionID: Int? = nil) {
        var segment = Segment(measurement: measurement)
        segment.detectionID = detectionID
        if let projectAxis, Self.validAxis(projectAxis.start, projectAxis.end) {
            segment.axisOverride = projectAxis
        }
        segments.append(segment)
        reconcileAcceptedJoints()
    }

    func containsEquipment(_ measurement: BeamPipeEquipment) -> Bool {
        equipment.contains { $0.measurement.key == measurement.key || $0.measurement.matchesBody(measurement) }
    }

    @discardableResult
    mutating func confirmEquipment(_ measurement: BeamPipeEquipment) -> Bool {
        guard measurement.isValid, !containsEquipment(measurement) else { return false }
        confirmedEquipment = equipment + [Equipment(id: UUID(), measurement: measurement)]
        return true
    }

    mutating func removeEquipment(_ id: UUID) {
        if let box = equipment.first(where: { $0.id == id }) { hideEquipment(box.measurement.key) }
        let kept = equipment.filter { $0.id != id }
        confirmedEquipment = kept.isEmpty ? nil : kept
    }

    mutating func removeSegment(_ id: UUID) {
        if let detection = segments.first(where: { $0.id == id })?.detectionID { hideDetection(detection) }
        segments.removeAll { $0.id == id }
        reconcileAcceptedJoints()
    }

    mutating func removeJoint(_ id: String) {
        acceptedJoints.removeAll { $0.id == id }
    }

    mutating func setNominalDiameter(_ meters: Float?, for id: UUID) {
        guard meters.map({ $0.isFinite && $0 > 0 }) ?? true,
              let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].nominalDiameterMeters = meters
        reconcileAcceptedJoints()
    }

    @discardableResult
    mutating func setDiameterInfo(_ info: BeamPipeDiameterInfo?, for id: UUID) -> Bool {
        guard info?.isValid != false, let index = segments.firstIndex(where: { $0.id == id }) else { return false }
        segments[index].diameterInfo = info
        reconcileAcceptedJoints()
        return true
    }

    @discardableResult
    mutating func setAxis(start: SIMD3<Float>, end: SIMD3<Float>, for id: UUID) -> Bool {
        guard let index = segments.firstIndex(where: { $0.id == id }),
              Self.validAxis(start, end) else { return false }
        segments[index].axisOverride = AxisOverride(start: start, end: end)
        acceptedJoints.removeAll { $0.ports.contains { $0.segmentID == id } }
        reconcileAcceptedJoints()
        return true
    }

    private static func validAxis(_ start: SIMD3<Float>, _ end: SIMD3<Float>) -> Bool {
        let length = simd_distance(start, end)
        return length.isFinite && length > 0
    }

    mutating func reconcileAcceptedJoints() {
        guard !acceptedJoints.isEmpty else { return }
        let candidates = Set(inferredJoints.map(\.id))
        acceptedJoints.removeAll { !candidates.contains($0.id) }
    }

    var proposedJoints: [Joint] {
        inferredJoints.filter { candidate in
            !acceptedJoints.contains { Self.conflicts(candidate, $0) }
        }
    }

    @discardableResult
    mutating func acceptJoint(_ id: String) -> Bool {
        guard let joint = proposedJoints.first(where: { $0.id == id }) else { return false }
        acceptedJoints.append(joint)
        return true
    }

    struct Straightening {
        let axes: [UUID: AxisOverride]
        let maximumShift: Float
    }

    enum StraighteningIssue: Error, Equatable {
        case missingFragments
        case confirmedFitting
        case differentSizes
        case differentDirections
        case overlap
        case longGap
        case offset
    }

    func previewStraightening(_ ids: Set<UUID>) -> Result<Straightening, StraighteningIssue> {
        let selected = segments.filter { ids.contains($0.id) }
        guard selected.count == ids.count, selected.count >= 2,
              selected.allSatisfy({ Self.validAxis($0.start, $0.end) }) else { return .failure(.missingFragments) }
        guard !acceptedJoints.contains(where: { joint in
            joint.ports.filter { ids.contains($0.segmentID) }.count > 1
        }) else { return .failure(.confirmedFitting) }
        let sizes = selected.compactMap(\.nominalDiameterMeters)
        if let first = sizes.first, sizes.contains(where: { abs($0 - first) > 0.0001 }) {
            return .failure(.differentSizes)
        }

        let measured = selected.map { (id: $0.id, start: SIMD3<Double>($0.start), end: SIMD3<Double>($0.end)) }
        let totalLength = measured.reduce(0.0) { $0 + simd_distance($1.start, $1.end) }
        let center = measured.reduce(SIMD3<Double>.zero) {
            $0 + ($1.start + $1.end) * (0.5 * simd_distance($1.start, $1.end) / totalLength)
        }
        // Each fragment contributes in proportion to its length, including its
        // extent around the midpoint. Splitting one straight fragment gives
        // the same best-fit line.
        func outerProduct(_ vector: SIMD3<Double>) -> simd_double3x3 {
            simd_double3x3(columns: (vector * vector.x, vector * vector.y, vector * vector.z))
        }
        var covariance = simd_double3x3()
        for fragment in measured {
            let span = fragment.end - fragment.start
            let middle = (fragment.start + fragment.end) * 0.5 - center
            let weight = simd_length(span) / totalLength
            covariance += (outerProduct(middle) + outerProduct(span) * (1.0 / 12.0)) * weight
        }
        let longest = measured.max { simd_distance($0.start, $0.end) < simd_distance($1.start, $1.end) }!
        var direction = simd_normalize(longest.end - longest.start)
        for _ in 0..<16 {
            let axis = covariance * direction
            let length = simd_length(axis)
            guard length.isFinite, length > 0 else { return .failure(.differentDirections) }
            direction = axis / length
        }

        let directionTolerance = cos(Double.pi / 12)
        struct Station {
            let id: UUID
            var low: Double
            var high: Double
            let forward: Bool
            let direction: SIMD3<Double>
            let nearEnd: SIMD3<Double>
            let farEnd: SIMD3<Double>
        }
        var stations: [Station] = []
        for fragment in measured {
            let axis = simd_normalize(fragment.end - fragment.start)
            guard abs(simd_dot(axis, direction)) >= directionTolerance else { return .failure(.differentDirections) }
            let start = simd_dot(fragment.start - center, direction)
            let end = simd_dot(fragment.end - center, direction)
            let forward = start <= end
            stations.append(Station(id: fragment.id, low: min(start, end), high: max(start, end),
                                    forward: forward, direction: axis,
                                    nearEnd: forward ? fragment.start : fragment.end,
                                    farEnd: forward ? fragment.end : fragment.start))
        }
        stations.sort { $0.low < $1.low }
        let minimumDiameter = selected.map(\.measurement.outsideDiameter).min() ?? 0
        let lateralTolerance = max(0.012, min(0.025, Double(minimumDiameter) * 0.27))
        for i in 1..<stations.count {
            let gap = stations[i].low - stations[i - 1].high
            guard gap >= -0.020 else { return .failure(.overlap) }
            guard gap <= 0.20 else { return .failure(.longGap) }
            guard abs(simd_dot(stations[i - 1].direction, stations[i].direction)) >= directionTolerance else {
                return .failure(.differentDirections)
            }
            let step = stations[i].nearEnd - stations[i - 1].farEnd
            let lateralStep = step - direction * simd_dot(step, direction)
            guard simd_length(lateralStep) <= lateralTolerance else { return .failure(.offset) }
            if gap < 0 {
                // Keep the shared station of two slightly overlapping fragments.
                let boundary = (stations[i - 1].high + stations[i].low) * 0.5
                stations[i - 1].high = boundary
                stations[i].low = boundary
            }
        }
        var axes: [UUID: AxisOverride] = [:]
        for station in stations {
            let low = SIMD3<Float>(center + direction * station.low)
            let high = SIMD3<Float>(center + direction * station.high)
            guard station.high > station.low, Self.validAxis(low, high) else { return .failure(.overlap) }
            axes[station.id] = AxisOverride(start: station.forward ? low : high,
                                            end: station.forward ? high : low)
        }
        var maximumShift: Float = 0
        for fragment in selected {
            guard let axis = axes[fragment.id] else { return .failure(.missingFragments) }
            maximumShift = max(maximumShift, simd_distance(axis.start, fragment.start),
                               simd_distance(axis.end, fragment.end))
        }
        guard maximumShift <= 0.045 else { return .failure(.offset) }
        return .success(Straightening(axes: axes, maximumShift: maximumShift))
    }

    @discardableResult
    mutating func straightenRun(_ ids: Set<UUID>) -> Bool {
        guard case .success(let result) = previewStraightening(ids) else { return false }
        var changed: Set<UUID> = []
        for i in segments.indices {
            let segment = segments[i]
            guard let axis = result.axes[segment.id],
                  simd_distance(axis.start, segment.start) > 0.000_001 ||
                  simd_distance(axis.end, segment.end) > 0.000_001 else { continue }
            segments[i].axisOverride = axis
            changed.insert(segment.id)
        }
        acceptedJoints.removeAll { $0.ports.contains { changed.contains($0.segmentID) } }
        reconcileAcceptedJoints()
        return true
    }

    var isValid: Bool {
        let hiddenIDs = hiddenDetectionIDs ?? [], hiddenKeys = hiddenEquipmentKeys ?? []
        guard hiddenIDs.count <= 4_096, hiddenKeys.count <= 4_096,
              Set(hiddenIDs).count == hiddenIDs.count, hiddenIDs.allSatisfy({ (1...Int(Int32.max)).contains($0) }),
              Set(hiddenKeys).count == hiddenKeys.count, hiddenKeys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 4_096 }),
              placement.isValid, Set(segments.map(\.id)).count == segments.count,
              Set(equipment.map(\.id)).count == equipment.count,
              Set(equipment.map { $0.measurement.key }).count == equipment.count,
              equipment.allSatisfy({ $0.measurement.isValid }),
              segments.allSatisfy({ segment in
                  let fit = segment.measurement
                  let values = [fit.start.x, fit.start.y, fit.start.z, fit.end.x, fit.end.y, fit.end.z,
                                fit.radialRMSError, fit.angularCoverageDegrees, fit.outsideDiameter, fit.length]
                  return (segment.detectionID.map { (1...Int(Int32.max)).contains($0) } ?? true)
                      && Self.validAxis(segment.start, segment.end)
                      && values.allSatisfy(\.isFinite) && fit.length > 0 && fit.outsideDiameter > 0
                      && fit.radialRMSError >= 0 && (0...360).contains(fit.angularCoverageDegrees)
                      && segment.diameterInfo?.isValid != false
              }) else { return false }
        guard !acceptedJoints.isEmpty else { return true }
        let byID = Dictionary(uniqueKeysWithValues: inferredJoints.map { ($0.id, $0) })
        for (index, joint) in acceptedJoints.enumerated() {
            guard let inferred = byID[joint.id], inferred.kind == joint.kind, inferred.ports == joint.ports,
                  simd_distance(inferred.position, joint.position) <= 0.0001,
                  abs(inferred.misalignmentMeters - joint.misalignmentMeters) <= 0.0001,
                  !acceptedJoints[..<index].contains(where: { Self.conflicts(joint, $0) }) else { return false }
        }
        return true
    }

    private struct Axis {
        let segment: Segment
        var fit: BeamPipeFitter.Fit { segment.measurement }
        var direction: SIMD3<Float> { (segment.end - segment.start) / segment.length }
        var start: SIMD3<Float> { segment.start }
        var end: SIMD3<Float> { segment.end }
        var length: Float { segment.length }
        var radius: Float { fit.outsideDiameter * 0.5 }

        func endpoint(_ location: Port.Location) -> Endpoint {
            let start = location == .start
            return Endpoint(point: start ? self.start : end, outward: start ? -direction : direction,
                            port: Port(segmentID: segment.id, location: location))
        }

        var endpoints: [Endpoint] { [endpoint(.start), endpoint(.end)] }
    }

    private struct Endpoint {
        let point: SIMD3<Float>
        let outward: SIMD3<Float>
        let port: Port
    }

    private var inferredJoints: [Joint] {
        let axes = segments.filter {
            $0.length.isFinite && $0.length >= 0.04
                && $0.measurement.outsideDiameter.isFinite && $0.measurement.outsideDiameter > 0
                && $0.measurement.angularCoverageDegrees >= 110
                && $0.measurement.radialRMSError <= 0.012
        }.sorted { $0.id.uuidString < $1.id.uuidString }.map { Axis(segment: $0) }
        // Include low-confidence axes when looking for nearby obstructions.
        let collisionAxes = segments.filter {
            $0.length.isFinite && $0.length > 0
                && $0.measurement.outsideDiameter.isFinite && $0.measurement.outsideDiameter > 0
        }.map { Axis(segment: $0) }
        var joints: [Joint] = []
        for (index, a) in axes.enumerated() {
            for b in axes.dropFirst(index + 1) {
                for endA in a.endpoints {
                    for endB in b.endpoints {
                        if let joint = Self.endJoint(a, endA, b, endB) { joints.append(joint) }
                    }
                    if let joint = Self.tee(run: b, branch: a, end: endA) { joints.append(joint) }
                }
                for endB in b.endpoints {
                    if let joint = Self.tee(run: a, branch: b, end: endB) { joints.append(joint) }
                }
            }
        }
        return joints.filter { joint in
            !collisionAxes.contains { axis in
                guard !joint.ports.contains(where: { $0.segmentID == axis.segment.id }) else { return false }
                let t = simd_clamp(simd_dot(joint.position - axis.start, axis.direction), 0, axis.length)
                return simd_distance(axis.start + t * axis.direction, joint.position) < axis.radius
            }
        }.sorted {
            $0.misalignmentMeters == $1.misalignmentMeters ? $0.id < $1.id : $0.misalignmentMeters < $1.misalignmentMeters
        }
    }

    private static func conflicts(_ a: Joint, _ b: Joint) -> Bool {
        if a.id == b.id { return true }
        return a.ports.contains { port in
            guard b.ports.contains(port) else { return false }
            return port.location != .interior || simd_distance(a.position, b.position) < 0.04
        }
    }

    private static func diameterMatches(_ a: Axis, _ b: Axis) -> Bool {
        if let lhs = a.segment.nominalDiameterMeters, let rhs = b.segment.nominalDiameterMeters {
            return abs(lhs - rhs) < 0.0001
        }
        let measuredA = a.fit.outsideDiameter
        let measuredB = b.fit.outsideDiameter
        return abs(measuredA - measuredB) <= max(0.004, max(measuredA, measuredB) * 0.08)
    }

    private static func radialTolerance(_ a: Axis, _ b: Axis) -> Float {
        min(0.025, max(0.008, 3 * max(a.fit.radialRMSError, b.fit.radialRMSError)))
    }

    private static func makeJoint(_ kind: Joint.Kind, _ ports: [Port], _ position: SIMD3<Float>,
                                  _ miss: Float) -> Joint {
        let keys = ports.map { $0.segmentID.uuidString.lowercased() + "." + $0.location.rawValue }
        return Joint(id: ([kind.rawValue] + keys).joined(separator: "/"), kind: kind, position: position,
                     ports: ports, misalignmentMeters: miss)
    }

    private static func endJoint(_ a: Axis, _ endA: Endpoint, _ b: Axis, _ endB: Endpoint) -> Joint? {
        let delta = endB.point - endA.point
        let diameter = max(a.fit.outsideDiameter, b.fit.outsideDiameter)
        let reach = min(0.30, max(0.04, 1.5 * diameter))
        let crossTolerance = radialTolerance(a, b)
        let cosine = simd_dot(endA.outward, endB.outward)
        guard simd_length(delta) <= 2 * reach else { return nil }

        if cosine < -0.996, !diameterMatches(a, b) {
            let gap = simd_dot(delta, endA.outward)
            let miss = simd_length(delta - gap * endA.outward)
            guard gap >= -crossTolerance, gap <= reach, simd_dot(-delta, endB.outward) >= -crossTolerance,
                  miss <= crossTolerance else { return nil }
            return makeJoint(.reducer, [endA.port, endB.port], (endA.point + endB.point) * 0.5, miss)
        }

        // Require outward rays with a useful bend, so incidental nearby parallel pipes cannot form elbows.
        guard diameterMatches(a, b), (-0.94...0.087).contains(cosine) else { return nil }
        let alongA = simd_dot(delta, endA.outward)
        let alongB = simd_dot(delta, endB.outward)
        let denominator = 1 - cosine * cosine
        let t = (alongA - cosine * alongB) / denominator
        let u = (cosine * alongA - alongB) / denominator
        guard (-crossTolerance...reach).contains(t), (-crossTolerance...reach).contains(u) else { return nil }
        let first = endA.point + t * endA.outward
        let second = endB.point + u * endB.outward
        let miss = simd_distance(first, second)
        guard miss <= crossTolerance else { return nil }
        return makeJoint(.elbow, [endA.port, endB.port], (first + second) * 0.5, miss)
    }

    private static func tee(run: Axis, branch: Axis, end: Endpoint) -> Joint? {
        let runSize: Float
        let comparableBranch: Float
        if let nominalRun = run.segment.nominalDiameterMeters, let nominalBranch = branch.segment.nominalDiameterMeters {
            runSize = nominalRun
            comparableBranch = nominalBranch
        } else {
            runSize = run.fit.outsideDiameter
            comparableBranch = branch.fit.outsideDiameter
        }
        let cosine = simd_dot(run.direction, end.outward)
        guard abs(cosine) <= 0.17, comparableBranch <= runSize * 1.08 else { return nil }
        let delta = run.start - end.point
        let alongEnd = simd_dot(delta, end.outward)
        let alongRun = simd_dot(delta, run.direction)
        let denominator = 1 - cosine * cosine
        let travel = (alongEnd - cosine * alongRun) / denominator
        let offset = (cosine * alongEnd - alongRun) / denominator
        let tolerance = radialTolerance(run, branch)
        let endClearance = max(0.02, branch.radius, run.radius)
        guard offset >= endClearance, offset <= run.length - endClearance,
              travel >= -tolerance, travel <= min(0.30, max(0.04, run.radius + branch.radius * 2)) else { return nil }
        let center = run.start + offset * run.direction
        let miss = simd_distance(center, end.point + travel * end.outward)
        guard miss <= tolerance else { return nil }
        let runPort = Port(segmentID: run.segment.id, location: .interior)
        return makeJoint(.tee, [runPort, end.port], center, miss)
    }
}
