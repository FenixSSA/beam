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

/// Explicit annotations only. Geometry always records the observed surface.
struct BeamPipeDiameterInfo: Codable, Equatable {
    enum Surface: String, Codable, CaseIterable { case unknown, insulation, metal }

    var surface: Surface?
    var metalOutsideDiameterMeters: Float?
    var nominalDiameterMeters: Float?

    var isEmpty: Bool { surface == nil && metalOutsideDiameterMeters == nil && nominalDiameterMeters == nil }
    var isValid: Bool {
        [metalOutsideDiameterMeters, nominalDiameterMeters].allSatisfy { value in
            value.map { $0.isFinite && $0 > 0 } ?? true
        }
    }
}

/// Fits a straight cylindrical surface near a point picked on the saved model.
enum BeamPipeFitter {
    /// Optional, single-use probe. Owned by the worker until dispatch back
    /// to the UI. All stage durations are exclusive, including smoothing in
    /// repeated fits for view exclusion and neighboring sections.
    final class SectionTiming {
        enum Stage: String, CaseIterable {
            case read, normals, smoothing, axis, section, diagnostics, validation
        }

        let id = UUID()
        private let touchedAt: TimeInterval
        private let requestedAt = ProcessInfo.processInfo.systemUptime
        private let replacing: Bool
        private var startedAt: TimeInterval = 0
        private var endedAt: TimeInterval = 0
        private var readyAt: TimeInterval?
        private var current: Stage = .read
        private var last: TimeInterval = 0
        private var elapsed: [Stage: TimeInterval] = [:]
        private var outcome = "incomplete"
        private var geometry: [String: Any] = [:]
        var version = 0
        var scannedFrames = 0
        var depthFrames = 0
        var sampleCount = 0
        fileprivate var smoothingCalls = 0

        init(touchedAt: TimeInterval = ProcessInfo.processInfo.systemUptime, replacing: Bool = false) {
            self.touchedAt = touchedAt
            self.replacing = replacing
        }

        func start(version: Int) {
            self.version = version
            startedAt = ProcessInfo.processInfo.systemUptime
            last = startedAt
        }

        @discardableResult
        func enter(_ stage: Stage) -> Stage {
            let now = ProcessInfo.processInfo.systemUptime
            let previous = current
            elapsed[previous, default: 0] += now - last
            last = now
            current = stage
            return previous
        }

        func finish(_ outcome: String, result: Section?, at seed: SIMD3<Float>) {
            enter(.validation)
            endedAt = last
            self.outcome = outcome
            if let result {
                let offset = result.center - seed
                geometry = ["diameter_m": result.diameter, "axis": [result.axis.x, result.axis.y, result.axis.z],
                            "center_offset_m": [offset.x, offset.y, offset.z],
                            "groups": result.evidence?.groupCount ?? 0]
            }
        }

        var presentation: (id: UUID, touchedAt: TimeInterval, readyAt: TimeInterval) {
            let now = ProcessInfo.processInfo.systemUptime
            readyAt = now
            return (id, touchedAt, now)
        }

        var fields: [String: Any] {
            var data = geometry
            data["section_id"] = id.uuidString
            data["version"] = version
            data["replacing"] = replacing
            data["outcome"] = outcome
            data["scanned_frames"] = scannedFrames
            data["depth_frames"] = depthFrames
            data["samples"] = sampleCount
            data["smoothing_calls"] = smoothingCalls
            data["pick_ms"] = (requestedAt - touchedAt) * 1000
            data["queue_ms"] = (startedAt - requestedAt) * 1000
            data["compute_ms"] = (endedAt - startedAt) * 1000
            for stage in Stage.allCases { data[stage.rawValue + "_ms"] = (elapsed[stage] ?? 0) * 1000 }
            if let readyAt {
                data["ui_ms"] = (readyAt - endedAt) * 1000
                data["touch_to_ready_ms"] = (readyAt - touchedAt) * 1000
            }
            return data
        }
    }

    struct Sample {
        let position: SIMD3<Float>
        let normal: SIMD3<Float>
    }

    struct Fit: Codable {
        let start: SIMD3<Float>
        let end: SIMD3<Float>
        let outsideDiameter: Float
        let radialRMSError: Float
        let angularCoverageDegrees: Float

        var length: Float { simd_distance(start, end) }
    }

