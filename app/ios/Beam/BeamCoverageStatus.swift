// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

/// Classify the current visible surface, without inferring the state of any
/// hidden layer. Directional support alone is not a diameter estimate.
enum BeamCoverageStatus: CaseIterable {
    case unknown, updating, noDepth, weakDepth, unrecorded, oneSide, recorded

    struct Input {
        var revision: Int
        var mapRevision: Int?
        var committedBlocks: Int
        var mappedBlocks: Int
        var refreshing: Bool
        var inMap: Bool
        var visible: Bool
        var confidence: UInt8?
        var supported: Bool
        var recorded: Bool
        /// Independent observation directions of the same measured surface.
        var directions: Int
    }

    static func classify(_ input: Input) -> Self {
        guard input.inMap, let mapRevision = input.mapRevision else { return .unknown }
        guard !input.refreshing, input.revision == mapRevision,
              input.committedBlocks == input.mappedBlocks else { return .updating }
        guard input.visible, input.committedBlocks >= 0 else { return .unknown }
        guard input.supported, let confidence = input.confidence,
              (1...2).contains(confidence) else { return .weakDepth }
        guard input.recorded else { return .unrecorded }
        return input.directions >= 2 ? .recorded : .oneSide
    }

    var allowsViolet: Bool { self == .unrecorded }
    var hasDirectionalSupport: Bool { self == .recorded }

    /// Debounce the spoken/text hint only. The shader's eligibility always
    /// uses current evidence, never the previous label.
    struct Stability {
        private var recording: UUID?
        private var updated: TimeInterval?
        private var candidate: BeamCoverageStatus?
        private var firstTime: TimeInterval = 0
        private var observations = 0
        private var displayed = BeamCoverageStatus.unknown
        private var lastSupport: TimeInterval = 0
        private var nextHint = -TimeInterval.infinity

        // A glance across a boundary or a short map upload is not an instruction.
        private static let confirmation: TimeInterval = 0.9
        private static let spacing: TimeInterval = 3
        private static let expiry: TimeInterval = 1.6

        mutating func observe(_ state: BeamCoverageStatus, recording: UUID, at time: TimeInterval) -> BeamCoverageStatus {
            guard time.isFinite else { self = Self(); return .unknown }
            if recording != self.recording || updated.map({ time < $0 || time - $0 > 0.5 }) == true {
                self = Self()
                self.recording = recording
            }
            if updated == time { return displayed }
            updated = time
            if state == displayed {
                candidate = nil
                lastSupport = time
                return displayed
            }
            if candidate != state {
                firstTime = time
                observations = 0
                candidate = state
            }
            observations += 1
            if state != .unknown, observations >= 3,
               time - firstTime >= Self.confirmation, time >= nextHint {
                displayed = state
                lastSupport = time
                nextHint = time + Self.spacing
                candidate = nil
            } else if displayed != .unknown, time - lastSupport >= Self.expiry {
                // Stop claiming success if the reticle has moved to an ambiguous surface.
                displayed = .unknown
                nextHint = max(nextHint, time + Self.confirmation)
            }
            return displayed
        }
    }
}
