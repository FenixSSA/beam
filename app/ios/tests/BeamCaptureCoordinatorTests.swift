// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamCaptureCoordinatorTests {
    static func main() {
        verifyPhotoGate()
        verifyStopWithPendingPhoto()
        print("Photo gate, session isolation, cancellation, timeout and stop passed")
    }

    static func verifyPhotoGate() {
        var capture = BeamCaptureCoordinator()
        for ready in [false, true] {
            for recording in [false, true] {
                for frame in [false, true] {
                    let allowed = capture.canTakePhoto(recording: recording, trackingReady: ready, hasFrame: frame)
                    precondition(allowed == (recording && ready && frame))
                }
            }
        }
        precondition(capture.beginPhoto(ready: false, revision: 1) == nil)
        let token = capture.beginPhoto(ready: true, revision: 1)!
        precondition(!capture.canTakePhoto(recording: true, trackingReady: true, hasFrame: true))
        precondition(capture.beginPhoto(ready: true, revision: 1) == nil)
        precondition(capture.accepts(token, revision: 1) && !capture.accepts(token, revision: 2))
        capture = BeamCaptureCoordinator()
        let new = capture.beginPhoto(ready: true, revision: 1)!
        precondition(!capture.accepts(token, revision: 1) && capture.accepts(new, revision: 1))
        precondition(capture.finishPhoto(token, saved: true) == nil)
    }

    static func verifyStopWithPendingPhoto() {
        for saved in [true, false] {
            var capture = BeamCaptureCoordinator()
            let token = capture.beginPhoto(ready: true, revision: 7)!
            precondition(capture.requestStop(wait: true) == .waiting)
            precondition(capture.requestStop(wait: true) == .waiting)
            precondition(capture.waitingForPhoto && capture.accepts(token, revision: 7))
            precondition(capture.finishPhoto(token, saved: saved) == .stop(photoFailed: !saved))
            precondition(capture.finishPhoto(token, saved: !saved) == nil)
            precondition(!capture.accepts(token, revision: 7))
        }
        var capture = BeamCaptureCoordinator()
        let interrupted = capture.beginPhoto(ready: true, revision: 2)!
        precondition(capture.requestStop(wait: false) == .stop(photoFailed: true))
        precondition(capture.finishPhoto(interrupted, saved: true) == nil)
        capture = BeamCaptureCoordinator()
        let first = capture.beginPhoto(ready: true, revision: 3)!
        precondition(capture.finishPhoto(first, saved: true) == .recording)
        precondition(capture.requestStop(wait: true) == .stop(photoFailed: false))
    }
}
