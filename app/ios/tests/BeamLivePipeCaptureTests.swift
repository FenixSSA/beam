// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

/// Replay real depth samples through the writer and detector, then drop the writer without Stop.
@main
enum BeamLivePipeCaptureTests {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var samples: [BeamScanStore.Frame] = []
        try BeamScanStore.Reader(url: fixture).forEachFrame { samples.append($0) }
        precondition(samples.count == 5, "Use the near-wall-front fixture from make_pipe_scan.py.")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = root.appendingPathComponent("interrupted-pipes.beamscan")
        let sidecar = scan.appendingPathComponent("pipe-observations.json")
        var snapshots: [BeamLivePipeObservations.Snapshot] = []

        func makeCapture(restoring: BeamLivePipeObservations.Snapshot = .init()) -> BeamLivePipeCapture {
            BeamLivePipeCapture(scan: scan, enabled: true, restoring: restoring) { _, snapshot in
                snapshots.append(snapshot)
            }
        }

        func makeWriter(_ capture: BeamLivePipeCapture, resuming: Bool = false) throws -> BeamScanStore {
            try BeamScanStore(url: scan, resuming: resuming, framesPerBlock: 2, onWriteEvent: { event in
                switch event {
                case .appended(let frame): capture.stage(frame)
                case .published(let summary): capture.publish(summary)
                }
            })
        }

        func offer(_ index: Int, at time: Double, to writer: BeamScanStore) throws {
            let sample = samples[index]
            let original = sample.metadata
            let metadata = BeamScanStore.Metadata(timestamp: time, cameraToWorld: original.cameraToWorld,
                intrinsics: original.intrinsics, colorWidth: original.colorWidth, colorHeight: original.colorHeight,
                colorFormat: original.colorFormat, yCbCrMatrix: original.yCbCrMatrix, colorPrimaries: original.colorPrimaries,
                transferFunction: original.transferFunction, depthWidth: original.depthWidth,
                depthHeight: original.depthHeight, hasConfidence: original.hasConfidence)
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: sample.packedPixels)
            precondition(writer.offer(at: time) { frame })
            writer.waitForPendingWrites()
        }

        func waitForSnapshot(_ count: Int) {
            let deadline = Date().addingTimeInterval(15)
            while snapshots.count < count && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(snapshots.count == count)
        }

        let capture = makeCapture()
        var writer: BeamScanStore? = try makeWriter(capture)
        let initialIdentity = try BeamScanStore.Reader(url: scan).coordinateFingerprint
        let fingerprint = try unwrap(initialIdentity)

        try offer(0, at: 1, to: writer!)
        precondition(!FileManager.default.fileExists(atPath: sidecar.path))
        try offer(1, at: 2, to: writer!)
        waitForSnapshot(1)
        precondition(snapshots[0].tracks.count == 2 && snapshots[0].tracks.allSatisfy { !$0.isConfirmed })
        precondition(!FileManager.default.fileExists(atPath: sidecar.path))

        try offer(2, at: 3, to: writer!)
        try offer(3, at: 4, to: writer!)
        waitForSnapshot(2)
        let first = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: fingerprint, frameCount: 4)
        precondition(first.tracks.count == 2 && first.tracks.allSatisfy { $0.lastFrame == 4 })
        let firstBytes = try Data(contentsOf: sidecar)
        try offer(3, at: 5, to: writer!)
        try offer(3, at: 6, to: writer!)
        waitForSnapshot(3)
        let throttled = try Data(contentsOf: sidecar)
        precondition(throttled == firstBytes, "Do not rewrite the checkpoint on every frame.")

        try offer(3, at: 9, to: writer!)
        try offer(3, at: 10, to: writer!)
        waitForSnapshot(4)
        let checkpoint = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: fingerprint, frameCount: 8)
        precondition(checkpoint.tracks.map(\.id) == first.tracks.map(\.id))
        precondition(checkpoint.tracks.allSatisfy { $0.lastFrame == 8 })
        try offer(4, at: 11, to: writer!)
        writer = nil
        let reopened = try BeamScanStore.Reader.recoveringLocalRecording(at: scan)
        precondition(reopened.summary.frameCount == 9 && reopened.coordinateFingerprint == fingerprint)
        let restored = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: fingerprint, frameCount: 9)
        precondition(restored.tracks.map(\.id) == checkpoint.tracks.map(\.id))
        precondition(restored.tracks.map(\.fit.start) == checkpoint.tracks.map(\.fit.start))

        let resumedCapture = makeCapture(restoring: restored)
        let resumed = try makeWriter(resumedCapture, resuming: true)
        try offer(3, at: 12, to: resumed)
        try offer(3, at: 13, to: resumed)
        waitForSnapshot(5)
        let finished = DispatchSemaphore(value: 0)
        resumed.finish { result in
            precondition((try? result.get().frameCount) == 11)
            resumedCapture.finish(fingerprint: fingerprint) { finished.signal() }
        }
        precondition(finished.wait(timeout: .now() + 5) == .success)
        let final = try BeamLivePipeObservations.loadSnapshot(from: scan, fingerprint: fingerprint, frameCount: 11)
        precondition(final.tracks.map(\.id) == checkpoint.tracks.map(\.id))
        precondition(final.tracks.allSatisfy { $0.lastFrame == 11 })
        print("Confirmed axes checkpointed at frames 4 and 8. Restored the pending RGB-D frame and extended the same two axes through frame 11.")
    }

    private static func unwrap(_ value: String?) throws -> String {
        guard let value else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }
}