    struct SectionEvidence {
        let angularCoverageDegrees: Float
        let groupCount: Int
        /// Range, in meters, of leave-one-view-out diameter estimates.
        /// Missing when any of the reduced sets cannot support a local fit.
        let diameterSpread: Float?
        let nearFitting: Bool
        let needsOppositeSide: Bool
    }

    struct Section: Codable {
        let center: SIMD3<Float>
        let axis: SIMD3<Float>
        let radius: Float
        var diameterInfo: BeamPipeDiameterInfo?
        // Diagnostics describe the specific selection and depth filter used for this measurement.
        var evidence: SectionEvidence? = nil
        private enum CodingKeys: String, CodingKey { case center, axis, radius, diameterInfo }

        var diameter: Float { 2 * radius }
        var circumference: Float { .pi * diameter }

        var isValid: Bool {
            [center.x, center.y, center.z, axis.x, axis.y, axis.z].allSatisfy(\.isFinite)
                && abs(simd_length_squared(axis) - 1) < 0.001
                && BeamPipeFitter.radiusRange.contains(radius)
                && (diameterInfo.map { !$0.isEmpty && $0.isValid } ?? true)
        }

        var outline: [SIMD3<Float>] {
            let up = abs(axis.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let u = simd_normalize(simd_cross(axis, up))
            let v = simd_cross(axis, u)
            return (0..<64).map { index in
                let angle = Float(index) * .pi / 32
                return center + radius * (cos(angle) * u + sin(angle) * v)
            }
        }
    }

    /// Keep a bounded sample set per view before combining the depth frames.
    /// Coverage counts camera baselines, not the number of repeated frames.
    struct SectionViews {
        private struct View {
            let camera: SIMD3<Float>
            let direction: SIMD3<Float>
            var points: Neighborhood
        }
        private let seed: SIMD3<Float>
        private var views: [View] = []
        private var current: Int?
        private(set) var truncated = false

        init(near seed: SIMD3<Float>) { self.seed = seed }

        private static func sameView(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
            simd_distance_squared(a, b) < 0.12 * 0.12 ||
                simd_dot(simd_normalize(a), simd_normalize(b)) >= cos(Float.pi / 9)
        }

        mutating func beginFrame(from camera: SIMD3<Float>) {
            current = nil
            let ray = camera - seed
            guard simd_length_squared(ray).isFinite, simd_length_squared(ray) > 0 else { return }
            if let index = views.firstIndex(where: { Self.sameView(ray, $0.direction) }) {
                current = index
                return
            }
            guard views.count < 20 else { truncated = true; return }
            current = views.count
            views.append(View(camera: camera, direction: ray, points: Neighborhood(near: seed)))
        }

        mutating func insert(_ sample: Sample) {
            if let current { views[current].points.insert(sample) }
        }

        /// Collapse motion along the pipe and ignore views with no support in
        /// the selected slab. A frame looking only at the wall cannot add a view.
        fileprivate func groups(for section: Section) -> [[Sample]] {
            var directions: [SIMD3<Float>] = []
            var groups: [[Sample]] = []
            for view in views {
                let ray = view.camera - section.center
                let radial = ray - section.axis * simd_dot(ray, section.axis)
                guard simd_length(radial) > section.radius else { continue }
                let slab = view.points.samples.filter { abs(simd_dot($0.position - seed, section.axis)) <= 0.024 }
                // A plane tangent to the cylinder may supply many points with
                // small radial residuals. Require the outward normals to turn.
                let tangent = simd_normalize(simd_cross(section.axis, radial))
                let support = slab.compactMap { sample -> Float? in
                    let delta = sample.position - section.center
                    let offset = delta - section.axis * simd_dot(delta, section.axis)
                    let radius = simd_length(offset)
                    let normal = simd_normalize(sample.normal)
                    let alignment = simd_dot(normal, offset)
                    guard abs(radius - section.radius) <= radialTolerance(section.radius),
                          abs(alignment) >= 0.93 * radius, abs(simd_dot(normal, section.axis)) < 0.27 else { return nil }
                    return simd_dot(alignment >= 0 ? normal : -normal, tangent)
                }
                guard support.count >= 8, let low = support.min(), let high = support.max(), high - low >= 0.50 else {
                    continue
                }
                if let index = directions.firstIndex(where: { Self.sameView(radial, $0) }) {
                    groups[index].append(contentsOf: slab)
                } else {
                    directions.append(radial)
                    groups.append(slab)
                }
            }
            return groups
        }
    }

