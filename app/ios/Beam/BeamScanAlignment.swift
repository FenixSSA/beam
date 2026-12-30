// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

enum BeamScanAlignment {
    /// Keep gravity and scale fixed, while preserving the matched position of the live camera.
    static func gravityAligned(_ transform: simd_float4x4, at camera: SIMD4<Float>) -> simd_float4x4? {
        let up = transform.columns.1
        guard up.y >= cos(0.12) else { return nil }
        let x = transform.columns.0, z = transform.columns.2
        let yaw = atan2(z.x - x.z, x.x + z.z)
        guard yaw.isFinite else { return nil }
        var result = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
        result.columns.3 += transform * camera - result * camera
        return result
    }

    static func registrationsAgree(_ a: simd_float4x4, _ b: simd_float4x4, at camera: SIMD4<Float>) -> Bool {
        simd_distance(a * camera, b * camera) <= 0.10
            && simd_dot(a.columns.0, b.columns.0) >= cos(0.07)
    }
}

/// Keeps the recording and the coverage overlay on the same trusted coordinate frame.
struct BeamCaptureTracking {
    private(set) var requiresVerification: Bool
    private(set) var revision = 0
    private var hasAcceptedFrame = false
    private var stableSince: TimeInterval?
    private var lastNormal: (time: TimeInterval, pose: simd_float4x4)?
    private var previousEvidence: AlignmentEvidence?

    struct AlignmentEvidence {
        let timestamp: TimeInterval
        let revision: Int
        let archiveFromSession: simd_float4x4
        let camera: SIMD4<Float>
        let depthConfirmed: Bool
    }

    init(requiresVerification: Bool = false) {
        self.requiresVerification = requiresVerification
    }

    var canVerify: Bool {
        guard let stableSince, let lastNormal else { return false }
        return lastNormal.time - stableSince >= 0.35
    }

    var isReady: Bool { canVerify && !requiresVerification }

    mutating func acceptedRecordingFrame() { hasAcceptedFrame = true }

    mutating func observe(at time: TimeInterval, pose: simd_float4x4, normal: Bool,
                          anchored: Bool, relocalizing: Bool = false) {
        let hasAnchor = anchored || hasAcceptedFrame
        guard time.isFinite, normal, Self.isFinite(pose) else {
            if stableSince != nil { invalidateSamples() }
            if hasAnchor { requiresVerification = true }
            return
        }
        if let lastNormal {
            let gap = time - lastNormal.time
            guard gap > 0 else { return }
            if Self.isDiscontinuous(pose, after: lastNormal.pose, gap: gap) {
                invalidateSamples()
                if hasAnchor { requiresVerification = true }
            }
        }
        if stableSince == nil { stableSince = time }
        lastNormal = (time, pose)
    }

    mutating func verifyAlignment(_ sample: AlignmentEvidence) {
        guard requiresVerification, canVerify, sample.revision == revision else { return }
        let transform = sample.archiveFromSession
        guard sample.depthConfirmed, sample.timestamp.isFinite, Self.isFinite(transform),
              simd_distance(transform.columns.1, SIMD4(0, 1, 0, 0)) < 0.001,
              abs(transform.determinant - 1) < 0.001, abs(transform.columns.3.w - 1) < 0.001,
              abs(simd_length(transform.columns.0) - 1) < 0.001,
              abs(simd_length(transform.columns.2) - 1) < 0.001 else {
            previousEvidence = nil
            return
        }
        if let previous = previousEvidence {
            guard sample.timestamp > previous.timestamp else { return }
            if BeamScanAlignment.registrationsAgree(previous.archiveFromSession, transform, at: sample.camera) {
                requiresVerification = false
                previousEvidence = nil
                return
            }
        }
        previousEvidence = sample
    }

    mutating func rejectAlignment() { previousEvidence = nil }

    mutating func restartVerification() {
        requiresVerification = true
        lastNormal = nil
        invalidateSamples()
    }

    private mutating func invalidateSamples() {
        stableSince = nil
        previousEvidence = nil
        revision &+= 1
    }

    private static func isFinite(_ m: simd_float4x4) -> Bool {
        let (x, y, z, p) = m.columns
        return all(abs(x) .< SIMD4(repeating: .infinity)) && all(abs(y) .< SIMD4(repeating: .infinity))
            && all(abs(z) .< SIMD4(repeating: .infinity)) && all(abs(p) .< SIMD4(repeating: .infinity))
    }

    private static func isDiscontinuous(_ pose: simd_float4x4, after previous: simd_float4x4, gap: TimeInterval) -> Bool {
        guard gap <= 1 else { return true }
        let elapsed = Float(min(gap, 0.35))
        let distance = 0.18 + 3 * elapsed
        if simd_distance_squared(pose.columns.3, previous.columns.3) > distance * distance { return true }
        let (x, y, z, _) = pose.columns
        let (oldX, oldY, oldZ, _) = previous.columns
        let cosine = 0.5 * (simd_dot(x, oldX) + simd_dot(y, oldY) + simd_dot(z, oldZ) - 1)
        return cosine < cos(min(1.05, 0.28 + 6 * elapsed))
    }
}
