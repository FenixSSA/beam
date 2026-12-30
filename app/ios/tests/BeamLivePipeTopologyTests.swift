// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamLivePipeTopologyTests {
    static func main() throws {
        let elbow = tracked([
            fit(SIMD3(-0.70, 0, 0), SIMD3(-0.09, 0, 0)),
            fit(SIMD3(0, 0.09, 0), SIMD3(0, 0.70, 0))
        ])
        let observedBend = tube(radius: 0.040) { t in
            let a = (t - 1) * Float.pi / 2
            return (SIMD3(-0.09 + 0.09 * cos(a), 0.09 + 0.09 * sin(a), 0), SIMD3(-sin(a), cos(a), 0))
        }
        let wall = (-25...25).flatMap { x in
            (-25...25).map { y in
                BeamPipeFitter.Sample(position: SIMD3(Float(x) * 0.006, Float(y) * 0.006, 0.039), normal: SIMD3(0, 0, 1))
            }
        }
        let center = SIMD3<Float>(0, 0, 1)
        var topology = BeamLivePipeTopology()

        evaluate(&topology, elbow, wall, near: center)
        evaluate(&topology, elbow, wall, near: center)
        precondition(topology.joints.isEmpty, "A nearby plane does not prove a bend")
        evaluate(&topology, elbow, observedBend, near: center, fresh: false)
        evaluate(&topology, elbow, observedBend, near: center, fresh: false)
        precondition(topology.joints.isEmpty, "Old samples cannot promote a suggestion")
        evaluate(&topology, elbow, observedBend, near: center)
        precondition(topology.joints.isEmpty)
        evaluate(&topology, elbow, observedBend, near: center)
        let bend = topology.joints
        precondition(bend.count == 1 && bend[0].kind == .elbow && simd_length(bend[0].position) < 0.0001)
        let saved = try saveAndReload(elbow, joints: bend)
        precondition(saved.joints.map(\.key) == bend.map(\.key) && saved.joints[0].position == bend[0].position)
        var restored = BeamLivePipeTopology(restoring: saved.joints)
        evaluate(&restored, elbow, [], near: SIMD3(4, 1, 1))
        evaluate(&restored, elbow, [], near: center)
        precondition(restored.joints[0].position == bend[0].position, "Leaving and returning must preserve the node")
        evaluate(&restored, Array(elbow.prefix(1)), [], near: center)
        precondition(restored.joints.isEmpty, "The suggestion must disappear if an axis is lost")

        let tee = tracked([
            fit(SIMD3(-0.65, 0, 0), SIMD3(0.65, 0, 0), diameter: 0.090),
            fit(SIMD3(0.02, 0.110, 0), SIMD3(0.02, 0.70, 0), diameter: 0.070)
        ])
        let observedBranch = tube(radius: 0.035) { t in
            (SIMD3(0.02, 0.110 - 0.065 * t, 0), SIMD3(0, -1, 0))
        }
        var branch = BeamLivePipeTopology()
        let incomplete = Array(observedBranch.prefix(observedBranch.count / 2))
        for _ in 0..<2 { evaluate(&branch, tee, incomplete, near: center) }
        precondition(branch.joints.isEmpty, "An unmeasured gap cannot become a tee")
        for _ in 0..<2 { evaluate(&branch, tee, observedBranch, near: center) }
        precondition(branch.joints.count == 1 && branch.joints[0].kind == .tee)
        precondition(branch.joints[0].ports[0].location == .interior && branch.joints[0].ports[1].location == .start)
        precondition(simd_distance(branch.joints[0].position, SIMD3(0.02, 0, 0)) < 0.0001)

        func observeMissingBranch() {
            branch.update(tracks: tee, equipment: [], near: center, observesFreeSpace: { _ in true }) { visit in
                observedBranch.forEach { visit($0, true) }
            }
        }
        observeMissingBranch()
        precondition(branch.joints.count == 1, "One contradictory frame can be noise")
        observeMissingBranch()
        precondition(branch.joints.isEmpty, "Repeated free space supersedes the older proposal")
        observeMissingBranch()
        observeMissingBranch()
        precondition(branch.joints.isEmpty, "Fresh background prevents stale surface samples confirming the fitting")
        verifyFreeSpaceProjection()
        try verifyAxisRetraction()

        let parallel = tracked([
            fit(SIMD3(-0.4, 0, 0), SIMD3(0.4, 0, 0)),
            fit(SIMD3(-0.4, 0.13, 0), SIMD3(0.4, 0.13, 0))
        ])
        var unconnected = BeamLivePipeTopology()
        for _ in 0..<2 { evaluate(&unconnected, parallel, observedBend + observedBranch, near: center) }
        precondition(unconnected.joints.isEmpty, "Two parallel pipes must remain independent")
        print("Live elbow, tee, incomplete and planar evidence, archive, stable revisits and parallel pipes passed.")
    }

    private static func verifyAxisRetraction() throws {
        let size = 64
        let intrinsics = simd_float3x3(columns: (SIMD3(52, 0, 0), SIMD3(0, 52, 0), SIMD3(32, 32, 1)))
        let geometry = BeamLiDARGeometry(intrinsics: intrinsics, imageSize: SIMD2(size, size),
                                         depthSize: SIMD2(size, size), cameraToWorld: matrix_identity_float4x4)
        let fit = BeamPipeFitter.Fit(start: SIMD3(-0.28, 0, -1), end: SIMD3(0.28, 0, -1),
                                    outsideDiameter: 0.09, radialRMSError: 0.002, angularCoverageDegrees: 180)
        let pointsBehindCamera = BeamPipeFitter.Fit(start: SIMD3(-0.28, 0, 1), end: SIMD3(0.28, 0, 1),
                                                   outsideDiameter: 0.09, radialRMSError: 0.002, angularCoverageDegrees: 180)
        func update(_ tracker: inout BeamLivePipeTracker, frame: Int, depth: Float, confidence: UInt8,
                    fits: [BeamPipeFitter.Fit] = [], partial: Bool = false) -> Bool {
            var depths = [Float](repeating: depth, count: size * size)
            if partial {
                for y in 0..<size {
                    for x in 0..<(size / 2) { depths[y * size + x] = 0.8 }
                }
            }
            let confidenceMap = [UInt8](repeating: confidence, count: depths.count)
            return depths.withUnsafeBytes { d in
                confidenceMap.withUnsafeBytes { c in
                    let depthPlane = BeamPixelPlane(address: d.baseAddress!, rowBytes: size * 4, widthBytes: size * 4, height: size)
                    let confidencePlane = BeamPixelPlane(address: c.baseAddress!, rowBytes: size, widthBytes: size, height: size)
                    let pixels = BeamDepthPixels(samples: depthPlane, confidence: confidencePlane)
                    return tracker.update(fits, frame: frame) {
                        BeamLivePipeTracker.observesFreeSpace(for: $0, depth: pixels, geometry: geometry)
                    }
                }
            }
        }
        var tracker = BeamLivePipeTracker()
        let endOn = BeamPipeFitter.Fit(start: SIMD3(0, 0, -0.8), end: SIMD3(0, 0, -1.2),
                                      outsideDiameter: 0.09, radialRMSError: 0.002, angularCoverageDegrees: 180)
        tracker.update([fit, pointsBehindCamera, endOn], frame: 1)
        tracker.update([fit, pointsBehindCamera, endOn], frame: 2)
        let hiddenIDs = tracker.tracks.dropFirst().map(\.id)
        for frame in 3...10 { precondition(!update(&tracker, frame: frame, depth: 1.4, confidence: 1)) }
        for frame in 11...15 { precondition(!update(&tracker, frame: frame, depth: 0.8, confidence: 2)) }
        for frame in 16...20 { precondition(!update(&tracker, frame: frame, depth: 1.4, confidence: 2, partial: true)) }
        precondition(tracker.tracks.count == 3)
        precondition(!update(&tracker, frame: 21, depth: 1.4, confidence: 2, fits: [fit]))
        precondition(!update(&tracker, frame: 22, depth: 1.4, confidence: 2))
        precondition(!update(&tracker, frame: 22, depth: 1.4, confidence: 2), "Duplicate frames must not count")
        precondition(!update(&tracker, frame: 23, depth: 0.97, confidence: 2, fits: [fit]))
        precondition(!update(&tracker, frame: 24, depth: 1.4, confidence: 2))
        precondition(!update(&tracker, frame: 25, depth: 1.4, confidence: 2))
        precondition(update(&tracker, frame: 26, depth: 1.4, confidence: 2, fits: [fit]))
        precondition(tracker.tracks.map(\.id) == hiddenIDs, "Out-of-view and end-on pipes must survive")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try BeamLivePipeObservations.save(tracker.tracks, to: directory, fingerprint: "fixture")
        try BeamLivePipeObservations.save([], to: directory, fingerprint: "fixture", nextTrackID: tracker.nextID)
        let restored = try BeamLivePipeObservations.loadSnapshot(from: directory, fingerprint: "fixture", frameCount: 26)
        precondition(restored.tracks.isEmpty, "An empty checkpoint must replace the previous axes")
        var resumed = BeamLivePipeTracker(restoring: restored.tracks, nextID: restored.nextTrackID)
        resumed.update([fit], frame: 27)
        precondition(resumed.tracks.first?.id == tracker.nextID, "An erased detection ID must not be reused after continuation")
    }

    private static func verifyFreeSpaceProjection() {
        let size = 8
        let intrinsics = simd_float3x3(columns: (SIMD3(6, 0, 0), SIMD3(0, 6, 0), SIMD3(4, 4, 1)))
        let geometry = BeamLiDARGeometry(intrinsics: intrinsics, imageSize: SIMD2(size, size),
                                         depthSize: SIMD2(size, size), cameraToWorld: matrix_identity_float4x4)
        var meters = [Float](repeating: 1.4, count: size * size)
        var confidence = [UInt8](repeating: 2, count: meters.count)
        let index = size * (size / 2) + size / 2

        func isEmpty(_ point: SIMD3<Float>) -> Bool {
            meters.withUnsafeBytes { m in
                confidence.withUnsafeBytes { c in
                    let depth = BeamPixelPlane(address: m.baseAddress!, rowBytes: size * 4, widthBytes: size * 4, height: size)
                    let confidence = BeamPixelPlane(address: c.baseAddress!, rowBytes: size, widthBytes: size, height: size)
                    return BeamLivePipeTopology.observesFreeSpace(at: point,
                        depth: BeamDepthPixels(samples: depth, confidence: confidence), geometry: geometry)
                }
            }
        }
        let expectedNode = SIMD3<Float>(0, 0, -0.7)
        precondition(isEmpty(expectedNode))
        precondition(!isEmpty(SIMD3(0, 0, -1.5)), "Occluded space is unknown")
        meters[index] = 0.68
        precondition(!isEmpty(expectedNode), "The central ray sees a nearby surface")
        meters[index] = 1.4
        confidence[index] = 0
        precondition(!isEmpty(expectedNode), "Low confidence is not evidence")
    }

    private static func fit(_ a: SIMD3<Float>, _ b: SIMD3<Float>, diameter: Float = 0.080) -> BeamPipeFitter.Fit {
        .init(start: a, end: b, outsideDiameter: diameter, radialRMSError: 0.002, angularCoverageDegrees: 185)
    }

    private static func tracked(_ fits: [BeamPipeFitter.Fit]) -> [BeamLivePipeTracker.Track] {
        var tracker = BeamLivePipeTracker()
        for n in 1...3 { tracker.update(fits, frame: n) }
        return tracker.tracks
    }

    private static func tube(radius: Float,
                             station: (Float) -> (SIMD3<Float>, SIMD3<Float>)) -> [BeamPipeFitter.Sample] {
        let front = SIMD3<Float>(0, 0, 1)
        return (0...40).flatMap { step in
            let (center, tangent) = station(Float(step) / 40)
            let side = simd_normalize(simd_cross(tangent, front))
            return (-5...5).map { i in
                let angle = Float(i) * Float.pi / 20
                let normal = cos(angle) * front + sin(angle) * side
                return BeamPipeFitter.Sample(position: center + radius * normal, normal: normal)
            }
        }
    }

    private static func evaluate(_ state: inout BeamLivePipeTopology, _ tracks: [BeamLivePipeTracker.Track],
                                 _ samples: [BeamPipeFitter.Sample], near camera: SIMD3<Float>, fresh: Bool = true) {
        state.update(tracks: tracks, equipment: [], near: camera) { visit in
            samples.forEach { visit($0, fresh) }
        }
    }

    private static func saveAndReload(_ tracks: [BeamLivePipeTracker.Track],
                                      joints: [BeamLivePipeTopology.Joint]) throws -> BeamLivePipeObservations.Snapshot {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try BeamLivePipeObservations.save(tracks, joints: joints, to: folder, fingerprint: "fitting")
        let snapshot = try BeamLivePipeObservations.loadSnapshot(from: folder, fingerprint: "fitting", frameCount: 3)
        let file = folder.appendingPathComponent("pipe-observations.json")
        let data = try Data(contentsOf: file)
        guard var archive = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        archive.removeValue(forKey: "joints")
        for version in 1...2 {
            archive["version"] = version
            try JSONSerialization.data(withJSONObject: archive).write(to: file, options: .atomic)
            let older = try BeamLivePipeObservations.loadSnapshot(from: folder, fingerprint: "fitting", frameCount: 3)
            precondition(older.tracks.map(\.id) == tracks.map(\.id) && older.joints.isEmpty)
        }
        return snapshot
    }
}