    /// Keeps one spatially distributed set of nearby vertices, independent of total scan size.
    struct Neighborhood {
        static let radius: Float = 0.65
        private let seed: SIMD3<Float>
        private var bins = [Sample?](repeating: nil, count: 4096)

        init(near seed: SIMD3<Float>) {
            self.seed = seed
        }

        mutating func insert(_ sample: Sample) {
            let offset = sample.position - seed
            let distanceSquared = simd_length_squared(offset)
            guard distanceSquared.isFinite, distanceSquared <= Self.radius * Self.radius,
                  simd_length_squared(sample.normal) > 0.01 else { return }
            let x = Int((offset.x / 0.012).rounded(.down))
            let y = Int((offset.y / 0.012).rounded(.down))
            let z = Int((offset.z / 0.012).rounded(.down))
            let key = ((x &* 73856093) ^ (y &* 19349663) ^ (z &* 83492791)) & (bins.count - 1)
            if let previous = bins[key], simd_distance_squared(previous.position, seed) <= distanceSquared { return }
            bins[key] = sample
        }

        var samples: [Sample] { bins.compactMap { $0 } }
    }

    private struct Cylinder {
        let axis: SIMD3<Float>
        let u: SIMD3<Float>
        let v: SIMD3<Float>
        let center: SIMD2<Float>
        let radius: Float

        var radialCenter: SIMD3<Float> { u * center.x + v * center.y }
        func project(_ vector: SIMD3<Float>) -> SIMD2<Float> {
            SIMD2(simd_dot(vector, u), simd_dot(vector, v))
        }
    }

    private struct Inliers {
        let indices: [Int]
        let rms: Float
    }

    private static let minimumSupport = 40
    private static let angularBins = 16
    private static let radiusRange: ClosedRange<Float> = 0.012...0.30

    static func fit(samples: [Sample], near seed: SIMD3<Float>, timing: SectionTiming? = nil) -> Fit? {
        bestFit(samples: samples, near: seed, timing: timing) { cylinder, inliers, samples, anchor in
            result(cylinder: cylinder, inliers: inliers, samples: samples, seed: seed, anchor: anchor)
        }
    }

    /// Kept only while testing an axis translation. Re-selecting inliers after
    /// the shift would hide the disagreement between depth and photo contours.
    struct AxisSupport {
        let fit: Fit
        let points: [SIMD3<Float>]
        let anchor: SIMD3<Float>
        let u: SIMD3<Float>
        let v: SIMD3<Float>

        func translated(by shift: SIMD3<Float>) -> Fit {
            let start = fit.start + shift
            func projected(_ point: SIMD3<Float>) -> SIMD2<Float> {
                SIMD2(simd_dot(point - start, u), simd_dot(point - start, v))
            }
            var squaredError: Float = 0
            var counts = [Int](repeating: 0, count: angularBins)
            for point in points {
                let radial = projected(point)
                let residual = simd_length(radial) - 0.5 * fit.outsideDiameter
                squaredError += residual * residual
                counts[angleBin(radial)] += 1
            }
            let observed = connectedCoverage(counts, from: angleBin(projected(anchor)), minimum: 3)
            return Fit(start: start, end: fit.end + shift, outsideDiameter: fit.outsideDiameter,
                       radialRMSError: sqrt(squaredError / Float(points.count)),
                       angularCoverageDegrees: 360 * Float(observed) / Float(angularBins))
        }
    }

    static func axisSupport(samples: [Sample], near seed: SIMD3<Float>) -> AxisSupport? {
        bestFit(samples: samples, near: seed) { cylinder, inliers, samples, anchor in
            guard let fit = result(cylinder: cylinder, inliers: inliers, samples: samples,
                                   seed: seed, anchor: anchor) else { return nil }
            return AxisSupport(fit: fit, points: inliers.indices.map { samples[$0].position + seed },
                               anchor: anchor.position + seed, u: cylinder.u, v: cylinder.v)
        }
    }

