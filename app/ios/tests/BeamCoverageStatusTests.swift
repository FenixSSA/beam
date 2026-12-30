// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamCoverageStatusTests {
    static func main() {
        verifyCoverageStates()
        verifyStability()
        verifyNoisyTransitions()
        print("Coverage evidence, missing maps, update lag and status stability passed")
    }

    static func verifyCoverageStates() {
        var input = BeamCoverageStatus.Input(revision: 3, mapRevision: nil, committedBlocks: 2, mappedBlocks: 2,
                                             refreshing: false, inMap: true, visible: true, confidence: 2,
                                             supported: true, recorded: false, directions: 0)
        func state() -> BeamCoverageStatus { .classify(input) }
        precondition(state() == .unknown)
        input.mapRevision = 2
        precondition(state() == .updating)
        input.mapRevision = 3
        input.refreshing = true
        precondition(state() == .updating)
        input.refreshing = false
        input.mappedBlocks = 1
        precondition(state() == .updating)
        input.mappedBlocks = 3
        precondition(state() == .updating)
        input.mappedBlocks = 2
        input.inMap = false
        precondition(state() == .unknown)
        input.inMap = true
        input.visible = false
        precondition(state() == .unknown)
        input.visible = true
        for confidence in [nil, 0] as [UInt8?] {
            input.confidence = confidence
            precondition(state() == .weakDepth && !state().allowsViolet)
        }
        input.confidence = 2
        input.supported = false
        precondition(state() == .weakDepth)
        input.supported = true
        precondition(state() == .unrecorded && state().allowsViolet)
        input.recorded = true
        input.directions = 1
        precondition(state() == .oneSide && !state().hasDirectionalSupport)
        input.directions = 2
        precondition(state() == .recorded && state().hasDirectionalSupport)
        input.confidence = 0
        precondition(state() == .weakDepth)
        precondition(BeamCoverageStatus.allCases.filter(\.allowsViolet) == [.unrecorded])
    }

    static func verifyStability() {
        typealias State = BeamCoverageStatus
        var filter = State.Stability()
        let id = UUID()
        func show(_ input: State, _ tick: Int) -> State {
            filter.observe(input, recording: id, at: Double(tick) / 10)
        }

        // A moving reticle can cross many different surfaces in a second.
        for tick in 0..<100 {
            let input: State = (tick / 4).isMultiple(of: 2) ? .recorded : .oneSide
            precondition(show(input, tick) == .unknown, "A brief pass triggered a distracting hint")
        }
        for tick in 100...112 { _ = show(.unrecorded, tick) }
        precondition(show(.unrecorded, 113) == .unrecorded)
        for tick in 114...160 {
            let input: State = [.unknown, .updating, .noDepth, .weakDepth, .recorded, .unrecorded][tick % 6]
            precondition(show(input, tick) == .unrecorded, "One weak read or short map refresh flashed the label")
        }
        for tick in 161...173 { _ = show(.weakDepth, tick) }
        precondition(show(.weakDepth, 174) == .weakDepth)
        for tick in 175...188 { _ = show(.oneSide, tick) }
        precondition(show(.oneSide, 189) != .oneSide, "Advice changed before it could be read")
        for tick in 190...210 { _ = show(.oneSide, tick) }
        precondition(show(.oneSide, 211) == .oneSide)
        for tick in 212...239 { _ = show(.updating, tick) }
        precondition(show(.updating, 240) == .updating)
        // Even with no stable replacement, never keep a success hint indefinitely.
        for tick in 241...280 { _ = show(.recorded, tick) }
        precondition(show(.recorded, 281) == .recorded)
        for tick in 282...300 {
            _ = show(tick.isMultiple(of: 2) ? .unknown : .weakDepth, tick)
        }
        precondition(show(.unknown, 301) == .unknown)
        for tick in 302...320 { _ = show(.noDepth, tick) }
        precondition(show(.noDepth, 321) == .noDepth)
        precondition(filter.observe(.oneSide, recording: UUID(), at: 32.2) == .unknown)
        precondition(show(.recorded, 0) == .unknown)
        precondition(filter.observe(.recorded, recording: id, at: .nan) == .unknown)
    }

    // A synthetic 10 Hz sweep alternates sustained observations, brief gaps and ambiguous input.
    static func verifyNoisyTransitions() {
        var trace: [BeamCoverageStatus] = []
        for status in [BeamCoverageStatus.weakDepth, .oneSide, .recorded, .oneSide, .recorded, .weakDepth] {
            trace += Array(repeating: status, count: 24)
            trace += [.unknown, .updating, .unrecorded, .unknown]
            trace += Array(repeating: status, count: 14)
            // None of these alternating observations should replace a stable hint.
            for _ in 0..<12 { trace += [.unknown, .updating] }
        }
        var filter = BeamCoverageStatus.Stability()
        let id = UUID()
        var previous = BeamCoverageStatus.unknown
        var presentations: [BeamCoverageStatus] = []
        var changes = 0
        var lastHint = -Double.infinity
        for (index, status) in trace.enumerated() {
            let time = Double(index) / 10
            let cue = filter.observe(status, recording: id, at: time)
            guard cue != previous else { continue }
            previous = cue
            changes += 1
            if cue != .unknown {
                precondition(time - lastHint >= 3)
                lastHint = time
                presentations.append(cue)
            }
        }
        precondition(changes == 12, "Short map refreshes interrupted the guidance")
        precondition(presentations == [.weakDepth, .oneSide, .recorded, .oneSide, .recorded, .weakDepth], "Keep the persistent observations")
    }
}
