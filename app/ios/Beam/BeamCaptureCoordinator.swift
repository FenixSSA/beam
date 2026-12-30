// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

/// All transitions run on the owner of the AR session. Encoding may complete
/// after a timeout, a tracking reset or a completely different recording.
struct BeamCaptureCoordinator {
    struct PhotoToken: Equatable {
        let session: UUID
        let revision: Int
        let id = UUID()
    }

    enum Action: Equatable {
        case recording, waiting, stop(photoFailed: Bool)
    }

    let session = UUID()
    private(set) var pending: PhotoToken?
    private(set) var waitingForPhoto = false

    func canTakePhoto(recording: Bool, trackingReady: Bool, hasFrame: Bool) -> Bool {
        recording && trackingReady && hasFrame && pending == nil && !waitingForPhoto
    }

    mutating func beginPhoto(ready: Bool, revision: Int) -> PhotoToken? {
        guard ready, pending == nil, !waitingForPhoto else { return nil }
        let token = PhotoToken(session: session, revision: revision)
        pending = token
        return token
    }

    func accepts(_ token: PhotoToken, revision: Int) -> Bool {
        pending == token && token.revision == revision
    }

    mutating func requestStop(wait: Bool) -> Action {
        if wait, pending != nil {
            waitingForPhoto = true
            return .waiting
        }
        let cancelled = pending != nil
        pending = nil
        waitingForPhoto = false
        return .stop(photoFailed: cancelled)
    }

    mutating func finishPhoto(_ token: PhotoToken, saved: Bool) -> Action? {
        guard pending == token else { return nil }
        pending = nil
        defer { waitingForPhoto = false }
        return waitingForPhoto ? .stop(photoFailed: !saved) : .recording
    }
}
