// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamLivePipeReplayTests {
    private struct Record: Encodable {
        let frame: Int
        let timestamp: Double
        let fittingSeconds: Double
        let fits: [BeamPipeFitter.Fit]
        let tracks: [BeamLivePipeTracker.Track]
        let joints: [BeamLivePipeTopology.Joint]
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 5, let stride = Int(args[2]), stride > 0,
              let first = Int(args[3]), let last = Int(args[4]), first >= 0, first <= last else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let scan = URL(fileURLWithPath: args[1], isDirectory: true)
        let reader = try BeamScanStore.Reader(url: scan)
        let encoder = JSONEncoder()
        var detector = BeamLivePipeDetector()
        var tracker = BeamLivePipeTracker()
        var topology = BeamLivePipeTopology()
        var frame = 0
        try reader.forEachDepthFrame(while: { frame <= last }, selecting: { metadata -> (Int, BeamScanStore.Metadata)? in
            defer { frame += 1 }
            guard frame >= first, frame <= last, (frame - first).isMultiple(of: stride) else { return nil }
            return (frame, metadata)
        }) { entry, depth in
            let started = ProcessInfo.processInfo.systemUptime
            let geometry = entry.1.geometry
            let fits = detector.update(depth: depth, geometry: geometry)
            let observesFreeSpace: (SIMD3<Float>) -> Bool = {
                BeamLivePipeTopology.observesFreeSpace(at: $0, depth: depth, geometry: geometry)
            }
            tracker.update(fits, frame: entry.0) {
                BeamLivePipeTracker.observesFreeSpace(for: $0, depth: depth, geometry: geometry)
            }
            let p = geometry.cameraToWorld.columns.3
            topology.update(tracks: tracker.tracks, equipment: [], near: SIMD3(p.x, p.y, p.z),
                            observesFreeSpace: observesFreeSpace) { visit in
                detector.visitSurfaceSamples(visit)
            }
            let record = Record(frame: entry.0, timestamp: entry.1.timestamp,
                                fittingSeconds: ProcessInfo.processInfo.systemUptime - started,
                                fits: fits, tracks: tracker.tracks, joints: topology.joints)
            FileHandle.standardOutput.write(try encoder.encode(record))
            FileHandle.standardOutput.write(Data([10]))
        }
    }
}
