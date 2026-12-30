// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
struct BeamScanAlignmentTests {
    static func main() {
        verifyIndependentTransforms()
        checkRegistrationPreservesArchiveAxes()
        checkCaptureTracking()
        checkFirstAcceptedFrameAnchorsCapture()
        print("Beam scan alignment checks passed")
    }

    private static func verifyIndependentTransforms() {
        let base = matrix_identity_float4x4
        var tracking = BeamCaptureTracking()
        for i in 0...15 { tracking.observe(at: Double(i)/30, pose: base, normal: true, anchored: false) }
        tracking.acceptedRecordingFrame()
        let previous = tracking.revision
        tracking.observe(at: 0.51, pose: base, normal: false, anchored: true)
        for i in 0...15 { tracking.observe(at: 0.54 + Double(i)/30, pose: base, normal: true, anchored: true) }
        precondition(tracking.requiresVerification && !tracking.isReady && tracking.revision != previous)
        func verify(_ t: Double, _ pose: simd_float4x4, _ revision: Int) {
            tracking.verifyAlignment(.init(timestamp: t, revision: revision, archiveFromSession: pose,
                                           camera: base.columns.3, depthConfirmed: true))
        }
        let current = tracking.revision
        verify(1, base, previous)
        verify(2, base, current)
        verify(2, base, current)
        precondition(!tracking.isReady)
        var other = base
        other.columns.3.x = 1
        verify(3, other, current)
        precondition(!tracking.isReady)
        var reflection = base
        reflection.columns.2.z = -1
        verify(4, reflection, current)
        verify(5, reflection, current)
        precondition(!tracking.isReady)
        verify(6, other, current)
        precondition(!tracking.isReady)
        verify(7, other, current)
        precondition(tracking.isReady)
    }