    static func section(samples: [Sample], near seed: SIMD3<Float>, axis direction: SIMD3<Float>,
                        views: SectionViews? = nil, timing: SectionTiming? = nil,
                        isCancelled: () -> Bool = { false }) -> Section? {
        guard !isCancelled(), let fit = localSection(samples: samples, near: seed, axis: direction,
                                                     timing: timing) else { return nil }
        var section = fit.section
        guard let views else { return section }
        timing?.enter(.diagnostics)
        let groups = views.groups(for: section)
        let spread = views.truncated ? nil : diameterSpread(groups, section: section, seed: seed,
                                                          timing: timing, isCancelled: isCancelled)
        let transition = nearFitting(samples, section: section, seed: seed, timing: timing, isCancelled: isCancelled)
        if isCancelled() { return nil }
        let unstable = spread.map { $0 > max(0.006, section.diameter * 0.05) } ?? !views.truncated
        let limited = fit.degrees <= 180 || groups.count < 2 || unstable
        section.evidence = SectionEvidence(angularCoverageDegrees: fit.degrees, groupCount: groups.count,
                                           diameterSpread: spread, nearFitting: transition,
                                           needsOppositeSide: !transition && limited)
        return section
    }

    private static func localSection(samples: [Sample], near seed: SIMD3<Float>,
                                     axis direction: SIMD3<Float>, timing: SectionTiming?) -> (section: Section, degrees: Float)? {
        let length = simd_length(direction)
        guard length.isFinite, length > 0 else { return nil }
        let axis = direction / length
        let slab = samples.filter { abs(simd_dot($0.position - seed, axis)) <= 0.024 }
        return bestFit(samples: slab, near: seed, axis: axis, minimum: 24, timing: timing) { cylinder, inliers, samples, anchor in
            guard let profile = profile(cylinder: cylinder, inliers: inliers, samples: samples,
                                        anchor: anchor, minimum: 24, angularSupport: 2),
                  profile.stations.contains(where: { abs($0.height) <= 0.010 }) else { return nil }
            let section = Section(center: seed + cylinder.radialCenter, axis: axis, radius: cylinder.radius)
            return section.isValid ? (section, 360 * Float(profile.observedBins) / Float(angularBins)) : nil
        }
    }

    private static func diameterSpread(_ groups: [[Sample]], section: Section, seed: SIMD3<Float>,
                                       timing: SectionTiming?, isCancelled: () -> Bool) -> Float? {
        guard groups.count > 1 else { return nil }
        var minimum = Float.infinity
        var maximum: Float = 0
        for skip in groups.indices {
            if isCancelled() { return nil }
            var other = Neighborhood(near: seed)
            for i in groups.indices where i != skip {
                for point in groups[i] { other.insert(point) }
            }
            // The original tap may belong entirely to the omitted view. Re-anchor
            // on the remaining surface, keeping the measured cross-section plane.
            let slab = other.samples
            guard let anchor = slab.min(by: {
                simd_distance_squared($0.position, seed) < simd_distance_squared($1.position, seed)
            }) else { return nil }
            let tap = anchor.position - section.axis * simd_dot(anchor.position - section.center, section.axis)
            guard let next = localSection(samples: slab, near: tap, axis: section.axis, timing: timing)?.section,
                  simd_distance(next.center, section.center) < max(0.008, section.radius * 0.15) else { return nil }
            minimum = min(minimum, next.diameter)
            maximum = max(maximum, next.diameter)
        }
        return maximum - minimum
    }

    /// Compare disjoint slabs on either side of the tap. A gap, a partial arc
    /// or an offset neighbor is insufficient to claim a diameter transition.
    private static func nearFitting(_ samples: [Sample], section: Section, seed: SIMD3<Float>,
                                    timing: SectionTiming?, isCancelled: () -> Bool) -> Bool {
        let spacing = min(0.12, max(0.055, 1.5 * section.radius))
        for distance in [-spacing, spacing] {
            if isCancelled() { return false }
            let center = section.center + section.axis * distance
            let predicted = seed + section.axis * distance
            let near = samples.filter { abs(simd_dot($0.position - center, section.axis)) <= 0.010 }
            guard let anchor = near.min(by: {
                simd_distance_squared($0.position, predicted) < simd_distance_squared($1.position, predicted)
            }), simd_distance(anchor.position, predicted) < max(0.025, 0.5 * section.radius) else { continue }
            let tap = anchor.position - section.axis * simd_dot(anchor.position - center, section.axis)
            guard let next = localSection(samples: samples, near: tap, axis: section.axis, timing: timing)?.section,
                  simd_distance(next.center, center) <= max(0.006, section.radius * 0.10) else { continue }
            if abs(next.diameter - section.diameter) > max(0.006, section.diameter * 0.08) { return true }
        }
        return false
    }

