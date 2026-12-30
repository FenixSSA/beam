// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

struct BeamAutomaticTorch {
    private var lastSample: TimeInterval?
    private var changedAt: TimeInterval = 0
    private var candidateSince: TimeInterval?
    private var wasLit: Bool?
    private var litReference: Double?
    private var brightnessBeforeSwitchingOff: Double?

    /// A nil result keeps the current hardware state.
    mutating func update(intensity: Double?, time: TimeInterval, isLit: Bool) -> Bool? {
        guard time.isFinite, lastSample.map({ time - $0 >= 0.15 }) ?? true else { return nil }
        if let lastSample, time - lastSample > 0.65 { candidateSince = nil }
        lastSample = time
        if wasLit != isLit {
            wasLit = isLit
            changedAt = time
            litReference = nil
            candidateSince = nil
        }
        guard let intensity, intensity.isFinite, intensity >= 0 else {
            candidateSince = nil
            return nil
        }

        let shouldSwitch: Bool
        let requiredDuration: TimeInterval
        if isLit {
            // Allow exposure to settle and establish the light contributed by the torch.
            guard time - changedAt >= 0.9 else { return nil }
            if litReference == nil {
                litReference = max(intensity, brightnessBeforeSwitchingOff ?? 0)
            }
            let reference = litReference ?? intensity
            shouldSwitch = intensity >= max(380, reference + max(120, reference * 0.22))
            requiredDuration = 1.1
        } else {
            guard time - changedAt >= 0.55 else { return nil }
            if intensity >= 300 { brightnessBeforeSwitchingOff = nil }
            shouldSwitch = intensity <= 180
            requiredDuration = 0.6
        }

        guard shouldSwitch else {
            candidateSince = nil
            return nil
        }
        let start = candidateSince ?? time
        candidateSince = start
        guard time - start >= requiredDuration else { return nil }
        candidateSince = nil
        // If that brighter scene was still dark without the torch, a new increase is required.
        if isLit { brightnessBeforeSwitchingOff = intensity }
        return !isLit
    }
}
