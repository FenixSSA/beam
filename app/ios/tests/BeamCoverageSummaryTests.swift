// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation
import simd

@main
enum BeamCoverageSummaryTests {
    private struct Patch {
        let x: Int
        var half = 10
        var confidence: UInt8? = 2
        var offset = 0
        var z: Float = 2
    }

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        func summarize(_ patches: [Patch], filter: BeamDepthFilter = .init()) throws -> [BeamCoverageSummary.Region] {
            let reader = try record(patches, in: root)
            return try BeamCoverageSummary.regions(reader: reader, filter: filter, while: { true })
        }
        let patch = Patch(x: 0)
        let empty = try summarize([Patch(x: 0, z: 0), Patch(x: 2, z: .nan), Patch(x: 4, half: 1)])
        precondition(empty.isEmpty)
        let filtered = try summarize([patch], filter: BeamDepthFilter(maximum: 1.8))
        precondition(filtered.isEmpty)
        let confirmed = try summarize([patch, Patch(x: 0, offset: 8)])
        precondition(confirmed.isEmpty, "The same surface seen from two different angles should not be flagged")
        let one = try summarize([patch])
        precondition(one.count == 1 && one[0].reason == .oneSide)
        let repeated = try summarize(Array(repeating: patch, count: 8))
        precondition(repeated == one, "Duplicate frames must not supply extra directions or extra area")
        let nearby = try summarize([patch, Patch(x: 0, offset: 1)])
        precondition(nearby.count == 1 && nearby[0].reason == .oneSide)
        let weak = try summarize([Patch(x: 2, confidence: 0), Patch(x: 2, confidence: nil, offset: 8)])
        precondition(weak.count == 1 && weak[0].reason == .weakDepth)
        let upgraded = try summarize([Patch(x: 0, confidence: 0), patch, Patch(x: 0, offset: 8)])
        precondition(upgraded.isEmpty)