    private static func bestFit<Result>(samples original: [Sample], near seed: SIMD3<Float>,
                                        axis: SIMD3<Float>? = nil, minimum: Int = minimumSupport,
                                        timing: SectionTiming? = nil,
                                        accept: (Cylinder, Inliers, [Sample], Sample) -> Result?) -> Result? {
        let samples = original.compactMap { sample -> Sample? in
            let offset = sample.position - seed
            let length = simd_length(sample.normal)
            guard simd_length_squared(offset) <= Neighborhood.radius * Neighborhood.radius,
                  length.isFinite, length > 0.1 else { return nil }
            return Sample(position: offset, normal: sample.normal / length)
        }
        guard samples.count >= minimum,
              let anchorIndex = samples.indices.min(by: {
                  simd_length_squared(samples[$0].position) < simd_length_squared(samples[$1].position)
              }), simd_length_squared(samples[anchorIndex].position) <= 0.025 * 0.025 else { return nil }
        let anchor = samples[anchorIndex]
        var hypotheses = [Sample?](repeating: nil, count: samples.count)
        func sampleForHypothesis(_ index: Int) -> Sample {
            if let cached = hypotheses[index] { return cached }
            let previous = timing?.enter(.smoothing)
            var sample = smoothedSample(samples[index], in: samples)
            if let previous {
                timing?.smoothingCalls += 1
                timing?.enter(previous)
            }
            if let axis {
                let planar = sample.normal - axis * simd_dot(axis, sample.normal)
                let length = simd_length(planar)
                let normal = length > 0.1 ? planar / length : .zero
                sample = Sample(position: sample.position, normal: normal)
            }
            hypotheses[index] = sample
            return sample
        }

        var best: (fit: Result, score: Float)?
        var random: UInt32 = 0xa531d47b
        func drawIndex() -> Int {
            random ^= random << 13
            random ^= random >> 17
            random ^= random << 5
            return Int(random) % samples.count
        }

        func consider(_ cylinder: Cylinder, inliers: Inliers) {
            guard let anchorError = radialResidual(anchor, from: cylinder),
                  anchorError <= radialTolerance(cylinder.radius) else { return }
            // Ambient geometry can supply more points than the selected pipe.
            let fitError = inliers.rms / 0.003
            let tapError = anchorError / 0.004
            let score = Float(inliers.indices.count) / (1 + fitError * fitError + tapError * tapError)
            guard score > (best?.score ?? 0),
                  let fit = accept(cylinder, inliers, samples, anchor) else { return }
            best = (fit, score)
        }

        for iteration in 0..<768 {
            let first = sampleForHypothesis(iteration.isMultiple(of: 4) ? anchorIndex : drawIndex())
            let second = sampleForHypothesis(drawIndex())
            guard let cylinder = hypothesis(first, second),
                  let anchorError = radialResidual(anchor, from: cylinder),
                  anchorError <= radialTolerance(cylinder.radius) else { continue }
            let inliers = support(for: cylinder, in: samples)
            consider(cylinder, inliers: inliers)
            // Noisy normal pairs can tilt the first axis enough that its support
            // covers only part of the barrel. Refit before imposing the span gates.
            guard inliers.indices.count >= minimum / 2,
                  let refined = refine(cylinder, inliers: inliers, samples: samples, fixedAxis: axis) else { continue }
            consider(refined, inliers: support(for: refined, in: samples))
        }
        return best?.fit
    }

    private static func smoothedSample(_ sample: Sample, in samples: [Sample]) -> Sample {
        let neighborhoodSquared: Float = 0.027 * 0.027
        var sum = sample.normal
        for neighbor in samples {
            let separation = simd_distance_squared(sample.position, neighbor.position)
            guard separation > 0, separation < neighborhoodSquared else { continue }
            let alignment = simd_dot(sample.normal, neighbor.normal)
            guard abs(alignment) >= 0.90 else { continue }
            let weight = 1 - separation / neighborhoodSquared
            sum += neighbor.normal * (alignment >= 0 ? weight : -weight)
        }
        return Sample(position: sample.position, normal: simd_normalize(sum))
    }

