// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Experimental support check for an existing viewer pick. Always return a
/// measured sample, never a point reconstructed at a neighboring pixel's depth.
enum BeamSurfacePicker {
    typealias Observation = BeamObservationIndex.Observation

    struct Ray3D {
        let origin: SIMD3<Float>
        let direction: SIMD3<Float>
        let radius: Float

        init(origin: SIMD3<Float>, direction: SIMD3<Float>, radius: Float) {
            self.origin = origin
            let length = simd_length(direction)
            self.direction = length > 0 && length.isFinite ? direction / length : .zero
            self.radius = radius
        }
    }

    enum PickResult {
        case confirmed(Observation)
        case ambiguous
        case missing
    }

    private struct Candidate {
        let observation: Observation
        let range: Float
        let distance: Float
        let direction: SIMD3<Float>
        let facing: Float

        func tolerance(with other: Candidate) -> Float {
            max(0.006, min(0.02, observation.footprint + other.observation.footprint))
        }

        func separated(from other: Candidate) -> Bool {
            observation.frame != other.observation.frame && simd_dot(direction, other.direction) < 0.999
                && simd_distance(observation.camera, other.observation.camera) >= 0.02
        }

        func outranks(_ other: Candidate) -> Bool {
            if distance != other.distance { return distance < other.distance }
            let confidence = observation.confidence ?? 1
            let previous = other.observation.confidence ?? 1
            if confidence != previous { return confidence > previous }
            if facing != other.facing { return facing > other.facing }
            let a = observation.frame, b = other.observation.frame
            return (a.block, a.frame, observation.pixel.y, observation.pixel.x) <
                (b.block, b.frame, other.observation.pixel.y, other.observation.pixel.x)
        }
    }

    static func pick(ray: Ray3D, samples: [Observation]) -> PickResult {
        guard ray.radius.isFinite, ray.radius > 0, ray.direction != .zero else { return .missing }
        var nearest: Candidate?
        var hits: [Candidate] = []
        for observation in samples {
            let toPoint = observation.position - ray.origin
            let range = simd_dot(toPoint, ray.direction)
            guard range > 0 else { continue }
            let distance = simd_length(toPoint - range * ray.direction)
            guard distance <= min(ray.radius, observation.footprint) else { continue }
            let source = observation.position - observation.camera
            let length = simd_length(source)
            guard length > 0 && length.isFinite else { continue }
            let direction = source / length
            let facing = observation.normal.map { -simd_dot($0, ray.direction) } ?? 0
            let candidate = Candidate(observation: observation, range: range, distance: distance,
                                      direction: direction, facing: facing)
            hits.append(candidate)
            if nearest.map({ $0.range > range }) ?? true { nearest = candidate }
        }
        guard let front = nearest else { return .missing }

        // Never fall through a weak foreground to a better-sampled wall. A
        // competing depth at the cursor requires a different view or closer aim.
        var winner: Candidate?
        for hit in hits {
            guard hit.range - front.range <= front.tolerance(with: hit) else { return checkPlane(hits) }
            guard let normal = hit.observation.normal, hit.facing > 0.15,
                  simd_dot(normal, hit.direction) < -0.15 else { continue }
            if winner.map({ hit.outranks($0) }) ?? true { winner = hit }
        }
        guard let winner, let normal = winner.observation.normal else { return .ambiguous }
        var independentSupport = false
        for hit in hits {
            guard let n = hit.observation.normal else { continue }
            guard simd_dot(n, normal) > 0.75 else { return .ambiguous }
            if hit.facing > 0.15 && simd_dot(n, hit.direction) < -0.15 &&
                hit.separated(from: winner) {
                independentSupport = true
            }
        }
        // Highly oblique re-projections and low confidence require a second,
        // separated camera. Stationary duplicate frames contribute no vote.
        if (winner.observation.confidence == 0 || simd_dot(winner.direction, ray.direction) < 0.7)
            && !independentSupport { return .ambiguous }
        return .confirmed(winner.observation)
    }

    /// Opposite noise extrema on one surface may be farther apart than either
    /// is from its center. Require three independent observations and check
    /// every return against one measured tangent plane, including weak returns.
    /// Never discard an opposing layer as an outlier or bridge a depth break.
    private static func checkPlane(_ hits: [Candidate]) -> PickResult {
        guard hits.count >= 3 else { return .ambiguous }
        let ordered = hits.sorted { $0.range == $1.range ? $0.outranks($1) : $0.range < $1.range }
        for (a, b) in zip(ordered, ordered.dropFirst()) where b.range - a.range > a.tolerance(with: b) {
            return .ambiguous
        }
        let reference = ordered[ordered.count / 2]
        guard let normal = reference.observation.normal, reference.facing > 0.15,
              simd_dot(normal, reference.direction) < -0.15, (reference.observation.confidence ?? 0) > 0 else {
            return .ambiguous
        }
        var independent = [reference]
        for hit in ordered {
            let difference = hit.observation.position - reference.observation.position
            guard abs(simd_dot(normal, difference)) <= reference.tolerance(with: hit) else { return .ambiguous }
            guard let n = hit.observation.normal else { continue }
            guard simd_dot(n, normal) > 0.75 else { return .ambiguous }
            if independent.count < 3, hit.facing > 0.15, simd_dot(n, hit.direction) < -0.15,
               (hit.observation.confidence ?? 0) > 0, independent.allSatisfy({ hit.separated(from: $0) }) {
                independent.append(hit)
            }
        }
        return independent.count == 3 ? .confirmed(reference.observation) : .ambiguous
    }
}

extension BeamObservationIndex {
    /// Limit the search to the surface picked by the renderer. In particular a
    /// missing return on the front layer must not trigger a wider search behind it.
    func pick(ray: BeamSurfacePicker.Ray3D, near point: SIMD3<Float>,
              progress: Progress) throws -> BeamSurfacePicker.PickResult {
        let bounds = Bounds3D(center: point, radius: min(0.08, max(0.035, ray.radius * 3)))
        let limit = simd_dot(point - ray.origin, ray.direction)
        // The same local sensor pixels may have measured the near side of a
        // pipe instead of the renderer's seed on a wall. Keep these returns
        // as occlusion evidence only, without snapping to a different depth.
        let observations = try samples(in: bounds, key: key, progress: progress) { p in
            let delta = p - ray.origin
            let range = simd_dot(delta, ray.direction)
            return range > 0 && range < limit &&
                simd_length_squared(delta - range * ray.direction) <= ray.radius * ray.radius
        }
        guard !progress.isCancelled else { throw CancellationError() }
        let result = BeamSurfacePicker.pick(ray: ray, samples: observations)
        guard !progress.isCancelled else { throw CancellationError() }
        if case .confirmed(let observation) = result, !bounds.contains(observation.position) { return .ambiguous }
        return result
    }
}