        let three = try summarize([Patch(x: 0), Patch(x: 3), Patch(x: 6)])
        precondition(three.count == 3 && Set(three.map { Int($0.position.x.rounded()) }) == [0, 3, 6])
        let views = [Patch(x: 0, half: 5), Patch(x: 3, half: 12, confidence: 0), Patch(x: 6, half: 7),
                     Patch(x: 9, half: 14), Patch(x: 12, half: 18)]
        let reader = try record(views + Array(repeating: views[0], count: 10), in: root)
        let original = try snapshot(reader.url)
        let five = try BeamCoverageSummary.regions(reader: reader, filter: .init(), while: { true })
        precondition(five.count == 3 && Set(five.map { Int($0.position.x.rounded()) }) == [3, 9, 12])
        precondition(five.firstIndex { $0.reason == .weakDepth }! < 2)
        for region in five {
            let frame = try reader.readFrame(inSelectedBlock: region.selectedBlock, at: region.frameInBlock, while: { true })
            let position = region.position
            let cameraX = frame.metadata.cameraToWorld[12]
            precondition(abs(position.x - cameraX) < 0.1 && abs(position.y) < 0.1 && position.z == -2)
            // The returned thumbnail marker must refer to a real sample, not a synthetic centroid.
            let px = (position.x - cameraX) * 32 + 31.5, py = 31.5 - position.y * 32
            precondition(px == px.rounded() && py == py.rounded())
        }
        let preview = try reader.previewing(1..<2)
        let subset = try BeamCoverageSummary.regions(reader: preview, filter: .init(), while: { true })
        precondition(subset.count == 2 && subset.allSatisfy { $0.selectedBlock == 0 })
        precondition(Set(subset.map { Int($0.position.x.rounded()) }) == [6, 9])
        var checks = 0
        do {
            _ = try BeamCoverageSummary.regions(reader: reader, filter: .init()) {
                checks += 1
                return checks < 22
            }
            preconditionFailure("Returned a partial coverage summary after cancellation")
        } catch is CancellationError {}
        let retry = try BeamCoverageSummary.regions(reader: reader, filter: .init(), while: { true })
        let after = try snapshot(reader.url)
        precondition(five == retry && original == after)
        let block = BeamScanStore.blockURL(0, in: reader.url)
        let bytes = try Data(contentsOf: block)
        checks = 0
        do {
            _ = try BeamCoverageSummary.regions(reader: reader, filter: .init()) {
                checks += 1
                if checks == 22 { try! bytes.write(to: block, options: .atomic) }
                return true
            }
            preconditionFailure("A stale coverage summary escaped after block replacement")
        } catch BeamScanTrajectory.Failure.staleInput {}
        print("K04 0/1/3/5 zones, independent views, duplicate suppression, active selection, cancellation and stale input passed")
        if let copies = ProcessInfo.processInfo.environment["BEAM_COVERAGE_COPIES"] {
            try verifyMeasuredPositions(in: URL(fileURLWithPath: copies, isDirectory: true))
        }
    }

    private static func verifyMeasuredPositions(in folder: URL) throws {
        let scans = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "beamscan" }.sorted { $0.path < $1.path }
        precondition(!scans.isEmpty)
        var total = 0
        for (i, scan) in scans.enumerated() {
            try autoreleasepool {
                let reader = try BeamScanStore.Reader(url: scan)
                let start = ProcessInfo.processInfo.systemUptime
                let regions = try BeamCoverageSummary.regions(reader: reader, filter: .init(), while: { true })
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                precondition(regions.count <= 3)
                for region in regions {
                    var found = false
                    try reader.readDepthBlock(region.selectedBlock, while: { true },
                                              selecting: { $0 == region.frameInBlock }) { _, metadata, depth in
                        let geometry = metadata.geometry
                        for y in 0..<depth.height {
                            let row = depth.samples.row(y)
                            for x in 0..<depth.width {
                                let z = row.loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                                if geometry.worldPoint(x: x, y: y, depth: z) == region.position {
                                    found = true
                                    return
                                }
                            }
                        }
                    }
                    precondition(found, "A coverage marker did not resolve to a measured depth pixel")
                }
                total += regions.count
                let weak = regions.filter { $0.reason == .weakDepth }.count
                print("K04 scan \(i + 1), \(reader.summary.frameCount) frames, \(regions.count) zones, \(weak) weak, \(elapsed) ms")
            }
        }
        print("K04 \(scans.count) scans, \(total) regions matched exact source pixels")
    }

    private static func snapshot(_ directory: URL) throws -> [String: Data] {
        let paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: paths.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    private static func record(_ patches: [Patch], in root: URL) throws -> BeamScanStore.Reader {
        let url = root.appendingPathComponent(UUID().uuidString).appendingPathExtension("beamscan")
        let store = try BeamScanStore(url: url, framesPerBlock: 2)
        for (i, patch) in patches.enumerated() {
            store.waitForPendingWrites()
            let x = Float(patch.x) + Float(patch.offset) / 32
            let meta = BeamScanStore.Metadata(
                timestamp: Double(i + 1), cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, 0, 0, 1],
                intrinsics: [64, 0, 0, 0, 64, 0, 32, 32, 1], colorWidth: 64, colorHeight: 64,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
                colorPrimaries: nil, transferFunction: nil, depthWidth: 64, depthHeight: 64,
                hasConfidence: patch.confidence != nil)
            var bytes = Data(repeating: 128, count: 64 * 64 * 3 / 2)
            var samples = Array(repeating: Float.zero, count: 64 * 64)
            for y in -patch.half..<patch.half {
                for x in -patch.half..<patch.half {
                    samples[(y + 32) * 64 + 32 + x - patch.offset] = patch.z
                }
            }
            samples.withUnsafeBytes { bytes.append(contentsOf: $0) }
            if let confidence = patch.confidence { bytes.append(Data(repeating: confidence, count: 64 * 64)) }
            let frame = try BeamScanStore.Frame(metadata: meta, packedPixels: bytes)
            precondition(store.offer(at: meta.timestamp) { frame })
        }
        let done = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()
        return try BeamScanStore.Reader(url: url)
    }
}