    private static func hypothesis(_ a: Sample, _ b: Sample) -> Cylinder? {
        let cross = simd_cross(a.normal, b.normal)
        let separation = simd_length(cross)
        guard separation > 0.30 else { return nil }
        let axis = cross / separation
        let u = a.normal
        let v = simd_cross(axis, u)
        let p = SIMD2(simd_dot(a.position, u), simd_dot(a.position, v))
        let q = SIMD2(simd_dot(b.position, u), simd_dot(b.position, v))
        let otherNormal = SIMD2(simd_dot(b.normal, u), simd_dot(b.normal, v))
        // Intersect the projected normal rays. Their signs may differ across source camera views.
        let delta = q - p
        let shift = delta.x - delta.y * otherNormal.x / otherNormal.y
        let center = p + SIMD2(shift, 0)
        let firstRadius = abs(shift)
        let otherRadius = simd_distance(q, center)
        let radius = (firstRadius + otherRadius) * 0.5
        guard radiusRange.contains(radius), abs(firstRadius - otherRadius) <= radialTolerance(radius) * 2,
              abs(simd_length(center) - radius) <= seedTolerance(radius) else { return nil }
        return Cylinder(axis: axis, u: u, v: v, center: center, radius: radius)
    }

    private static func radialTolerance(_ radius: Float) -> Float {
        max(0.005, min(0.014, radius * 0.10))
    }

    private static func seedTolerance(_ radius: Float) -> Float {
        max(0.012, min(0.028, radius * 0.22))
    }

    private static func radialResidual(_ sample: Sample, from cylinder: Cylinder) -> Float? {
        guard abs(simd_dot(sample.normal, cylinder.axis)) < 0.27 else { return nil }
        let displacement = cylinder.project(sample.position) - cylinder.center
        let radius = simd_length(displacement)
        guard radius > 0,
              abs(simd_dot(cylinder.project(sample.normal), displacement)) >= radius * 0.93 else { return nil }
        return abs(radius - cylinder.radius)
    }

    private static func support(for cylinder: Cylinder, in samples: [Sample]) -> Inliers {
        var indices: [Int] = []
        var squaredError: Float = 0
        let tolerance = radialTolerance(cylinder.radius)
        for (i, sample) in samples.enumerated() {
            guard let error = radialResidual(sample, from: cylinder), error <= tolerance else { continue }
            squaredError += error * error
            indices.append(i)
        }
        return Inliers(indices: indices, rms: sqrt(squaredError / Float(max(indices.count, 1))))
    }

    private struct Profile {
        let observedBins: Int
        var stations: [(height: Float, angularBin: Int)]
    }

    private static func angleBin(_ vector: SIMD2<Float>) -> Int {
        let angle = atan2(vector.y, vector.x)
        return min(angularBins - 1, Int((angle + .pi) / (2 * .pi) * Float(angularBins)))
    }

    private static func profile(cylinder: Cylinder, inliers: Inliers, samples: [Sample],
                                anchor: Sample, minimum: Int, angularSupport: Int) -> Profile? {
        guard inliers.indices.count >= minimum,
              abs(simd_length(cylinder.center) - cylinder.radius) <= seedTolerance(cylinder.radius) else { return nil }
        var angular = [Int](repeating: 0, count: angularBins)
        var normalAngles = [Int](repeating: 0, count: angularBins)
        var stations: [(height: Float, angularBin: Int)] = []
        stations.reserveCapacity(inliers.indices.count)
        for i in inliers.indices {
            let p = samples[i].position
            let radial = cylinder.project(p) - cylinder.center
            let bin = angleBin(radial)
            let normal = cylinder.project(samples[i].normal)
            let outwardNormal = simd_dot(normal, radial) >= 0 ? normal : -normal
            angular[bin] += 1
            normalAngles[angleBin(outwardNormal)] += 1
            stations.append((simd_dot(p, cylinder.axis), bin))
        }
        // A front-side scan may see only a hemisphere. Count one continuous
        // measured arc through the tapped surface and require its normals to turn.
        let anchorRadial = cylinder.project(anchor.position) - cylinder.center
        let anchorNormal = cylinder.project(anchor.normal)
        let outwardAnchor = simd_dot(anchorNormal, anchorRadial) >= 0 ? anchorNormal : -anchorNormal
        let observedBins = connectedCoverage(angular, from: angleBin(anchorRadial), minimum: angularSupport)
        guard observedBins >= 7,
              connectedCoverage(normalAngles, from: angleBin(outwardAnchor), minimum: angularSupport) >= 6 else {
            return nil
        }
        return Profile(observedBins: observedBins, stations: stations)
    }

