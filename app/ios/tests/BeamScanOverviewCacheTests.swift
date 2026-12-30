// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation

@main
enum BeamScanOverviewCacheTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("test.beamscan")
        let cache = directory.appendingPathComponent("Caches")
        try record(archive, timestamp: 1, x: 0, resuming: false)
        let reader = try BeamScanStore.Reader(url: archive)
        try verifyGeometryKey(reader)
        try verifyMapFailureBeforeRealignment(reader, directory)
        let first = try open(archive, cache: cache)
        precondition(first.readFrames == 1 && !first.points.isEmpty)

        let reopened = try open(archive, cache: cache)
        try require(reopened.readFrames == 0, "Reopening the scan decoded its RGB-D frames again")
        precondition(reopened.bytes == first.bytes)

        let renamed = directory.appendingPathComponent("renamed.beamscan")
        try FileManager.default.moveItem(at: archive, to: renamed)
        let afterRename = try open(renamed, cache: cache)
        precondition(afterRename.readFrames == 0 && afterRename.bytes == first.bytes)

        let emptyFilter = BeamDepthFilter(maximum: 1)
        let filtered = try open(renamed, cache: cache, filter: emptyFilter)
        precondition(filtered.readFrames == 1 && filtered.points.isEmpty)
        let empty = try open(renamed, cache: cache, filter: emptyFilter)
        precondition(empty.fromCache && empty.readFrames == 0 && empty.points.isEmpty)

        try record(renamed, timestamp: 2, x: 4, resuming: true)
        let continued = try BeamScanStore.Reader(url: renamed)
        precondition(continued.summary.coordinateFingerprint == reader.summary.coordinateFingerprint)
        let firstPass = try BeamGeometryKey.make(reader: continued.previewing(0..<1), filter: BeamDepthFilter())
        let lastPass = try BeamGeometryKey.make(reader: continued.previewing(1..<2), filter: BeamDepthFilter())
        precondition(firstPass != lastPass)
        let cancelled = directory.appendingPathComponent("cancelled")
        var cancel = false
        do {
            _ = try BeamGeometrySource.overview(reader: continued, filter: BeamDepthFilter(),
                                                cacheDirectory: cancelled, while: { !cancel }) {
                cancel = $0 == 1
            }
            preconditionFailure("Cancellation during playback published an overview")
        } catch is CancellationError {}
        precondition(cancel && !FileManager.default.fileExists(atPath: cancelled.path))
        try verifySelectionChangeDuringRead(continued, cache: directory.appendingPathComponent("selection-cache"))
        let appended = try open(renamed, cache: cache)
        precondition(appended.readFrames == 2 && appended.points.count == 2 * first.points.count)
        precondition(appended.points.contains { $0.position.x > 3 })

        let history = renamed.appendingPathComponent("capture-history.json")
        let originalHistory = try Data(contentsOf: history)
        var merged = try JSONSerialization.jsonObject(with: originalHistory) as! [String: Any]
        let starts = merged["starts"] as! [[String: Any]]
        precondition(starts.count == 2)
        merged["starts"] = [starts[0]]
        try JSONSerialization.data(withJSONObject: merged).write(to: history)
        let regrouped = try open(renamed, cache: cache)
        try require(regrouped.readFrames == 2, "Changed pass boundaries reused an unrelated geometry cache")
        try originalHistory.write(to: history)
        _ = try BeamScanStore.Reader.setPass(1, included: false, at: renamed)
        let excluded = try open(renamed, cache: cache)
        precondition(excluded.readFrames == 1 && excluded.bytes == first.bytes)
        _ = try BeamScanStore.Reader.setPass(1, included: true, at: renamed)

        let files = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        precondition(!files.isEmpty)
        for file in files {
            var damaged = try Data(contentsOf: file)
            damaged[damaged.count - 1] ^= 1
            try damaged.write(to: file)
        }
        let rebuilt = try open(renamed, cache: cache)
        precondition(rebuilt.readFrames == 2 && rebuilt.bytes == appended.bytes)

        let block = BeamScanStore.blockURL(1, in: renamed)
        let contents = try Data(contentsOf: block)
        // The size and index remain unchanged. Damage the RGB-D frame header in place.
        var damaged = contents
        damaged[0] = 0
        damaged[1] = 0
        damaged[2] = 0
        damaged[3] = 0
        try damaged.write(to: block)
        do {
            _ = try open(renamed, cache: cache)
            preconditionFailure("A cached cloud masked a damaged RGB-D block")
        } catch BeamScanStore.StoreError.damagedBlock(1) {}

        do {
            let reader = try BeamScanStore.Reader(url: renamed)
            _ = try BeamGeometrySource.overview(reader: reader, filter: BeamDepthFilter(),
                                          cacheDirectory: cache, while: { false }, report: { _ in })
            preconditionFailure("A cancelled cloud load returned points")
        } catch is CancellationError {}

        try verifySameSourceAcrossCaches(directory)
        print("Persistent scan overview tests passed")
    }

    private static func verifySelectionChangeDuringRead(_ reader: BeamScanStore.Reader, cache: URL) throws {
        let archive = reader.url
        var replacement: Result<Data, Error>?
        do {
            _ = try BeamGeometrySource.overview(reader: reader, filter: BeamDepthFilter(),
                                                cacheDirectory: cache, while: { true }) { frames in
                guard frames == 1 else { return }
                replacement = Result {
                    _ = try BeamScanStore.Reader.setPass(1, included: false, at: archive)
                    let latest = try open(archive, cache: cache)
                    precondition(latest.readFrames == 1 && !latest.fromCache)
                    return latest.bytes
                }
            }
            preconditionFailure("A late overview returned the excluded capture pass")
        } catch BeamScanStore.StoreError.invalidIndex {}
        guard let replacement else { preconditionFailure("No selection change during replay") }
        let expected = try replacement.get()
        let current = try open(archive, cache: cache)
        precondition(current.fromCache && current.bytes == expected)
        let entries = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "points" }
        precondition(entries.count == 1)
        // Interrupt the file on a point boundary so a length check alone cannot detect the loss.
        let data = try Data(contentsOf: entries[0])
        try data.dropLast(MemoryLayout<BeamMetalPoint>.stride).write(to: entries[0])
        let recovered = try open(archive, cache: cache)
        precondition(!recovered.fromCache && recovered.readFrames == 1 && recovered.bytes == expected)
        let repaired = try open(archive, cache: cache)
        precondition(repaired.fromCache && repaired.bytes == expected)
        _ = try BeamScanStore.Reader.setPass(1, included: true, at: archive)
    }

    private static func verifyMapFailureBeforeRealignment(_ reader: BeamScanStore.Reader, _ directory: URL) throws {
        let failing = BeamLivePointMap(cacheURL: directory.appendingPathComponent("test.beamscan/blocked.sqlite"))
        let blocked = directory.appendingPathComponent("test.beamscan/blocked.sqlite")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let clean = BeamLivePointMap()
        for map in [clean, failing] {
            let reused = try BeamGeometrySource.restore(reader, filter: BeamDepthFilter(), into: map, around: .zero)
            precondition(reused == 0 && map.error == nil && map.workingSnapshot.archivedPointCount > 0)
        }
        func bytes(_ map: BeamLivePointMap) -> Data {
            map.workingSnapshot.blocks.flatMap { $0.points }.withUnsafeBytes { Data($0) }
        }
        precondition(bytes(failing) == bytes(clean))
    }

    private static func verifyGeometryKey(_ reader: BeamScanStore.Reader) throws {
        let key = try BeamGeometryKey.make(reader: reader, filter: BeamDepthFilter())
        let otherTrajectory = try BeamGeometryKey.make(reader: reader, filter: BeamDepthFilter(), trajectoryID: "refined")
        let otherAlgorithm = try BeamGeometryKey.make(reader: reader, filter: BeamDepthFilter(), algorithm: "next")
        precondition(key != otherTrajectory && key != otherAlgorithm)
        for filter in [BeamDepthFilter(minimum: 0.5), BeamDepthFilter(maximum: 3), BeamDepthFilter(confidence: 2)] {
            let changed = try BeamGeometryKey.make(reader: reader, filter: filter)
            precondition(changed != key)
        }
    }

    private static func verifySameSourceAcrossCaches(_ directory: URL) throws {
        let archive = directory.appendingPathComponent("layers.beamscan")
        let cache = directory.appendingPathComponent("layers-cache")
        // Stride 2 and focal length 64 × depth give a 1/32 m grid on each plane.
        // 2 × 288² occupied 25 mm cells exceed the limit. At 50 mm each grid spans 180² cells.
        try record(archive, timestamp: 1, x: 0, resuming: false, side: 576, depth: 3, focal: 192)
        // The better observation at 2 m must replace this slightly closer, weaker patch.
        try record(archive, timestamp: 2, x: 0, resuming: true, depth: 1.995, focal: 1.995 * 64, confidence: 1)
        try record(archive, timestamp: 3, x: 0, resuming: true, side: 576, depth: 2, focal: 128)

        let reader = try BeamScanStore.Reader(url: archive)
        var originalCount = 0
        for range in [0..<1, 1..<3] {
            let layer = try BeamGeometrySource.overview(reader: reader.previewing(range), filter: BeamDepthFilter(),
                                                        cacheDirectory: nil, while: { true }, report: { _ in })
            precondition(layer.points.count == 288 * 288)
            originalCount += layer.points.count
        }
        precondition(BeamScanOverview.defaultPointLimit == 160_000 && originalCount > BeamScanOverview.defaultPointLimit)

        // Start a second cold read during the first one. Finish and reopen it before
        // the original read can publish, without relying on scheduler timing.
        var completedFirst: Result<Data, Error>?
        let late = try open(archive, cache: cache) { frames in
            guard frames == 1 else { return }
            completedFirst = Result {
                let cold = try open(archive, cache: cache)
                precondition(cold.readFrames == 3 && !cold.fromCache)
                let warm = try open(archive, cache: cache)
                precondition(warm.readFrames == 0 && warm.fromCache && warm.bytes == cold.bytes)
                return cold.bytes
            }
        }
        guard let completedFirst else { preconditionFailure("First cold read skipped frame 1") }
        let expected = try completedFirst.get()
        precondition(!late.fromCache && late.readFrames == 3 && late.bytes == expected)
        let warm = try open(archive, cache: cache)
        precondition(warm.fromCache && warm.readFrames == 0 && warm.bytes == expected)
        let replay = try open(archive, cache: nil)
        precondition(!replay.fromCache && replay.readFrames == 3 && replay.bytes == expected)
        precondition(replay.points.count == 2 * 180 * 180)
        for z: Float in [-3, -2] {
            precondition(replay.points.filter { $0.position.z == z }.count == 180 * 180)
        }
    }

    private static func open(_ archive: URL, cache: URL?, filter: BeamDepthFilter = BeamDepthFilter(),
                             report: (Int) -> Void = { _ in }) throws
        -> (points: [BeamMetalPoint], bytes: Data, readFrames: Int, fromCache: Bool) {
        var frames = 0
        let reader = try BeamScanStore.Reader(url: archive)
        let result = try BeamGeometrySource.overview(reader: reader, filter: filter, cacheDirectory: cache, while: { true }) {
            frames = $0
            report($0)
        }
        return (result.points, result.points.withUnsafeBytes { Data($0) }, frames, result.fromCache)
    }

    private static func record(_ archive: URL, timestamp: TimeInterval, x: Float, resuming: Bool,
                               side: Int = 8, depth: Float = 2, focal: Float = 8, confidence: UInt8 = 2) throws {
        let store = try BeamScanStore(url: archive, resuming: resuming, framesPerBlock: 1)
        let center = Float(side - 1) / 2
        let metadata = BeamScanStore.Metadata(
            timestamp: timestamp, cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, 0, 0, 1],
            intrinsics: [focal, 0, 0, 0, focal, 0, center, center, 1], colorWidth: side, colorHeight: side,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
            colorPrimaries: nil, transferFunction: nil, depthWidth: side, depthHeight: side, hasConfidence: true
        )
        var pixels = Data(repeating: 96, count: side * side)
        pixels.append(Data(repeating: 128, count: side * side / 2))
        pixels.append(contentsOf: [Float](repeating: depth, count: side * side).withUnsafeBytes { Array($0) })
        pixels.append(Data(repeating: confidence, count: side * side))
        let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
        precondition(store.offer(at: timestamp) { frame })
        let done = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 5) == .success)
        _ = try result!.get()
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }
}