    private static func checkRegistrationPreservesArchiveAxes() {
        let yaw: Float = 1.25
        let up = SIMD3<Float>(0, 1, 0)
        let tilt = simd_quatf(angle: 0.08, axis: SIMD3(1, 0, 0))
        let turn = simd_quatf(angle: yaw, axis: up)
        var measured = simd_float4x4(turn * tilt)
        measured.columns.3 = SIMD4(2.7, -1.3, 4.1, 1)
        let camera = SIMD4<Float>(5, 1.5, -4, 1)
        guard let aligned = BeamScanAlignment.gravityAligned(measured, at: camera) else {
            preconditionFailure("A small RGB-D tilt should be corrected")
        }
        precondition(simd_distance(aligned.columns.1, SIMD4(up, 0)) < 0.00001)
        precondition(simd_distance(aligned.columns.0, simd_float4x4(turn).columns.0) < 0.00001)
        precondition(simd_distance(aligned * camera, measured * camera) < 0.00001)
        precondition(BeamScanAlignment.gravityAligned(simd_float4x4(simd_quatf(angle: 0.3, axis: SIMD3(1, 0, 0))),
                                                     at: camera) == nil)

        var shifted = aligned
        shifted.columns.3.y += 0.20
        precondition(!BeamScanAlignment.registrationsAgree(shifted, aligned, at: camera))
        precondition(!BeamScanAlignment.registrationsAgree(matrix_identity_float4x4, aligned, at: camera))
        precondition(BeamScanAlignment.registrationsAgree(aligned, aligned, at: camera))

        var tracking = BeamCaptureTracking(requiresVerification: true)
        for index in 0...15 {
            tracking.observe(at: Double(index) / 30, pose: aligned, normal: true, anchored: true)
        }
        tracking.verifyAlignment(.init(timestamp: 1, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        let revision = tracking.revision
        tracking.restartVerification()
        precondition(tracking.revision != revision && !tracking.canVerify)
        for index in 0...15 {
            tracking.observe(at: 1 + Double(index) / 30, pose: aligned, normal: true, anchored: true)
        }
        tracking.verifyAlignment(.init(timestamp: 2, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        precondition(!tracking.isReady, "Depth confirmation from a previous transform cannot count")
        tracking.verifyAlignment(.init(timestamp: 3, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        precondition(tracking.isReady)
    }

    private static func checkCaptureTracking() {
        func pose(_ x: Float, yaw: Float = 0) -> simd_float4x4 {
            var matrix = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
            matrix.columns.3.x = x
            return matrix
        }

        var tracking = BeamCaptureTracking()
        tracking.observe(at: 0, pose: pose(0), normal: true, anchored: false)
        precondition(!tracking.isReady, "Do not start a scan on the first tracking pose")
        for index in 1...15 {
            tracking.observe(at: Double(index) / 30, pose: pose(Float(index) / 40), normal: true, anchored: false)
        }
        precondition(tracking.isReady, "Ordinary walking should establish tracking")

        tracking.observe(at: 0.54, pose: pose(0.38), normal: false, anchored: true)
        precondition(!tracking.isReady, "A limited frame must hide guidance")
        tracking.observe(at: 1.88, pose: pose(0.375 + 2.47), normal: true, anchored: true)
        precondition(tracking.requiresVerification && !tracking.isReady, "The recorded 2.47 m jump must block recording")
        for index in 1...15 {
            tracking.observe(at: 1.88 + Double(index) / 30, pose: pose(2.845), normal: true, anchored: true)
        }
        precondition(tracking.canVerify && !tracking.isReady, "A stable wrong pose is still unverified")
        tracking.verifyAlignment(.init(timestamp: 4, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        tracking.verifyAlignment(.init(timestamp: 5, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: false))
        tracking.verifyAlignment(.init(timestamp: 6, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        precondition(!tracking.isReady, "One match or nonconsecutive matches must not resume recording")
        tracking.verifyAlignment(.init(timestamp: 7, revision: tracking.revision, archiveFromSession: matrix_identity_float4x4,
                                       camera: SIMD4(0, 0, 0, 1), depthConfirmed: true))
        precondition(tracking.isReady, "Two consecutive matches may resume recording")

        tracking.observe(at: 2.42, pose: pose(2.845, yaw: 52 * .pi / 180), normal: true, anchored: true)
        precondition(tracking.requiresVerification && !tracking.isReady, "A sudden turn without a translation also invalidates guidance")

        var continuation = BeamCaptureTracking(requiresVerification: true)
        for index in 0...15 {
            continuation.observe(at: Double(index) / 30, pose: pose(0), normal: true, anchored: true)
        }
        precondition(continuation.canVerify && !continuation.isReady, "Normal ARKit tracking cannot align an existing archive by itself")
    }

    private static func checkFirstAcceptedFrameAnchorsCapture() {
        let pose = matrix_identity_float4x4
        var jumped = pose
        jumped.columns.3.y = 1
        func stabilize(_ tracking: inout BeamCaptureTracking, at time: TimeInterval, pose: simd_float4x4) {
            for index in 0...15 {
                tracking.observe(at: time + Double(index) / 30, pose: pose, normal: true, anchored: false)
            }
        }
        var tracking = BeamCaptureTracking()
        stabilize(&tracking, at: 0, pose: pose)
        precondition(tracking.isReady)
        // Starting the writer without accepting a frame leaves the coordinate frame unanchored.
        tracking.observe(at: 0.54, pose: pose, normal: false, anchored: false, relocalizing: true)
        stabilize(&tracking, at: 2, pose: jumped)
        precondition(tracking.isReady, "Before the first accepted frame, a fresh coordinate frame can stabilize on its own")

        tracking.acceptedRecordingFrame()
        tracking.observe(at: 2.54, pose: jumped, normal: false, anchored: false, relocalizing: true)
        stabilize(&tracking, at: 4, pose: pose)
        precondition(tracking.canVerify && tracking.requiresVerification && !tracking.isReady,
                     "After the first accepted frame, a changed coordinate frame must be verified")
        tracking = BeamCaptureTracking()
        stabilize(&tracking, at: 0, pose: pose)
        tracking.observe(at: 0.54, pose: pose, normal: false, anchored: false, relocalizing: true)
        stabilize(&tracking, at: 2, pose: jumped)
        precondition(tracking.isReady, "A different recording starts with no accepted frame")
    }
}