    private static func result(cylinder: Cylinder, inliers: Inliers, samples: [Sample],
                               seed: SIMD3<Float>, anchor: Sample) -> Fit? {
        guard let profile = profile(cylinder: cylinder, inliers: inliers, samples: samples, anchor: anchor,
                                    minimum: minimumSupport, angularSupport: 3) else { return nil }
        var stations = profile.stations
        stations.sort { $0.height < $1.height }
        let trim = stations.count / 100
        let low = stations[trim].height
        let high = stations[stations.count - 1 - trim].height
        let length = high - low
        guard length >= max(0.12, cylinder.radius * 1.1) else { return nil }
        var longitudinal = [UInt16](repeating: 0, count: 6)
        for station in stations[trim..<(stations.count - trim)] {
            let bin = min(longitudinal.count - 1, Int((station.height - low) / length * Float(longitudinal.count)))
            longitudinal[bin] |= 1 << station.angularBin
        }
        guard longitudinal.filter({ $0.nonzeroBitCount >= 5 }).count >= 5 else { return nil }
        let origin = seed + cylinder.radialCenter
        return Fit(start: origin + low * cylinder.axis, end: origin + high * cylinder.axis,
                   outsideDiameter: 2 * cylinder.radius, radialRMSError: inliers.rms,
                   angularCoverageDegrees: 360 * Float(profile.observedBins) / Float(angularBins))
    }

    private static func connectedCoverage(_ counts: [Int], from bin: Int, minimum: Int) -> Int {
        guard counts[bin] >= minimum else { return 0 }
        var forward = 1
        while forward < angularBins && counts[(bin + forward) % angularBins] >= minimum { forward += 1 }
        var backward = 0
        while forward + backward < angularBins && counts[(bin + angularBins - backward - 1) % angularBins] >= minimum {
            backward += 1
        }
        return forward + backward
    }

    private static func refine(_ cylinder: Cylinder, inliers: Inliers, samples: [Sample],
                               fixedAxis: SIMD3<Float>?) -> Cylinder? {
        var axis = fixedAxis ?? cylinder.axis
        if fixedAxis == nil {
            // The cylinder axis has minimum squared alignment with all radial normals.
            // Power iteration on I minus their covariance finds that direction.
            var covariance = simd_float3x3()
            for i in inliers.indices {
                let normal = samples[i].normal
                covariance += simd_float3x3(columns: (normal * normal.x, normal * normal.y, normal * normal.z))
            }
            let perpendicular = matrix_identity_float3x3 - covariance * (1 / Float(inliers.indices.count))
            for _ in 0..<12 {
                let next = perpendicular * axis
                guard simd_length_squared(next) > 0.01 else { return nil }
                axis = simd_normalize(next)
            }
        }
        let u = simd_normalize(cylinder.u - simd_dot(cylinder.u, axis) * axis)
        let v = simd_cross(axis, u)
        // Least-squares circle in the plane normal to the refined axis.
        var lhs = simd_double3x3()
        var rhs = SIMD3<Double>.zero
        for i in inliers.indices {
            let point = samples[i].position
            let x = Double(simd_dot(point, u))
            let y = Double(simd_dot(point, v))
            let row = SIMD3(x, y, 1)
            lhs += simd_double3x3(columns: (row * x, row * y, row))
            rhs -= row * (x * x + y * y)
        }
        guard abs(simd_determinant(lhs)) > 1e-10 else { return nil }
        let parameters = simd_inverse(lhs) * rhs
        let center = SIMD2(Float(-parameters.x / 2), Float(-parameters.y / 2))
        let radius = sqrt(simd_length_squared(center) - Float(parameters.z))
        guard radiusRange.contains(radius) else { return nil }
        return Cylinder(axis: axis, u: u, v: v, center: center, radius: radius)
    }
}
