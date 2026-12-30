// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamLivePipeTrackerTests {
    static func main() throws {
        var tracker = BeamLivePipeTracker()
        let first = fit(0, 0.40, across: 0)
        tracker.update([first, first], frame: 1)
        precondition(tracker.tracks.count == 1 && tracker.tracks[0].observations == 1)
        precondition(!tracker.tracks[0].isConfirmed, "One frame must not confirm a track")
        let firstID = tracker.tracks[0].id

        tracker.update([fit(0.25, 0.85, across: 0.003), fit(0.1, 0.7, across: 0.085)], frame: 2)
        precondition(tracker.tracks.count == 2)
        let secondID = tracker.tracks.first { $0.id != firstID }!.id

        tracker.update([fit(0.1, 0.8, across: 0.086), fit(2, 2.5, across: 0.4)], frame: 3)
        for frame in 4...20 { tracker.update([], frame: frame) }
        precondition(tracker.tracks.map(\.id) == [firstID, secondID])
        precondition(tracker.tracks.allSatisfy(\.isConfirmed))

        tracker.update([fit(1.10, 0.60, across: -0.004, diameter: 0.13)], frame: 21)
        guard let firstTrack = tracker.tracks.first(where: { $0.id == firstID }) else {
            preconditionFailure("Returning to a marked pipe must retain the former ID")
        }
        precondition(firstTrack.fit.length > 1.08 && firstTrack.observations == 3)
        precondition(tracker.tracks.first { $0.id == secondID }!.lastFrame == 3)
        tracker.update([fit(1.30, 1.70, across: 0)], frame: 22)
        precondition(tracker.tracks.count == 3, "A gap with no evidence must remain open")
        tracker.update([fit(0, 0.60, across: 1)], frame: 19)
        precondition(tracker.tracks.count == 3, "Old frames must not change the current map")
        verifyBridgeAfterReturn()
        verifyShortObservationAtEnd()
        try verifyRoomSweep()
        try verifyLiveAlignment()
        verifyCompetingCylinder()
        verifyWeakTiltedAlternative()
        verifyEstablishedAlternativeNeedsStrongerEvidence()
        try verifyCompetitionAfterConsolidation()
        try verifyCorroboratedAxisSurvivesConsolidation()
        print("Track identity, observed gaps, revisits and saving/resuming 24 pipes and refining parallel axes and rejecting false cylinder duplicates passed.")
    }

    private static func verifyBridgeAfterReturn() {
        var tracker = BeamLivePipeTracker()
        let entry = fit(0, 0.5, across: 0)
        let far = fit(0.8, 1.3, across: 0.002)
        tracker.update([entry, far], frame: 1)
        tracker.update([entry, far], frame: 2)
        precondition(tracker.tracks.count == 2 && tracker.tracks.allSatisfy(\.isConfirmed))
        let initialID = tracker.tracks[0].id
        tracker.update([fit(0.25, 1.26, across: 0)], frame: 3)
        precondition(tracker.tracks.count == 1)
        precondition(tracker.tracks[0].id == initialID && tracker.tracks[0].fit.length > 1.29)
    }

    private static func verifyShortObservationAtEnd() {
        var tracker = BeamLivePipeTracker()
        let barrel = fit(0, 2, across: 0, diameter: 0.08)
        for frame in 1...2 { tracker.update([barrel], frame: frame) }
        let id = tracker.tracks[0].id
        let short = BeamPipeFitter.Fit(start: SIMD3(-0.011, 1.86, 1), end: SIMD3(0.012, 2.04, 1),
                                      outsideDiameter: 0.08, radialRMSError: 0.002, angularCoverageDegrees: 180)
        tracker.update([short], frame: 3)
        precondition(tracker.tracks.count == 1 && tracker.tracks[0].id == id)
        let extended = tracker.tracks[0].fit
        precondition(extended.end.y > 2.038, "Newly measured depth must still extend the axis")
        let endShift = simd_distance(extended.start, barrel.start)
        print("Far end moved \(endShift * 1_000) mm after a short observation")
        precondition(endShift < 0.005, "A short observation cannot move the distant end by several centimeters")

        var smallUpdate = BeamLivePipeTracker()
        for frame in 1...2 { smallUpdate.update([barrel], frame: frame) }
        smallUpdate.update([fit(1.80, 2.04, across: 0.012, diameter: 0.08)], frame: 3)
        precondition(abs(smallUpdate.tracks[0].fit.start.x - 0.004) < 0.000_01,
                     "A short, consistent observation should still refine the axis")

        let full = fit(0, 2.10, across: 0.012, diameter: 0.08)
        for frame in 4...14 { tracker.update([full], frame: frame) }
        let corrected = tracker.tracks[0].fit
        precondition(tracker.tracks.count == 1 && tracker.tracks[0].id == id)
        precondition(corrected.end.y > 2.098 && abs(corrected.start.x - 0.012) < 0.004,
                     "Repeated full-length observations must still update the old axis")
    }

    private static func verifyRoomSweep() throws {
        var tracker = BeamLivePipeTracker()
        func sector(_ index: Int, _ limit: Float) -> [BeamPipeFitter.Fit] {
            (0..<6).map { slot in
                let origin = SIMD3<Float>(Float(index % 2) * 2, 0.15, Float(index / 2) * 2)
                let across = Float(slot) * 0.095
                let delta = index.isMultiple(of: 2) ? SIMD3<Float>(across, 0, 0) : SIMD3<Float>(0, 0, across)
                let axis = index.isMultiple(of: 2) ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(1, 0, 0)
                return BeamPipeFitter.Fit(start: origin + delta, end: origin + delta + axis * limit,
                                          outsideDiameter: 0.08, radialRMSError: 0.002, angularCoverageDegrees: 180)
            }
        }
        for zone in 0..<4 {
            tracker.update(sector(zone, 0.7), frame: 2 * zone + 1)
            tracker.update(sector(zone, 0.85), frame: 2 * zone + 2)
        }
        let ids = tracker.tracks.map(\.id)
        precondition(ids.count == 24 && tracker.tracks.allSatisfy(\.isConfirmed))
        tracker.update([fit(0.1, 0.9, across: 9)], frame: 9)
        let scan = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scan) }
        let ports = tracker.tracks.prefix(4).map { track in
            BeamPipeEquipment.Port(axisID: track.id, atStart: true, position: track.fit.start, outward: SIMD3(0, 0, 1))
        }
        let box = BeamPipeEquipment(center: SIMD3(0.14, 0.15, -0.10), along: SIMD3(0, 0, 1), up: SIMD3(0, 1, 0),
                                    size: SIMD3(0.20, 0.40, 0.50), ports: ports)
        try BeamLivePipeObservations.save(tracker.tracks, equipment: [box], to: scan, fingerprint: "room")
        let snapshot = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: "room", frameCount: 9)
        let restored = snapshot.tracks
        precondition(restored.map(\.id) == ids, "A single observation must stay out of the saved review")
        precondition(snapshot.equipment.count == 1 && snapshot.equipment[0].size == box.size)
        precondition(snapshot.equipment[0].ports.map(\.position) == ports.map(\.position))
        precondition(snapshot.equipment[0].ports.map(\.outward) == ports.map(\.outward))
        do {
            _ = try BeamLivePipeObservations.load(from: scan, fingerprint: "other", frameCount: 9)
            preconditionFailure("Axes from another scan must be rejected")
        } catch CocoaError.fileReadCorruptFile {}
        do {
            _ = try BeamLivePipeObservations.load(from: scan, fingerprint: "room", frameCount: 7)
            preconditionFailure("Axes sourced from unpublished frames must be rejected")
        } catch CocoaError.fileReadCorruptFile {}
        tracker = BeamLivePipeTracker(restoring: restored)
        for (step, zone) in (0..<4).reversed().enumerated() {
            tracker.update(Array(sector(zone, 1.1).reversed()), frame: 10 + step)
        }
        precondition(tracker.tracks.map(\.id) == ids)
        precondition(tracker.tracks.allSatisfy { abs($0.fit.length - 1.1) < 0.000_01 })
    }

    private static func verifyLiveAlignment() throws {
        func observed(center: Float, offset: Float) -> BeamPipeFitter.Fit {
            BeamPipeFitter.Fit(start: SIMD3(center - offset, 0, 0), end: SIMD3(center + offset, 0.80, 0),
                              outsideDiameter: 0.070, radialRMSError: 0.002, angularCoverageDegrees: 185)
        }
        func midpoint(_ axis: BeamLivePipeAlignment.Axis) -> SIMD3<Float> {
            (axis.start + axis.end) * 0.5
        }
        func axes(_ snapshot: BeamLivePipeObservations.Snapshot) -> [BeamLivePipeAlignment.Axis] {
            snapshot.tracks.map { snapshot.projectAxes[$0.id] ?? BeamLivePipeAlignment.Axis(measured: $0.fit) }
        }

        let initial = [observed(center: 0, offset: 0.003), observed(center: 0.107, offset: -0.003),
                       observed(center: 0.203, offset: 0.001)]
        var tracker = BeamLivePipeTracker()
        for frame in 1...2 { tracker.update(initial, frame: frame) }
        precondition(BeamLivePipeAlignment.propose(from: tracker.tracks).isEmpty, "Wait for repeated evidence")
        tracker.update(initial, frame: 3)
        let measured = tracker.tracks.map(\.fit)
        let snapshot = BeamLivePipeObservations.Snapshot(tracks: tracker.tracks)
        let projected = axes(snapshot)
        precondition(snapshot.projectAxes.count == 3)
        let spans = projected.map { $0.end - $0.start }
        precondition(simd_distance(spans[0], spans[1]) < 0.0001 && simd_distance(spans[1], spans[2]) < 0.0001)
        let mids = projected.map(midpoint)
        precondition(abs(simd_distance(mids[0], mids[1]) - simd_distance(mids[1], mids[2])) < 0.0001)
        precondition(tracker.tracks.map { $0.fit.start } == measured.map(\.start))
        precondition(tracker.tracks.map { $0.fit.end } == measured.map(\.end))

        let scan = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scan) }
        try BeamLivePipeObservations.save(snapshot.tracks, to: scan, fingerprint: "axis-alignment")
        let restored = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: "axis-alignment", frameCount: 3)
        precondition(axes(restored).map(\.start) == projected.map(\.start))
        precondition(restored.tracks.map { $0.fit.start } == measured.map(\.start))
        precondition(restored.tracks.map { $0.fit.end } == measured.map(\.end))

        let originalID = tracker.tracks[1].id
        let measuredAgain = [initial[0], observed(center: 0.130, offset: -0.003), initial[2]]
        for frame in 4...20 { tracker.update(measuredAgain, frame: frame) }
        let updated = BeamLivePipeObservations.Snapshot(tracks: tracker.tracks)
        let updatedMids = axes(updated).map(midpoint)
        precondition(updated.tracks.count == 3 && updated.tracks[1].id == originalID)
        let newRaw = midpoint(BeamLivePipeAlignment.Axis(measured: updated.tracks[1].fit))
        precondition(newRaw.x > 0.123 && simd_distance(newRaw, updatedMids[1]) < 0.0001)
        precondition(abs(simd_distance(updatedMids[0], updatedMids[1]) - simd_distance(updatedMids[1], updatedMids[2])) > 0.04)

        let anchoredID = snapshot.tracks[0].id
        let anchored = BeamLivePipeAlignment.propose(from: snapshot.tracks, protecting: [anchoredID])
        precondition(anchored[anchoredID] == nil)
        var crossing = BeamLivePipeTracker()
        let tilted = observed(center: 0.104, offset: 0.06)
        for frame in 1...4 { crossing.update([initial[0], tilted], frame: frame) }
        precondition(BeamLivePipeAlignment.propose(from: crossing.tracks).isEmpty)
    }

    private static func verifyCompetingCylinder() {
        let barrel = fit(0, 0.82, across: 0, diameter: 0.084)
        let competing = BeamPipeFitter.Fit(start: SIMD3(0.075, 0.06, 1), end: SIMD3(0.012, 0.80, 1),
                                           outsideDiameter: 0.149, radialRMSError: 0.004, angularCoverageDegrees: 225)
        let adjacent = BeamPipeFitter.Fit(start: SIMD3(0.140, 0.04, 1), end: SIMD3(0.140, 0.78, 1),
                                          outsideDiameter: 0.149, radialRMSError: 0.004, angularCoverageDegrees: 225)
        let afterReducer = BeamPipeFitter.Fit(start: SIMD3(0, 0.92, 1), end: SIMD3(0, 1.50, 1),
                                              outsideDiameter: 0.149, radialRMSError: 0.004, angularCoverageDegrees: 225)
        precondition(!BeamLivePipeTracker.overlappingAxes(barrel, competing))

        var tracker = BeamLivePipeTracker()
        for frame in 1...3 { tracker.update([barrel, adjacent, afterReducer], frame: frame) }
        let ids = tracker.tracks.map(\.id)
        let kept = tracker.tracks[0].fit
        for frame in 4...7 { tracker.update([competing], frame: frame) }
        precondition(tracker.tracks.map(\.id) == ids, "An incompatible wider fit cannot become a second pipe")
        precondition(tracker.tracks[0].fit.start == kept.start && tracker.tracks[0].fit.end == kept.end)
        precondition(tracker.tracks[0].fit.outsideDiameter == kept.outsideDiameter, "Do not average the alternative diameter in")

        let equallyCentered = BeamPipeFitter.Fit(start: barrel.start, end: barrel.end, outsideDiameter: 0.149,
                                                 radialRMSError: 0.004, angularCoverageDegrees: 225)
        tracker.update([equallyCentered], frame: 8)
        precondition(tracker.tracks.map(\.id) == ids && tracker.tracks[0].fit.outsideDiameter == kept.outsideDiameter)

        let cleanerLargeFit = BeamPipeFitter.Fit(start: competing.start, end: competing.end,
                                                 outsideDiameter: competing.outsideDiameter, radialRMSError: 0.001,
                                                 angularCoverageDegrees: competing.angularCoverageDegrees)
        for frame in 9...10 { tracker.update([cleanerLargeFit], frame: frame) }
        precondition(tracker.tracks.count == 4, "Keep the alternative if the wider fit has stronger geometry")

        var reverse = BeamLivePipeTracker()
        for frame in 1...3 { reverse.update([competing], frame: frame) }
        for frame in 4...6 { reverse.update([barrel], frame: frame) }
        precondition(reverse.tracks.count == 1 && reverse.tracks[0].fit.outsideDiameter == barrel.outsideDiameter,
                     "Stronger repeated barrel evidence supersedes an earlier alternative")
    }

    private static func verifyWeakTiltedAlternative() {
        // Two fits from the physical recording, translated to the barrel's origin.
        let barrel = BeamPipeFitter.Fit(start: .zero, end: SIMD3(0.055789, -0.61758, 0.078518),
                                        outsideDiameter: 0.0706573, radialRMSError: 0.002807, angularCoverageDegrees: 225)
        let weak = BeamPipeFitter.Fit(start: SIMD3(-0.007125, -0.880896, 0.009946),
                                     end: SIMD3(0.048337, -0.192465, 0.006836),
                                     outsideDiameter: 0.1503934, radialRMSError: 0.0041325, angularCoverageDegrees: 202.5)
        var tracker = BeamLivePipeTracker()
        for frame in 1...3 { tracker.update([barrel], frame: frame) }
        tracker.update([weak], frame: 4)
        tracker.update([barrel, weak], frame: 5)
        precondition(tracker.tracks.map(\.id) == [1],
                     "Weak evidence on the same barrel must not confirm a separate axis")
        precondition(tracker.tracks[0].fit.start == barrel.start)
        precondition(tracker.tracks[0].fit.outsideDiameter == barrel.outsideDiameter)

        let separation = SIMD3<Float>(0.15, 0, 0)
        let neighbor = BeamPipeFitter.Fit(start: weak.start + separation, end: weak.end + separation,
                                         outsideDiameter: weak.outsideDiameter, radialRMSError: weak.radialRMSError,
                                         angularCoverageDegrees: weak.angularCoverageDegrees)
        tracker.update([neighbor], frame: 6)
        tracker.update([neighbor], frame: 7)
        precondition(tracker.tracks.count == 2 && tracker.tracks.allSatisfy(\.isConfirmed),
                     "Two observations may still confirm a separate, nearby pipe")
    }

    private static func verifyEstablishedAlternativeNeedsStrongerEvidence() {
        // An earlier fit had more than two observations before the true barrel
        // was seen again. The two segments overlap along only half the barrel.
        let barrel = BeamPipeFitter.Fit(start: .zero, end: SIMD3(0.015604, -0.866616, 0.081169),
                                        outsideDiameter: 0.081164, radialRMSError: 0.00276, angularCoverageDegrees: 225)
        let alternate = BeamPipeFitter.Fit(start: SIMD3(0.016911, -0.333618, 0.009143),
                                           end: SIMD3(0.024797, -0.870494, 0.003159),
                                           outsideDiameter: 0.149423, radialRMSError: 0.0040659,
                                           angularCoverageDegrees: 202.5)
        var tracker = BeamLivePipeTracker()
        for frame in 1...5 { tracker.update([alternate], frame: frame) }
        for frame in 6...14 { tracker.update([barrel], frame: frame) }
        precondition(tracker.tracks.count == 2, "Wait for stronger support before discarding an established axis")
        tracker.update([barrel], frame: 15)
        precondition(tracker.tracks.map(\.id) == [2],
                     "Repeated, more precise geometry must supersede an overestimated duplicate")
    }

    private static func verifyCompetitionAfterConsolidation() throws {
        struct SavedTrack: Encodable {
            let id: Int
            let observations: Int
            let fit: BeamPipeFitter.Fit
            let firstFrame = 1
            let lastFrame = 30
            let lastUpdate = 30
        }
        func makeFit(_ start: SIMD3<Float>, _ end: SIMD3<Float>, _ diameter: Float, _ rms: Float) -> BeamPipeFitter.Fit {
            BeamPipeFitter.Fit(start: start, end: end, outsideDiameter: diameter,
                               radialRMSError: rms, angularCoverageDegrees: 225)
        }
        // Geometry from a cropped replay, with the first endpoint as local origin.
        // The new short observation consolidates into the older supported axis.
        let barrel = makeFit(.zero, SIMD3(0.010696, -0.887058, 0.008396), 0.06813654, 0.00263707)
        let apparentNeighbor = makeFit(SIMD3(0.024727, -0.10201, -0.074296),
                                       SIMD3(0.01398, -0.909651, 0.00442), 0.11776703, 0.00317188)
        let short = makeFit(SIMD3(0.002161, -0.920221, -0.031059),
                            SIMD3(0.03719, -0.615764, 0.022308), 0.14259753, 0.00373377)
        let saved = [SavedTrack(id: 1, observations: 26, fit: barrel),
                     SavedTrack(id: 2, observations: 5, fit: apparentNeighbor),
                     SavedTrack(id: 3, observations: 3, fit: short)]
        let data = try JSONEncoder().encode(saved)
        let restored = try JSONDecoder().decode([BeamLivePipeTracker.Track].self, from: data)
        var tracker = BeamLivePipeTracker(restoring: restored)
        let observed = makeFit(SIMD3(0.040201, -0.75235, 0.000749),
                               SIMD3(0.005210, -0.927852, -0.000374), 0.13990423, 0.00386005)
        tracker.update([observed], frame: 31)
        precondition(tracker.tracks.map(\.id) == [1], "Check broad alternatives against the consolidated axis")
    }

    private static func verifyCorroboratedAxisSurvivesConsolidation() throws {
        struct SavedTrack: Encodable {
            let id: Int
            let observations: Int
            let fit: BeamPipeFitter.Fit
            let firstFrame: Int
            let lastFrame: Int
            let lastUpdate = 0
        }
        func makeFit(_ start: SIMD3<Float>, _ end: SIMD3<Float>, diameter: Float, rms: Float) -> BeamPipeFitter.Fit {
            BeamPipeFitter.Fit(start: start, end: end, outsideDiameter: diameter,
                               radialRMSError: rms, angularCoverageDegrees: 225)
        }
        // The short fit was created first and joins the barrel after the next depth estimate.
        // These are the two accumulated axes and the new observation from the physical scan.
        let first = makeFit(SIMD3(0.04588100, -0.59830276, -0.02366400),
                                  SIMD3(-0.01562400, -0.92530526, 0.02143500),
                                  diameter: 0.15166296, rms: 0.0040387744)
        let barrel = makeFit(.zero,
                                  SIMD3(-0.00179000, -0.90318136, 0.01465200),
                                  diameter: 0.09470584, rms: 0.0030548167)
        let next = makeFit(SIMD3(0.02740400, -0.61589976, 0.00104800),
                                  SIMD3(-0.03147600, -0.90918026, 0.01337100),
                                  diameter: 0.10683577, rms: 0.003094115)
        let tracks = [SavedTrack(id: 243, observations: 8, fit: first, firstFrame: 345, lastFrame: 461),
                      SavedTrack(id: 270, observations: 55, fit: barrel, firstFrame: 356, lastFrame: 460)]
        let bytes = try JSONEncoder().encode(tracks)
        let restored = try JSONDecoder().decode([BeamLivePipeTracker.Track].self, from: bytes)
        var tracker = BeamLivePipeTracker(restoring: restored)
        tracker.update([next], frame: 463)
        guard let anchor = tracker.tracks.first(where: { $0.id == 270 }) else {
            throw NSError(domain: "The accumulated barrel lost its identity to an earlier short fit", code: 1)
        }
        precondition(anchor.fit.length > barrel.length + 0.010, "The endpoint on the supported axis should still extend it.")
        let direction = (anchor.fit.end - anchor.fit.start) / anchor.fit.length
        let farShift = simd_length(simd_cross(barrel.start - anchor.fit.start, direction))
        precondition(farShift < 0.015, "A short consolidation displaced the measured barrel.")

        // The new observation may refine the barrel on its own. Consolidation
        // should add only axial extent when the older fit has much weaker support.
        var alone = BeamLivePipeTracker(restoring: restored.filter { $0.id == 270 })
        alone.update([next], frame: 463)
        let measured = alone.tracks[0].fit
        let mergeShift = simd_length(simd_cross(measured.start - anchor.fit.start, direction))
        precondition(mergeShift < 0.0001 && anchor.fit.outsideDiameter == measured.outsideDiameter)
        print("Consolidation preserved the corroborated barrel with transverse shift \(farShift * 1_000) mm.")
    }

    private static func fit(_ start: Float, _ end: Float, across: Float, diameter: Float = 0.09) -> BeamPipeFitter.Fit {
        BeamPipeFitter.Fit(start: SIMD3(across, start, 1), end: SIMD3(across, end, 1), outsideDiameter: diameter,
                          radialRMSError: 0.002, angularCoverageDegrees: 180)
    }
}
