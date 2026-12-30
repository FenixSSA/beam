/*
 * Copyright (c) 2026, Beam contributors
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 *  * Redistributions of source code must retain the above copyright notice,
 *    this list of conditions and the following disclaimer.
 *  * Redistributions in binary form must reproduce the above copyright notice,
 *    this list of conditions and the following disclaimer in the documentation
 *    and/or other materials provided with the distribution.
 *  * Neither the name of the copyright holder nor the names of its contributors
 *    may be used to endorse or promote products derived from this software without
 *    specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
 * ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE
 * LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 */

import Compression
import CoreVideo
import CryptoKit
import Foundation
import simd

@main
struct BeamScanStoreTests {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        verifyCapturePoseRounding()
        try verifyOfferAndCommitTimeline(directory: directory)
        try verifyArchiveEncodings(directory: directory)
        try verifyCompactArchive(directory: directory)
        try verifyCompactPaddedRows(directory: directory)
        try verifyRoundTrip(directory: directory)
        try verifyInterruptedTail(directory: directory)
        try verifyCaptureHistory(directory: directory)
        try verifyResumeVersions(directory: directory)
        try verifyResumeInterruptedWrite(directory: directory)
        try verifyAnnotationContinuity(directory: directory)
        try verifyCoordinateFingerprintValidation(directory: directory)
        try verifyCoveragePublication(directory: directory)
        try verifyFirstFramePublication(directory: directory)
        try verifyTimedBlockPublication(directory: directory)
        try verifyPoseAdmission(directory: directory)
        verifyCapturePace()
        try verifyDetailPhotos(directory: directory)
        try verifyImportPreservesGeometryIdentity(directory: directory)
        try verifyRecovery(directory: directory)
        try verifyWriteFailure(directory: directory)
        try verifyFailedAppendKeepsPrefix(directory: directory)
        try verifyPublishCrashWindow(directory: directory)
        try verifyBackpressure(directory: directory)
        try verifySerialWriter(directory: directory)
        try verifyLongScan(directory: directory)
        print("BeamScanStore tests passed")
    }

    private static func verifyDetailPhotos(directory: URL) throws {
        let source = directory.appendingPathComponent("detail-source.beamscan")
        let target = directory.appendingPathComponent("detail-copy.beamscan")
        let store = try BeamScanStore(url: source)
        let frame = try makeFrame(timestamp: 1, confidence: true)
        precondition(store.offerStatus(at: 1, cameraPose: matrix_identity_float4x4) { frame } == .accepted)
        _ = try finish(store)
        let pose = BeamScanStore.archivePose(capturePose(x: 2))!
        let photo = BeamScanStore.DetailPhoto(timestamp: 2, cameraToWorld: pose,
                                             intrinsics: [100, 0, 0, 0, 100, 0, 50, 50, 1],
                                             heic: Data([1, 2, 3]))
        precondition(BeamScanStore.DetailPhoto.files(in: source).isEmpty)
        try photo.save(in: source)
        let reader = try BeamScanStore.Reader(url: source)
        try reader.copyCommittedScan(to: target)
        let copiedFiles = BeamScanStore.DetailPhoto.files(in: target)
        precondition(copiedFiles.count == 1)
        let copied = try BeamScanStore.DetailPhoto.read(copiedFiles[0])
        precondition(copied.timestamp == photo.timestamp && copied.cameraToWorld == pose)
        precondition(copied.intrinsics == photo.intrinsics && copied.heic == photo.heic)
        let wide = BeamScanStore.DetailPhoto.Pair.Image(timestamp: 2.25, width: 1280, height: 720,
                                                        intrinsics: nil, heic: Data([4]))
        let ultraWide = BeamScanStore.DetailPhoto.Pair.Image(timestamp: 2.251, width: 1280, height: 720,
                                                             intrinsics: nil, heic: Data([5]))
        let sourceFile = BeamScanStore.DetailPhoto.files(in: source)[0]
        try photo.withPair(.init(wide: wide, ultraWide: ultraWide)).save(in: source, replacing: sourceFile)
        precondition(BeamScanStore.DetailPhoto.files(in: source).count == 1)
        let pairCopy = directory.appendingPathComponent("pair-copy.beamscan")
        try reader.copyCommittedScan(to: pairCopy)
        let paired = try BeamScanStore.DetailPhoto.read(BeamScanStore.DetailPhoto.files(in: pairCopy)[0])
        precondition(copied.version == 1 && copied.pair == nil)
        precondition(paired.version == 2 && paired.pair?.wide.heic == Data([4]))
        precondition(paired.pair?.ultraWide.heic == Data([5]))
        let reopened = try BeamScanStore.Reader(url: target)
        precondition(reopened.originalSummary.frameCount == 1)
    }

    private static func capturePose(x: Float = 0, angle: Float = 0) -> simd_float4x4 {
        var pose = simd_float4x4(simd_quatf(angle: angle * .pi / 180, axis: SIMD3(0, 1, 0)))
        pose.columns.3.x = x
        return pose
    }

    private static func verifyPoseAdmission(directory: URL) throws {
        let url = directory.appendingPathComponent("pose-admission.beamscan")
        let queue = DispatchQueue(label: "test.pose-admission")
        let store = try BeamScanStore(url: url, maximumPendingFrames: 1, publishFirstFrame: true, writingOn: queue)
        let origin = capturePose()
        let moved = capturePose(x: 0.09)
        let next = capturePose(x: 0.18)
        let turned = capturePose(x: 0.18, angle: 7)

        func offer(_ store: BeamScanStore, at time: TimeInterval, pose: simd_float4x4) throws -> BeamScanStore.Admission {
            let frame = try makeFrame(timestamp: time, confidence: true, cameraPose: pose)
            return store.offerStatus(at: time, cameraPose: pose) { frame }
        }

        queue.suspend()
        let first = try offer(store, at: 1, pose: origin)
        precondition(first == .accepted)
        precondition(store.offerStatus(at: 1.25, cameraPose: moved) { fatalError("maximum write rate") } == .skipped)
        precondition(store.offerStatus(at: 2, cameraPose: capturePose(x: 0.12)) { fatalError("backpressure") } == .backpressure)
        queue.resume()
        store.waitForPendingWrites()
        precondition(store.offerStatus(at: 1.5, cameraPose: capturePose(x: 0.04)) { fatalError("small shift") } == .skipped)
        let translation = try offer(store, at: 2, pose: moved)
        precondition(translation == .accepted, "Skipped and backpressured poses cannot move the baseline")
        store.waitForPendingWrites()
        precondition(store.offerStatus(at: 3, cameraPose: next) { nil } == .unavailable)
        let retried = try offer(store, at: 4, pose: next)
        precondition(retried == .accepted, "A failed copy cannot move the baseline")
        store.waitForPendingWrites()
        precondition(store.offerStatus(at: 5, cameraPose: capturePose(x: 0.18, angle: 4)) { fatalError("small turn") } == .skipped)
        let rotation = try offer(store, at: 6, pose: turned)
        precondition(rotation == .accepted, "A turn can qualify without translation")
        let stationaryTimes = (1...20).map { 6 + Double($0) / 2 }
        for time in stationaryTimes {
            precondition(store.offerStatus(at: time, cameraPose: turned) { fatalError("stationary duplicate") } == .skipped)
        }
        let adaptive = try finish(store)
        precondition(adaptive.frameCount == 4)

        let timer = try BeamScanStore(url: directory.appendingPathComponent("timer-admission.beamscan"))
        let periodicOffers: [(TimeInterval, simd_float4x4)] = [(1, origin), (2, moved), (4, next), (6, turned)]
            + stationaryTimes.map { ($0, turned) }
        for (time, pose) in periodicOffers {
            let frame = try makeFrame(timestamp: time, confidence: true, cameraPose: pose)
            precondition(timer.offer(at: time) { frame })
            timer.waitForPendingWrites()
        }
        let periodic = try finish(timer)
        precondition(periodic.frameCount == 24 && adaptive.byteCount < periodic.byteCount)

        let reopened = try BeamScanStore(url: url, resuming: true)
        let resumed = try offer(reopened, at: 0, pose: turned)
        precondition(resumed == .accepted, "A new pass saves its first frame in the same pose")
        _ = try finish(reopened)
        var timestamps: [TimeInterval] = []
        try BeamScanStore.Reader(url: url).forEachFrame { timestamps.append($0.metadata.timestamp) }
        precondition(timestamps == [1, 2, 4, 6, 6.5])
        print("Pose admission archived \(adaptive.frameCount) frames (\(adaptive.byteCount) bytes), compared with \(periodic.frameCount) periodic frames (\(periodic.byteCount) bytes).")
    }

    private static func verifyCapturePace() {
        var pace = BeamCapturePace()
        for index in 0...10 {
            let time = Double(index) / 20
            let pose = capturePose(x: Float(time) * 0.6, angle: Float(time) * 20)
            precondition(!pace.observe(at: time, pose: pose), "Ordinary motion needs no warning")
        }
        // Fast sweeps in the recorded scan reached around 40–50°/s with normal tracking.
        for (speed, turn) in [(1.05 as Float, 0 as Float), (0.34, 42)] {
            pace = BeamCapturePace()
            _ = pace.observe(at: 0, pose: capturePose())
            var warned = false
            let latest = capturePose(x: speed * 0.4, angle: turn * 0.4)
            for index in 1...8 {
                let time = Double(index) / 20
                warned = pace.observe(at: time, pose: capturePose(x: speed * Float(time), angle: turn * Float(time)))
            }
            precondition(warned, "A brisk walk or quick sweep must warn while tracking is still normal")
            precondition(pace.observe(at: 0.55, pose: latest), "A brief slowdown should not flicker")
            for index in 12...21 {
                _ = pace.observe(at: Double(index) / 20, pose: latest)
            }
            precondition(pace.observe(at: 1.10, pose: latest), "The banner must stay visible long enough to read")
            for index in 23...41 {
                _ = pace.observe(at: Double(index) / 20, pose: latest)
            }
            precondition(!pace.observe(at: 2.1, pose: latest), "Steady recovery clears the warning")
        }
        pace = BeamCapturePace()
        precondition(pace.observe(at: 0, pose: nil, excessiveMotion: true), "Honor ARKit's motion feedback immediately")
        precondition(pace.observe(at: 0.2, pose: nil))
        precondition(!pace.observe(at: 1.5, pose: capturePose()))
        precondition(!pace.observe(at: 2, pose: capturePose(x: 8)), "Ignore pose jumps across tracking gaps")
        precondition(!pace.observe(at: 1.95, pose: capturePose(x: -8)), "Ignore out-of-order samples")
        precondition(!pace.observe(at: 2.05, pose: capturePose(x: 8.01)))
    }

    private static func verifyCoveragePublication(directory: URL) throws {
        let url = directory.appendingPathComponent("coverage.beamscan")
        let queue = DispatchQueue(label: "test.coverage-writer")
        var timestamps: [TimeInterval] = []
        var published: [[TimeInterval]] = []
        let store = try BeamScanStore(url: url, framesPerBlock: 2, maximumPendingFrames: 2, writingOn: queue,
                                      onWriteEvent: { event in
            switch event {
            case .appended(let frame):
                timestamps.append(frame.metadata.timestamp)
            case .published(let summary):
                var onDisk: [TimeInterval] = []
                let reader = try! BeamScanStore.Reader(url: url)
                try! reader.forEachFrame { onDisk.append($0.metadata.timestamp) }
                precondition(onDisk == timestamps && summary.frameCount == onDisk.count)
                published.append(onDisk)
            }
        })
        let first = try makeFrame(timestamp: 1, confidence: true)
        let second = try makeFrame(timestamp: 2, confidence: true)
        queue.suspend()
        precondition(store.offer(at: 1) { first })
        precondition(store.offerStatus(at: 1.1) { fatalError("cadence") } == .skipped)
        precondition(store.offerStatus(at: 1.9) { nil } == .unavailable)
        precondition(store.offer(at: 2) { second })
        precondition(store.offerStatus(at: 3) { fatalError("backpressure") } == .backpressure)
        precondition(timestamps.isEmpty && published.isEmpty)
        queue.resume()
        store.waitForPendingWrites()
        precondition(published == [[1, 2]])
        let third = try makeFrame(timestamp: 4, confidence: true)
        precondition(store.offer(at: 4) { third })
        store.waitForPendingWrites()
        precondition(timestamps == [1, 2, 4] && published == [[1, 2]])
        _ = try finish(store)
        precondition(published == [[1, 2], [1, 2, 4]])
    }

    private static func verifyOfferAndCommitTimeline(directory: URL) throws {
        let url = directory.appendingPathComponent("timeline.beamscan")
        let queue = DispatchQueue(label: "timeline")
        var events: [(String, [String: Any])] = []
        let store = try BeamScanStore(url: url, framesPerBlock: 2, writingOn: queue,
                                      diagnostics: { events.append(($0, $1)) })
        queue.suspend()
        for i in 1...3 {
            let frame = try makeFrame(timestamp: Double(i), confidence: true)
            precondition(store.offerStatus(at: Double(i)) { frame } == .accepted)
            if i == 1 {
                precondition(store.offerStatus(at: 1.1) { fatalError() } == .skipped)
                precondition(store.offerStatus(at: 1.8) { nil } == .unavailable)
            }
        }
        precondition(store.queuedFrames == 3 && events.isEmpty)
        precondition(store.offerStatus(at: 4) { fatalError() } == .backpressure)
        queue.resume()
        let summary = try finish(store)
        precondition(events.map { $0.0 } == ["frame_written", "frame_written", "block_published", "frame_written", "block_published"])
        let clocks = events.compactMap { $0.1["capture_s"] as? Double }
        precondition(clocks == [1, 2, 3])
        precondition(events.last?.1["frames"] as? Int == summary.frameCount)
        precondition(events.last?.1["blocks"] as? Int == summary.blockCount)
        precondition(store.queuedFrames == 0)
    }

    private static func verifyFirstFramePublication(directory: URL) throws {
        for compact in [false, true] {
            let url = directory.appendingPathComponent("first-frame-\(compact).beamscan")
            var published: [Int] = []
            let store = try BeamScanStore(url: url, framesPerBlock: 2, compactColor: compact, publishFirstFrame: true,
                                          onWriteEvent: { event in
                if case .published(let summary) = event { published.append(summary.frameCount) }
            })
            for (index, expected) in [[1], [1], [1, 3], [1, 3]].enumerated() {
                let timestamp = Double(index + 1)
                let frame = try makeFrame(timestamp: timestamp, confidence: true, colorWidth: 320, colorHeight: 256)
                precondition(store.offer(at: timestamp) { frame })
                store.waitForPendingWrites()
                let reader = try BeamScanStore.Reader(url: url)
                guard published == expected, reader.summary.frameCount == expected.last else {
                    throw NSError(domain: "BeamScanStoreTests", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "First-frame publication expected \(expected), got \(published)."])
                }
                var poses: [TimeInterval] = []
                try reader.forEachPose(while: { true }) { time, _ in poses.append(time) }
                precondition(poses == (1...expected.last!).map(Double.init))
            }
            _ = try finish(store)
            precondition(published == [1, 3, 4])
        }
    }

    private static func verifyTimedBlockPublication(directory: URL) throws {
        let url = directory.appendingPathComponent("timed-publication.beamscan")
        let publication = DispatchSemaphore(value: 0)
        var published: [Int] = []
        var appended: [TimeInterval] = []
        let delay = BeamScanStore.liveBlockPublicationDelay
        let store = try BeamScanStore(url: url, framesPerBlock: 2, publishFirstFrame: true, maximumBlockDelay: delay,
                                      onWriteEvent: { event in
            switch event {
            case .appended(let frame): appended.append(frame.metadata.timestamp)
            case .published(let summary):
                published.append(summary.frameCount)
                publication.signal()
            }
        })

        func offer(_ time: TimeInterval, x: Float, expected: BeamScanStore.Admission = .accepted) throws {
            let pose = capturePose(x: x)
            let frame = try makeFrame(timestamp: time, confidence: true, cameraPose: pose)
            precondition(store.offerStatus(at: time, cameraPose: pose) { frame } == expected)
            store.waitForPendingWrites()
        }

        try offer(1, x: 0)
        precondition(publication.wait(timeout: .now()) == .success)
        try offer(2, x: 0.2)
        try offer(3, x: 0.2, expected: .skipped)
        precondition(publication.wait(timeout: .now() + 3) == .success,
                     "Pausing after moving must publish the second frame before Stop")
        var times: [TimeInterval] = []
        try BeamScanStore.Reader(url: url).forEachPose(while: { true }) { time, _ in times.append(time) }
        precondition(times == [1, 2] && published == [1, 2])

        try offer(4, x: 0.4)
        try offer(5, x: 0.6)
        precondition(publication.wait(timeout: .now()) == .success && published == [1, 2, 4],
                     "A full block publishes immediately")

        // The deadline from frame 4 must not publish a different block opened by frame 6.
        precondition(publication.wait(timeout: .now() + delay / 2) == .timedOut)
        let started = ProcessInfo.processInfo.systemUptime
        try offer(6, x: 0.8)
        precondition(publication.wait(timeout: .now() + 3) == .success)
        precondition(ProcessInfo.processInfo.systemUptime - started >= delay - 0.05,
                     "A full block's stale deadline must not publish the next short block")

        try offer(7, x: 1)
        let summary = try finish(store)
        precondition(summary.frameCount == 6 && published == [1, 2, 4, 5, 6])
        precondition(appended == [1, 2, 4, 5, 6, 7], "Publication cannot append an extra camera frame")
        times.removeAll()
        try BeamScanStore.Reader(url: url).forEachPose(while: { true }) { time, _ in times.append(time) }
        precondition(times == appended, "Finishing must store a waiting short block exactly once")

        let cancelURL = directory.appendingPathComponent("cancel-timed-publication.beamscan")
        let cancelled = try BeamScanStore(url: cancelURL, framesPerBlock: 2, maximumBlockDelay: delay)
        let frame = try makeFrame(timestamp: 1, confidence: true)
        precondition(cancelled.offer(at: 1) { frame })
        cancelled.waitForPendingWrites()
        let discarded = try finish(cancelled, cancel: true)
        let reopened = try BeamScanStore.Reader(url: cancelURL)
        precondition(discarded.frameCount == 0 && reopened.summary.frameCount == 0 &&
                     !FileManager.default.fileExists(atPath: cancelURL.appendingPathComponent("pending.rgbd").path))
    }

    private static func verifyImportPreservesGeometryIdentity(directory: URL) throws {
        let source = directory.appendingPathComponent("annotated.beamscan")
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        let frame = try makeFrame(timestamp: 1, confidence: true)
        precondition(store.offer(at: 1) { frame })
        _ = try finish(store)

        // Existing measurements refer to the digest of these exact index bytes.
        let manifest = source.appendingPathComponent("index.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest))
        let original = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try original.write(to: manifest, options: .atomic)
        let snapshot = try BeamScanStore.Reader(url: source)

        // A reader copies the committed snapshot it opened, even if the source index is replaced later.
        let replaced = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        try replaced.write(to: manifest, options: .atomic)
        let imported = directory.appendingPathComponent("imported-annotated.beamscan")
        try snapshot.copyCommittedScan(to: imported)
        let copied = try Data(contentsOf: imported.appendingPathComponent("index.json"))
        guard copied == original else {
            throw NSError(domain: "Import changed index bytes used by saved measurements", code: 1)
        }
        let current = try Data(contentsOf: manifest)
        precondition(current == replaced)
    }

    private static func verifyCapturePoseRounding() {
        var pose = simd_float4x4(columns: (
            SIMD4(0, 1, 0, 0.0000001), SIMD4(-1, 0, 0, -0.0000001),
            SIMD4(0, 0, 1, 0.0000002), SIMD4(1.5, -2.25, 3.5, Float(1).nextDown)
        ))
        precondition(BeamScanStore.archivePose(pose) == [
            0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 1.5, -2.25, 3.5, 1
        ])
        let cameraToSession = simd_float4x4(columns: (
            SIMD4(0, 1, 0, 0), SIMD4(-1, 0, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(1.5, -2.25, 3.5, 1)
        ))
        let archiveFromSession = simd_float4x4(columns: (
            SIMD4(0, 1, 0, 0), SIMD4(-1, 0, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(8, 4, -2, 1)
        ))
        precondition(BeamScanStore.archivePose(cameraToSession, archiveFromSession: archiveFromSession) == [
            -1, 0, 0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 10.25, 5.5, 1.5, 1
        ])
        pose.columns.0.w = 0.001
        precondition(BeamScanStore.archivePose(pose) == nil)
        pose.columns.0.w = 0
        pose.columns.3.w = .nan
        precondition(BeamScanStore.archivePose(pose) == nil)
    }

    private static func verifyArchiveEncodings(directory: URL) throws {
        let reference = try makeFrame(timestamp: 1, confidence: true, colorWidth: 34)
        let metadata = reference.metadata
        let rawMetadata = BeamScanStore.Metadata(
            timestamp: 2, cameraToWorld: metadata.cameraToWorld, intrinsics: metadata.intrinsics,
            colorWidth: 2, colorHeight: 2, colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: metadata.yCbCrMatrix, colorPrimaries: nil, transferFunction: nil,
            depthWidth: 3, depthHeight: 1, hasConfidence: true
        )
        let rawFrame = try BeamScanStore.Frame(metadata: rawMetadata, packedPixels:
            Data([253, 1, 2, 254, 10, 245, 0x13, 0x37, 0xc0, 0x7f, 0, 0, 0, 0x80, 0, 0, 0x80, 0x3f, 2, 1, 0]))
        let url = directory.appendingPathComponent("encodings.beamscan")
        let store = try BeamScanStore(url: url, framesPerBlock: 1)
        let width = metadata.colorWidth
        let height = metadata.colorHeight
        let lumaCount = width * height
        let colorCount = lumaCount * 3 / 2
        var pixels = reference.packedPixels
        for index in 0..<colorCount {
            let row = index < lumaCount ? index / width : (index - lumaCount) / width
            let base = index < lumaCount ? 241 : 97
            pixels[index] = UInt8(truncatingIfNeeded: base + index % width * 17 + row * 48)
        }
        let predictedFrame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
        precondition(store.offer(at: 1) { predictedFrame })
        precondition(store.offer(at: 2) { rawFrame })
        _ = try finish(store)
        let indexURL = url.appendingPathComponent("index.json")
        let indexData = try Data(contentsOf: indexURL)
        var index = try JSONSerialization.jsonObject(with: indexData) as! [String: Any]
        precondition(index["version"] as? Int == 2, "The new encoding requires archive version 2")
        let blockURL = url.appendingPathComponent("block-0.rgbd")
        let block = try Data(contentsOf: blockURL)
        let words = block.withUnsafeBytes { header in
            (Int(UInt32(littleEndian: header.loadUnaligned(as: UInt32.self))),
             UInt32(littleEndian: header.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
        }
        precondition(words.1 == 2, "Compressible color must use the new encoding")
        let rawBlock = try Data(contentsOf: url.appendingPathComponent("block-1.rgbd"))
        precondition(rawBlock.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) } == 0)
        let payloadOffset = 12 + words.0
        let compressed = Data(block.dropFirst(payloadOffset))
        var predicted = Data(count: pixels.count)
        let written = predicted.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZFSE)
            }
        }
        precondition(written == pixels.count)
        for i in pixels.indices {
            let firstRow = i < width || (lumaCount..<(lumaCount + width)).contains(i)
            let expected = firstRow || i >= colorCount ? pixels[i] : pixels[i] &- pixels[i - width]
            precondition(predicted[i] == expected, "Predictor must only subtract the previous row of the same color plane")
        }
        let reader = try BeamScanStore.Reader(url: url)
        let expected = [pixels, rawFrame.packedPixels]
        var actual = [Data]()
        try reader.forEachFrame { actual.append($0.packedPixels) }
        precondition(actual == expected)
        try checkDepthFrames(reader)
        var timestamps = [TimeInterval]()
        try reader.forEachPose(while: { true }) { timestamp, _ in timestamps.append(timestamp) }
        precondition(timestamps == [1, 2])

        var damaged = block
        damaged.replaceSubrange(payloadOffset..<damaged.count,
                                with: repeatElement(UInt8(0), count: compressed.count))
        try damaged.write(to: blockURL)
        do {
            try reader.forEachFrame { _ in fatalError("Damaged predictor data must not yield a frame") }
            fatalError("Damaged predictor data was accepted")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}

        index["version"] = 1
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        try block.write(to: blockURL)
        do {
            try BeamScanStore.Reader(url: url).forEachPose(while: { true }) { _, _ in fatalError("Archive version 1 must reject encoding 2") }
            fatalError("Archive version 1 accepted encoding 2")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}

        var legacy = Data(count: pixels.count)
        let encodedLength = legacy.withUnsafeMutableBytes { dst in
            pixels.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZFSE)
            }
        }
        precondition(encodedLength > 0 && encodedLength < pixels.count)
        let legacyHeader = [UInt32(words.0), UInt32(encodedLength), 1].map(\.littleEndian)
        var legacyBlock = legacyHeader.withUnsafeBytes { Data($0) }
        legacyBlock.append(block[12..<payloadOffset])
        legacyBlock.append(legacy.prefix(encodedLength))
        try legacyBlock.write(to: blockURL)
        var blocks = index["blocks"] as! [[String: Any]]
        blocks[0]["bytes"] = legacyBlock.count
        index["blocks"] = blocks
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        actual.removeAll()
        try BeamScanStore.Reader(url: url).forEachFrame { actual.append($0.packedPixels) }
        precondition(actual == expected, "Version 1 must still decode raw and unfiltered LZFSE frames")
        try checkDepthFrames(BeamScanStore.Reader(url: url))
    }

    private static func verifyCompactArchive(directory: URL) throws {
        let url = directory.appendingPathComponent("compact.beamscan")
        let store = try BeamScanStore(url: url, framesPerBlock: 1, compactColor: true)
        let original = try makeFrame(timestamp: 1, confidence: true, colorWidth: 320, colorHeight: 256)
        let tiny = try makeFrame(timestamp: 2, confidence: false, colorWidth: 2, colorHeight: 2)
        precondition(store.offer(at: 1) { original })
        precondition(store.offer(at: 2) { tiny })
        _ = try finish(store)

        let indexURL = url.appendingPathComponent("index.json")
        let indexData = try Data(contentsOf: indexURL)
        var index = try JSONSerialization.jsonObject(with: indexData) as! [String: Any]
        precondition(index["version"] as? Int == 3)
        let compactBlock = url.appendingPathComponent("block-0.rgbd")
        let compactBytes = try Data(contentsOf: compactBlock)
        let metadataCount = Int(compactBytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        let payloadOffset = 12 + metadataCount
        let encoding = compactBytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        }
        precondition(encoding == 3, "A supported large frame must use the HEIF path")
        let reader = try BeamScanStore.Reader(url: url)
        var timestamps = [TimeInterval]()
        try reader.forEachPose(while: { true }) { timestamp, _ in timestamps.append(timestamp) }
        precondition(timestamps == [1, 2])
        try reader.readBlock(0) { decoded in
            let colorBytes = original.metadata.colorWidth * original.metadata.colorHeight * 3 / 2
            precondition(decoded.packedPixels.suffix(from: colorBytes) == original.packedPixels.suffix(from: colorBytes))
            precondition(decoded.metadata.cameraToWorld == original.metadata.cameraToWorld)
            precondition(decoded.metadata.intrinsics == original.metadata.intrinsics)
            precondition(decoded.metadata.colorFormat == original.metadata.colorFormat)
            precondition(decoded.metadata.timestamp == original.metadata.timestamp)
            let points = decoded.makePointCloud()
            precondition(points.map(\.position) == original.makePointCloud().map(\.position))
            precondition(points.allSatisfy { $0.color.x > 0.95 && $0.color.y < 0.05 && $0.color.z < 0.05 })
        }
        try reader.readBlock(1) { precondition($0.packedPixels == tiny.packedPixels, "Tiny HEIF must fall back losslessly") }
        try reader.copyCommittedScan(to: directory.appendingPathComponent("compact-copy.beamscan"))
        try checkDepthFrames(reader)
        let colorCount = Int(compactBytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: payloadOffset, as: UInt32.self))
        })
        let colorStart = payloadOffset + 4
        var damagedColor = compactBytes
        damagedColor.replaceSubrange(colorStart..<colorStart + colorCount, with: [UInt8](repeating: 0, count: colorCount))
        try damagedColor.write(to: compactBlock)
        var geometryOnly = 0
        try reader.forEachDepthFrame(while: { true }, selecting: { $0.timestamp == 1 ? $0 : nil }) { metadata, depth in
            let offset = metadata.colorWidth * metadata.colorHeight * 3 / 2
            precondition(Self.geometryBytes(depth) == original.packedPixels.suffix(from: offset))
            geometryOnly += 1
        }
        precondition(geometryOnly == 1, "Select and read depth from v3 without decoding color")
        do {
            try reader.readBlock(0) { _ in preconditionFailure("Damaged color in a full read must fail") }
            preconditionFailure("Invalid HEIF was accepted")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}


        var malformed = compactBytes
        malformed.replaceSubrange(payloadOffset..<payloadOffset + 4, with: [UInt8](repeating: 255, count: 4))
        try malformed.write(to: compactBlock)
        do {
            try reader.readBlock(0) { _ in preconditionFailure("Malformed HEIF lengths must fail before decode") }
            preconditionFailure("A malformed compact frame was accepted")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}
        do {
            try reader.forEachDepthFrame(while: { true }, selecting: { $0 }) { _, _ in
                preconditionFailure("The depth reader must validate where the color section ends")
            }
            preconditionFailure("A malformed compact frame was accepted")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}

        // Recreate a legacy archive without a local writer marker. The two-block
        // writer's last marker cannot describe this simulated first-block crash.
        try FileManager.default.removeItem(at: url.appendingPathComponent(".recording-tail.json"))
        try FileManager.default.removeItem(at: BeamScanStore.blockURL(1, in: url))
        index["blocks"] = []
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        var interrupted = compactBytes
        interrupted.append(compactBytes.prefix(15))
        try interrupted.write(to: compactBlock)
        let reopened = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
        precondition(reopened.summary.frameCount == 1)
        let recoveredBlock = try Data(contentsOf: compactBlock)
        precondition(recoveredBlock == compactBytes)
    }

    private static func verifyCompactPaddedRows(directory: URL) throws {
        let url = directory.appendingPathComponent("compact-padded.beamscan")
        let width = 318, height = 254
        let lumaCount = width * height
        let fixture = try makeFrame(timestamp: 1, confidence: true, colorWidth: width, colorHeight: height)
        var pixels = fixture.packedPixels
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for row in 0..<height {
                let start = bytes.baseAddress!.advanced(by: row * width)
                let level: UInt8 = row < height / 2 ? 48 : 192
                start.initializeMemory(as: UInt8.self, repeating: level, count: width)
            }
            bytes.baseAddress!.advanced(by: lumaCount).initializeMemory(as: UInt8.self,
                                                                         repeating: 128, count: lumaCount / 2)
        }
        let patterned = try BeamScanStore.Frame(metadata: fixture.metadata, packedPixels: pixels)
        let writer = try BeamScanStore(url: url, framesPerBlock: 1, compactColor: true)
        precondition(writer.offer(at: 1) { patterned })
        _ = try finish(writer)
        let encoded = try Data(contentsOf: BeamScanStore.blockURL(0, in: url))
        precondition(encoded.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) } == 3)
        try BeamScanStore.Reader(url: url).readBlock(0) { decoded in
            let colorSize = lumaCount * 3 / 2
            precondition(decoded.packedPixels.count == pixels.count)
            precondition(decoded.packedPixels.suffix(from: colorSize) == pixels.suffix(from: colorSize))
            decoded.withPixels { color, _ in
                for x: Float in [0.1, 0.9] {
                    let top = color.color(uv: SIMD2(x, 0.2))
                    let bottom = color.color(uv: SIMD2(x, 0.8))
                    precondition(simd_reduce_max(top) < 0.30 && simd_reduce_min(bottom) > 0.65)
                }
            }
        }
    }

    private static func checkDepthFrames(_ reader: BeamScanStore.Reader) throws {
        var reference: [TimeInterval: Data] = [:]
        var fullMetadata: [Data] = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try reader.forEachFrame { frame in
            reference[frame.metadata.timestamp] = frame.withPixels { _, depth in geometryBytes(depth) }
            fullMetadata.append(try encoder.encode(frame.metadata))
        }
        var headers: [Data] = []
        try reader.forEachMetadata(while: { true }) { headers.append(try encoder.encode($0)) }
        precondition(headers == fullMetadata, "Header-only reads must preserve complete metadata and frame order")
        var result: [TimeInterval: Data] = [:]
        try reader.forEachDepthFrame(while: { true }, selecting: { $0.timestamp }) { time, depth in
            result[time] = geometryBytes(depth)
        }
        precondition(result == reference, "Depth-only and complete reads must preserve the same bytes")
        var visits = 0
        do {
            try reader.forEachDepthFrame(while: { visits < 1 }, selecting: { $0.timestamp }) { _, _ in visits += 1 }
            preconditionFailure("A cancelled depth traversal must throw")
        } catch is CancellationError {
            precondition(visits == 1)
        }
        visits = 0
        do {
            try reader.forEachMetadata(while: { visits < 1 }) { _ in visits += 1 }
            preconditionFailure("A cancelled metadata traversal must throw")
        } catch is CancellationError {
            precondition(visits == 1)
        }
    }

    private static func geometryBytes(_ depth: BeamDepthPixels) -> Data {
        var packed = Data(bytes: depth.samples.address, count: depth.width * depth.height * MemoryLayout<Float>.stride)
        if let confidence = depth.confidence {
            packed.append(Data(bytes: confidence.address, count: depth.width * depth.height))
        }
        return packed
    }

    private static func verifyRoundTrip(directory: URL) throws {
        let url = directory.appendingPathComponent("round-trip.beamscan")
        let queue = DispatchQueue(label: "test.scan-round-trip")
        let store = try BeamScanStore(url: url, framesPerBlock: 2, writingOn: queue)
        let first = try makeFrame(timestamp: 10, confidence: true)
        let second = try makeFrame(timestamp: 11, confidence: false)
        precondition(store.offer(at: 10) { first })
        precondition(store.offer(at: 11) { second })
        store.waitForPendingWrites()
        let snapshot = try BeamScanStore.Reader(url: url)
        precondition(snapshot.summary.frameCount == 2 && snapshot.summary.blockCount == 1)
        precondition(snapshot.summary.byteCount < Int64(first.packedPixels.count + second.packedPixels.count),
                     "Repetitive RGB-D test data should compress")
        let third = try makeFrame(timestamp: 12, confidence: true)
        precondition(store.offer(at: 12) { third })
        let summary = try finish(store)
        precondition(summary.frameCount == 3 && summary.blockCount == 2)
        precondition(snapshot.summary.frameCount == 2, "Readers only see the committed snapshot they opened")

        let reader = try BeamScanStore.Reader(url: url)
        var index = 0
        let expected = [first, second, third]
        try reader.forEachFrame { actual in
            let frame = expected[index]
            precondition(actual.packedPixels == frame.packedPixels)
            precondition(actual.metadata.timestamp == frame.metadata.timestamp)
            precondition(actual.metadata.intrinsics == frame.metadata.intrinsics)
            precondition(actual.metadata.cameraToWorld == frame.metadata.cameraToWorld)
            precondition(actual.metadata.yCbCrMatrix == frame.metadata.yCbCrMatrix)
            precondition(actual.metadata.hasConfidence == frame.metadata.hasConfidence)
            let points = actual.makePointCloud()
            precondition(points.count == 2)
            precondition(simd_distance(points[0].position, SIMD4(1, 4.5, 5.75, 1)) < 0.00001)
            precondition(simd_distance(points[0].position, points[1].position) == 1)
            precondition(points.allSatisfy { $0.color.x > 0.98 && $0.color.y < 0.01 && $0.color.z < 0.01 })
            let higherConfidence = actual.makePointCloud(filter: BeamDepthFilter(confidence: 2))
            precondition(higherConfidence.count == (frame.metadata.hasConfidence ? 1 : 2))
            index += 1
        }
        precondition(index == 3)
        var limited = 0
        try reader.forEachFrame(while: { limited < 1 }) { _ in limited += 1 }
        precondition(limited == 1)

        let indexPath = url.appendingPathComponent("index.json")
        let indexBeforeRetry = try Data(contentsOf: indexPath)
        do {
            _ = try BeamScanStore(url: url)
            fatalError("Existing storage must never be reused or overwritten")
        } catch let error as POSIXError {
            precondition(error.code == .EEXIST)
        }
        let indexAfterRetry = try Data(contentsOf: indexPath)
        precondition(indexBeforeRetry == indexAfterRetry)
        var indexFields = try JSONSerialization.jsonObject(with: indexBeforeRetry) as! [String: Any]
        indexFields["version"] = 999
        try JSONSerialization.data(withJSONObject: indexFields).write(to: indexPath)
        do {
            _ = try BeamScanStore.Reader(url: url)
            fatalError("Unknown storage versions must be rejected")
        } catch BeamScanStore.StoreError.unsupportedFormat(999) {}
    }

    private static func verifyInterruptedTail(directory: URL) throws {
        // Build real archives with both an unindexed block and a torn frame.
        for committed in [0, 2] {
            let url = directory.appendingPathComponent("tail-\(committed).beamscan")
            var store: BeamScanStore? = try BeamScanStore(url: url, framesPerBlock: 2)
            for i in 1...(committed + 1) {
                let frame = try makeFrame(timestamp: Double(i), confidence: true)
                precondition(store!.offer(at: Double(i)) { frame })
                store!.waitForPendingWrites()
            }
            let active = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
            precondition(active.summary.frameCount == committed, "Recovery must leave an active writer alone")
            store = nil
            let pending = url.appendingPathComponent("pending.rgbd")
            let valid = try Data(contentsOf: pending)
            let tail = committed == 0 ? pending : url.appendingPathComponent("block-1.rgbd")
            if tail != pending { try FileManager.default.moveItem(at: pending, to: tail) }
            try (valid + valid.prefix(8)).write(to: tail)
            let recovered = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
            precondition(recovered.summary.frameCount == committed + 1, "The final complete frame before a torn header must survive")
            try verifyCommittedPrefix(url: url, count: committed + 1)
            let published = url.appendingPathComponent("block-\(committed / 2).rgbd")
            let result = try Data(contentsOf: published)
            precondition(result == valid, "Recovery must preserve the encoded RGB-D bytes exactly")
            let retried = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
            precondition(retried.summary.frameCount == committed + 1 && retried.summary.byteCount == recovered.summary.byteCount)
        }
    }


    private static func verifyCaptureHistory(directory: URL) throws {
        let url = directory.appendingPathComponent("history.beamscan")
        func record(_ times: [Double], resuming: Bool) throws -> BeamScanStore.Summary {
            let store = try BeamScanStore(url: url, resuming: resuming, framesPerBlock: 2)
            for time in times {
                let frame = try makeFrame(timestamp: time, confidence: true)
                precondition(store.offer(at: time) { frame })
                store.waitForPendingWrites()
            }
            return try finish(store)
        }
        func timestamps(_ reader: BeamScanStore.Reader) throws -> [Double] {
            var times: [Double] = []
            try reader.forEachFrame { times.append($0.metadata.timestamp) }
            return times
        }
        _ = try record([1, 2], resuming: false)
        _ = try record([3, 4], resuming: true)
        _ = try record([], resuming: true)
        _ = try record([40, 41], resuming: true)
        let sourceIndex = try Data(contentsOf: url.appendingPathComponent("index.json"))
        let original = try BeamScanStore.Reader(url: url)
        let passes = try original.capturePasses()
        precondition(passes.map(\.blocks) == [0..<1, 1..<2, 2..<3])
        precondition(passes.allSatisfy { !$0.inferred })
        let filtered = try BeamScanStore.Reader.setPass(1, included: false, at: url)
        precondition(filtered.summary.frameCount == 4 && filtered.summary.blockCount == 2)
        let includedTimes = try timestamps(filtered)
        precondition(includedTimes == [1, 2, 40, 41])
        var secondBlock: [Double] = []
        try filtered.readBlock(1) { secondBlock.append($0.metadata.timestamp) }
        precondition(secondBlock == [40, 41])
        var poses: [Double] = []
        try filtered.forEachPose(while: { true }) { time, _ in poses.append(time) }
        precondition(poses == includedTimes)
        var depthTimes: [Double] = []
        try filtered.forEachDepthFrame(while: { true }, selecting: { $0.timestamp }) { time, _ in
            depthTimes.append(time)
        }
        precondition(depthTimes == includedTimes)
        let solo = try timestamps(filtered.previewing(passes[1].blocks))
        precondition(solo == [3, 4])
        let all = try timestamps(filtered.previewing())
        precondition(all == [1, 2, 3, 4, 40, 41])
        precondition(filtered.selectionKey != nil && original.selectionKey == nil)
        precondition(filtered.overviewFingerprint(while: { true }) != original.overviewFingerprint(while: { true }))
        precondition(filtered.coordinateFingerprint == original.coordinateFingerprint)
        let unchangedIndex = try Data(contentsOf: url.appendingPathComponent("index.json"))
        precondition(sourceIndex == unchangedIndex)

        let copy = directory.appendingPathComponent("history-copy.beamscan")
        try filtered.copyCommittedScan(to: copy)
        let imported = try BeamScanStore.Reader(url: copy)
        let importedTimes = try timestamps(imported)
        let importedAll = try timestamps(imported.previewing())
        precondition(importedTimes == includedTimes && importedAll == all)

        let withoutLatest = try BeamScanStore.Reader.setPass(2, included: false, at: url)
        precondition(!withoutLatest.includesLastPass)
        do {
            _ = try BeamScanStore.Reader.setPass(0, included: false, at: url)
            fatalError("The working scan must retain one pass")
        } catch BeamScanStore.StoreError.lastIncludedPass {}
        let resumed = try record([42, 43], resuming: true)
        precondition(resumed.frameCount == 4 && resumed.blockCount == 2)
        let updated = try BeamScanStore.Reader(url: url)
        precondition(updated.includesLastPass)
        let updatedTimes = try timestamps(updated)
        precondition(updatedTimes == [1, 2, 42, 43])
        _ = try BeamScanStore.Reader.setPass(1, included: true, at: url)
        let restored = try BeamScanStore.Reader.setPass(2, included: true, at: url)
        let restoredTimes = try timestamps(restored)
        precondition(restored.selectionKey == nil && restoredTimes == all + [42, 43])

        // Simulate a legacy archive without a history sidecar.
        try FileManager.default.removeItem(at: copy.appendingPathComponent("capture-history.json"))
        let legacy = try BeamScanStore.Reader(url: copy)
        let estimated = try legacy.capturePasses()
        precondition(estimated.map(\.blocks) == [0..<2, 2..<3] && estimated.allSatisfy(\.inferred))
        let legacyFiltered = try BeamScanStore.Reader.setPass(2, included: false, at: copy)
        let legacyIncluded = try timestamps(legacyFiltered)
        precondition(legacyIncluded == [1, 2, 3, 4])
    }

    private static func verifyResumeVersions(directory: URL) throws {
        for version in 1...3 {
            let url = directory.appendingPathComponent("resume-v\(version).beamscan")
            let index = url.appendingPathComponent("index.json")
            let initial = try BeamScanStore(url: url, framesPerBlock: 1, compactColor: version == 3)
            let originalFrame = try makeFrame(timestamp: 500, confidence: true)
            precondition(initial.offer(at: 500) { originalFrame })
            _ = try finish(initial)
            let oldBlock = BeamScanStore.blockURL(0, in: url)
            var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
            manifest["coordinateFingerprint"] = nil
            if version == 1 {
                // A version 1 fixture stores the same frame with encoding 0 and omits the optional identity.
                let metadata = try JSONEncoder().encode(originalFrame.metadata)
                let header = [UInt32(metadata.count), UInt32(originalFrame.packedPixels.count), 0].map(\.littleEndian)
                let rawBlock = header.withUnsafeBytes { Data($0) } + metadata + originalFrame.packedPixels
                try rawBlock.write(to: oldBlock)
                manifest["version"] = 1
                manifest["blocks"] = [["frames": 1, "bytes": rawBlock.count]]
            }
            try JSONSerialization.data(withJSONObject: manifest, options: .prettyPrinted).write(to: index, options: .atomic)
            let originalIndex = try Data(contentsOf: index)
            let originalBlock = try Data(contentsOf: oldBlock)
            let checkpoint = url.appendingPathComponent("world-map.test")
            let checkpointBytes = Data([2, 3, 5, 7])
            try checkpointBytes.write(to: checkpoint)
            let untouched = try BeamScanStore(url: url, resuming: true)
            _ = try finish(untouched, cancel: true)
            let indexAfterCancel = try Data(contentsOf: index)
            precondition(indexAfterCancel == originalIndex)
            let snapshot = try BeamScanStore.Reader(url: url)
            precondition(snapshot.coordinateFingerprint == nil)
            var accepted: [BeamScanStore.Frame] = []
            var published: [Int] = []
            let resumed = try BeamScanStore(url: url, resuming: true, framesPerBlock: 8, compactColor: version != 3,
                                            publishFirstFrame: true,
                                            onWriteEvent: { event in
                switch event {
                case .appended(let frame): accepted.append(frame)
                case .published(let summary): published.append(summary.frameCount)
                }
            })
            precondition(resumed.usesCompactColor == (version == 3),
                         "Diagnostics must report the continued archive format instead of the current preference")
            do {
                _ = try BeamScanStore(url: url, resuming: true)
                fatalError("A second writer acquired the recording directory")
            } catch BeamScanStore.StoreError.recordingInUse {}
            let first = try makeFrame(timestamp: 2, confidence: false)
            precondition(resumed.offer(at: 2) { first })
            resumed.waitForPendingWrites()
            precondition(published == [2], "The first continued keyframe must be published immediately")
            precondition(resumed.offerStatus(at: 2.1) { fatalError("Resuming must preserve source cadence") } == .skipped)
            precondition(resumed.offerStatus(at: 1) { fatalError("Reordered capture times must stay rejected") } == .skipped)
            let second = try makeFrame(timestamp: 3.75, confidence: true)
            precondition(resumed.offer(at: 3.75) { second })
            let summary = try finish(resumed)
            precondition(summary.frameCount == 3 && summary.blockCount == 3)
            precondition(published == [2, 3] && accepted.map { $0.metadata.timestamp } == [500.5, 502.25])
            let savedBlock = try Data(contentsOf: oldBlock)
            let savedCheckpoint = try Data(contentsOf: checkpoint)
            precondition(savedBlock == originalBlock && savedCheckpoint == checkpointBytes)
            let reader = try BeamScanStore.Reader(url: url)
            let identity = sha256(originalIndex)
            precondition(reader.coordinateFingerprint == identity && snapshot.summary.frameCount == 1)
            var onDisk: [BeamScanStore.Frame] = []
            try reader.readBlock(1) { onDisk.append($0) }
            try reader.readBlock(2) { onDisk.append($0) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            for (event, saved) in zip(accepted, onDisk) {
                let eventMetadata = try encoder.encode(event.metadata)
                let savedMetadata = try encoder.encode(saved.metadata)
                precondition(eventMetadata == savedMetadata && event.packedPixels == saved.packedPixels)
            }
            var poses: [TimeInterval] = []
            try reader.forEachPose(while: { true }) { time, _ in poses.append(time) }
            precondition(poses == [500, 500.5, 502.25])
            let savedIndex = try Data(contentsOf: index)
            let json = try JSONSerialization.jsonObject(with: savedIndex) as! [String: Any]
            precondition(json["version"] as? Int == version)

            let later = try BeamScanStore(url: url, resuming: true)
            let unshifted = try makeFrame(timestamp: 600, confidence: false)
            precondition(later.offer(at: 600) { unshifted })
            _ = try finish(later)
            let reopened = try BeamScanStore.Reader(url: url)
            var times: [TimeInterval] = []
            try reopened.forEachFrame { times.append($0.metadata.timestamp) }
            precondition(times == [500, 500.5, 502.25, 600] && reopened.coordinateFingerprint == identity)
        }
    }

    private static func verifyResumeInterruptedWrite(directory: URL) throws {
        let url = directory.appendingPathComponent("resume-interrupted.beamscan")
        var original: BeamScanStore? = try BeamScanStore(url: url, framesPerBlock: 2)
        for time in [20.0, 21.0, 22.0] {
            let frame = try makeFrame(timestamp: time, confidence: true)
            precondition(original!.offer(at: time) { frame })
            original!.waitForPendingWrites()
        }
        original = nil
        let originalFingerprint = try BeamScanStore.Reader(url: url).coordinateFingerprint
        precondition(originalFingerprint != nil)
        let originalBlock = try Data(contentsOf: BeamScanStore.blockURL(0, in: url))
        let pending = url.appendingPathComponent("pending.rgbd")
        let validTail = try Data(contentsOf: pending)
        let numbered = BeamScanStore.blockURL(1, in: url)
        let torn = try FileHandle(forWritingTo: pending)
        try torn.seekToEnd()
        try torn.write(contentsOf: validTail.prefix(6))
        try torn.close()
        try FileManager.default.moveItem(at: pending, to: numbered)
        // An extra torn pending file must not block the next append or be presented as a frame.
        try Data([255, 1, 255]).write(to: pending)

        let resumed = try BeamScanStore(url: url, resuming: true, framesPerBlock: 1)
        let recoveredReader = try BeamScanStore.Reader(url: url)
        precondition(recoveredReader.summary.frameCount == 3)
        let archivedTail = try Data(contentsOf: numbered)
        precondition(archivedTail == validTail)
        precondition(recoveredReader.coordinateFingerprint == originalFingerprint)
        let newFrame = try makeFrame(timestamp: 1, confidence: false)
        precondition(resumed.offer(at: 1) { newFrame })
        _ = try finish(resumed)
        let final = try BeamScanStore.Reader(url: url)
        var times: [TimeInterval] = []
        try final.forEachFrame { times.append($0.metadata.timestamp) }
        precondition(times == [20, 21, 22, 22.5])
        let after = try Data(contentsOf: BeamScanStore.blockURL(0, in: url))
        precondition(after == originalBlock && final.coordinateFingerprint == recoveredReader.coordinateFingerprint)
        let children = try FileManager.default.contentsOfDirectory(atPath: url.path)
        precondition(children.filter { $0.hasPrefix(".interrupted-") }.count == 1)
        let copy = directory.appendingPathComponent("continued-copy.beamscan")
        try final.copyCommittedScan(to: copy)
        let clonedReader = try BeamScanStore.Reader(url: copy)
        precondition(clonedReader.coordinateFingerprint == final.coordinateFingerprint && clonedReader.summary.frameCount == 4)
    }

    private static func verifyAnnotationContinuity(directory: URL) throws {
        let legacyDirectory = directory.appendingPathComponent("legacy-axes")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: false)
        for mode in ["continue", "recover", "continue-recover"] {
            let scan = directory.appendingPathComponent("annotated-\(mode).beamscan")
            var writer: BeamScanStore? = try BeamScanStore(url: scan, framesPerBlock: 2)
            for timestamp in [1.0, 2.0] {
                let frame = try makeFrame(timestamp: timestamp, confidence: true)
                precondition(writer!.offer(at: timestamp) { frame })
                writer!.waitForPendingWrites()
            }
            let index = scan.appendingPathComponent("index.json")
            let identity = try BeamScanStore.Reader(url: scan).coordinateFingerprint!
            let key = BeamPipeGeometryKey(variant: .originalScan, fingerprint: identity)
            let axis = BeamPipeFitter.Fit(start: SIMD3(1, 2, 3), end: SIMD3(1, 3, 3), outsideDiameter: 0.09,
                                         radialRMSError: 0.001, angularCoverageDegrees: 180)

            let attrs = try FileManager.default.attributesOfItem(atPath: index.path)
            let device = (attrs[.systemNumber] as! NSNumber).uint64Value
            let inode = (attrs[.systemFileNumber] as! NSNumber).uint64Value
            let created = (attrs[.creationDate] as! Date).timeIntervalSince1970.bitPattern
            let name = sha256(Data("\(device):\(inode):\(created)".utf8))
            let legacy = legacyDirectory.appendingPathComponent(name).appendingPathExtension("json")
            let entry: [String: Any] = [
                "geometry": try JSONSerialization.jsonObject(with: JSONEncoder().encode(key)),
                "axes": try JSONSerialization.jsonObject(with: JSONEncoder().encode([axis])),
            ]
            let legacyBytes = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]])
            try legacyBytes.write(to: legacy)
            let initialStore = try BeamPipeAnnotationStore(scan: scan, legacyDirectory: legacyDirectory)
            let initialNetwork = try initialStore.loadNetwork(for: key)
            let originalID = initialNetwork.segments.first!.id
            let measurements = scan.appendingPathComponent("measurements.json")
            let savedMeasurement = try JSONSerialization.data(withJSONObject: [
                "version": 2, "geometry": entry["geometry"]!, "lines": [
                    ["start": [1, 2, 3], "end": [1, 3, 3]]
                ]
            ])
            try savedMeasurement.write(to: measurements)

            if mode != "continue" {
                let frame = try makeFrame(timestamp: 3, confidence: true)
                precondition(writer!.offer(at: 3) { frame })
                writer!.waitForPendingWrites()
            }
            writer = nil

            var preservationCalls = 0
            let preserveAnnotations = {
                preservationCalls += 1
                try BeamPipeAnnotationStore(scan: scan, legacyDirectory: legacyDirectory).prepareForIndexReplacement()
            }
            let reader: BeamScanStore.Reader
            if mode == "recover" {
                reader = try BeamScanStore.Reader.recoveringLocalRecording(at: scan, beforeReplacingIndex: preserveAnnotations)
            } else {
                let resumed = try BeamScanStore(url: scan, resuming: true, beforeResuming: preserveAnnotations)
                let frame = try makeFrame(timestamp: 4, confidence: true)
                precondition(resumed.offer(at: 4) { frame })
                _ = try finish(resumed)
                reader = try BeamScanStore.Reader(url: scan)
            }
            precondition(preservationCalls == 1 && reader.coordinateFingerprint == identity)
            precondition(reader.summary.frameCount == (mode == "continue-recover" ? 4 : 3))
            let reopened = try BeamPipeAnnotationStore(scan: scan, legacyDirectory: legacyDirectory)
            let restored = try reopened.loadNetwork(for: key)
            let preservedLegacy = try Data(contentsOf: legacy)
            let reopenedMeasurements = try Data(contentsOf: measurements)
            precondition(reopenedMeasurements == savedMeasurement)
            guard restored.segments.first?.id == originalID,
                  restored.segments.first?.measurement.start == axis.start,
                  restored.segments.first?.measurement.end == axis.end,
                  preservedLegacy == legacyBytes else {
                throw NSError(domain: "Beam annotation continuity: \(mode) lost the saved pipe axis", code: 1)
            }
        }
    }

    private static func verifyCoordinateFingerprintValidation(directory: URL) throws {
        let url = directory.appendingPathComponent("bad-coordinate-fingerprint.beamscan")
        let store = try BeamScanStore(url: url)
        _ = try finish(store)
        let indexURL = url.appendingPathComponent("index.json")
        var index = try JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as! [String: Any]
        index["coordinateFingerprint"] = String(repeating: "A", count: 64)
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)
        do {
            _ = try BeamScanStore.Reader(url: url)
            fatalError("A malformed coordinate fingerprint was accepted")
        } catch BeamScanStore.StoreError.invalidIndex {}
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyRecovery(directory: URL) throws {
        let url = directory.appendingPathComponent("interrupted.beamscan")
        let queue = DispatchQueue(label: "test.scan-interrupt")
        var store: BeamScanStore? = try BeamScanStore(url: url, framesPerBlock: 2, writingOn: queue)
        for timestamp in [1.0, 2.0, 3.0] {
            let frame = try makeFrame(timestamp: timestamp, confidence: true)
            precondition(store!.offer(at: timestamp) { frame })
        }
        store!.waitForPendingWrites()
        store = nil
        let pending = url.appendingPathComponent("pending.rgbd")
        precondition(FileManager.default.fileExists(atPath: pending.path))
        let orphan = url.appendingPathComponent("block-1.rgbd")
        // Simulate a second interruption after renaming a complete block and before replacing the index.
        try FileManager.default.copyItem(at: pending, to: orphan)
        try verifyCommittedPrefix(url: url, count: 2)
        let imported = directory.appendingPathComponent("imported.beamscan")
        let reader = try BeamScanStore.Reader(url: url)
        try reader.copyCommittedScan(to: imported)
        try verifyCommittedPrefix(url: imported, count: 2)
        let originalBlock = try Data(contentsOf: url.appendingPathComponent("block-0.rgbd"))
        let copiedBlock = try Data(contentsOf: imported.appendingPathComponent("block-0.rgbd"))
        precondition(originalBlock == copiedBlock)
        for name in ["pending.rgbd", "block-1.rgbd"] {
            precondition(!FileManager.default.fileExists(atPath: imported.appendingPathComponent(name).path))
            precondition(FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path))
        }
        let cancelledCopy = directory.appendingPathComponent("cancelled-import.beamscan")
        do {
            try reader.copyCommittedScan(to: cancelledCopy, while: { false })
            fatalError("Import must be cancellable")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: cancelledCopy.path))

        let cancelledURL = directory.appendingPathComponent("cancelled.beamscan")
        let cancelled = try BeamScanStore(url: cancelledURL, framesPerBlock: 2, writingOn: queue)
        for timestamp in [1.0, 2.0, 3.0] {
            let frame = try makeFrame(timestamp: timestamp, confidence: true)
            precondition(cancelled.offer(at: timestamp) { frame })
        }
        let summary = try finish(cancelled, cancel: true)
        precondition(summary.frameCount == 2)
        precondition(!FileManager.default.fileExists(atPath: cancelledURL.appendingPathComponent("pending.rgbd").path))
        try verifyCommittedPrefix(url: cancelledURL, count: 2)

        let published = try FileHandle(forWritingTo: url.appendingPathComponent("block-0.rgbd"))
        try published.truncate(atOffset: 15)
        try published.close()
        do {
            try BeamScanStore.Reader(url: url).forEachFrame { _ in fatalError("A truncated block must not yield frames") }
            fatalError("Truncated files must be reported as damaged")
        } catch BeamScanStore.StoreError.damagedBlock(0) {}
    }

    private static func verifyWriteFailure(directory: URL) throws {
        let url = directory.appendingPathComponent("failed-write.beamscan")
        let queue = DispatchQueue(label: "test.scan-write-failure")
        let failed = DispatchSemaphore(value: 0)
        var publishedCounts: [Int] = []
        let store = try BeamScanStore(url: url, framesPerBlock: 1, writingOn: queue,
                                      onWriteEvent: { if case .published(let summary) = $0 { publishedCounts.append(summary.frameCount) } },
                                      onWriteFailure: { _ in failed.signal() })
        let first = try makeFrame(timestamp: 1, confidence: true)
        precondition(store.offer(at: 1) { first })
        store.waitForPendingWrites()
        let indexURL = url.appendingPathComponent("index.json")
        let previousIndex = try Data(contentsOf: indexURL)
        // Force the second block publication to fail while keeping the committed block and index intact.
        try FileManager.default.createDirectory(at: url.appendingPathComponent("block-1.rgbd"), withIntermediateDirectories: false)
        let second = try makeFrame(timestamp: 2, confidence: true)
        precondition(store.offer(at: 2) { second })
        precondition(failed.wait(timeout: .now() + 5) == .success)
        store.waitForPendingWrites()
        precondition(store.offerStatus(at: 3) { fatalError("Failed stores must stop accepting frames") } == .stopped)
        do {
            _ = try finish(store)
            fatalError("The first write error must be returned to the caller")
        } catch {}
        let currentIndex = try Data(contentsOf: indexURL)
        precondition(previousIndex == currentIndex && publishedCounts == [1])
        try verifyCommittedPrefix(url: url, count: 1)
    }

    private static func verifyFailedAppendKeepsPrefix(directory: URL) throws {
        for (failure, complete) in [("header", 2), ("payload", 2), ("empty", 1)] {
            let url = directory.appendingPathComponent("failed-append-\(failure).beamscan")
            var remaining = Int.max
            let store = try BeamScanStore(url: url, framesPerBlock: 2, publishFirstFrame: true,
                                          writeBytes: { handle, data in
                try handle.write(contentsOf: data.prefix(remaining))
                guard data.count <= remaining else { throw POSIXError(.ENOSPC) }
                remaining -= data.count
            })
            for time in (1...complete).map(TimeInterval.init) {
                let frame = try makeFrame(timestamp: time, confidence: true)
                precondition(store.offer(at: time) { frame })
                store.waitForPendingWrites()
            }
            let first = try Data(contentsOf: BeamScanStore.blockURL(0, in: url))
            // These frames have identical encoded lengths. Cut the next header or the last byte of its payload.
            remaining = failure == "payload" ? first.count - 1 : 6
            let time = TimeInterval(complete + 1)
            let frame = try makeFrame(timestamp: time, confidence: true)
            precondition(store.offer(at: time) { frame })
            do {
                _ = try finish(store)
                fatalError("The failed append must report ENOSPC")
            } catch let error as POSIXError where error.code == .ENOSPC {}
            for _ in 0..<2 {
                let reader = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
                precondition(reader.summary.blockCount == complete,
                             "Torn \(failure): expected \(complete) blocks, recovered \(reader.summary.blockCount)")
                try verifyCommittedPrefix(url: url, count: complete)
                let original = try Data(contentsOf: BeamScanStore.blockURL(0, in: url))
                precondition(original == first)
            }
        }
    }

    private static func verifyPublishCrashWindow(directory: URL) throws {
        let manager = FileManager.default
        let first = try makeFrame(timestamp: 1, confidence: true)
        let second = try makeFrame(timestamp: 2, confidence: true)
        for resuming in [false, true] {
            for step in ["pending", "renamed", "published"] {
                let url = directory.appendingPathComponent("crash-\(step)-\(resuming).beamscan")
                var store: BeamScanStore? = try BeamScanStore(url: url, publishFirstFrame: true)
                precondition(store!.offer(at: 1) { first })
                store!.waitForPendingWrites()
                if resuming {
                    _ = try finish(store!)
                    store = try BeamScanStore(url: url, resuming: true)
                }
                precondition(store!.offer(at: 2) { second })
                store!.waitForPendingWrites()
                if step == "published" { _ = try finish(store!) }
                store = nil
                if step == "renamed" {
                    try manager.moveItem(at: url.appendingPathComponent("pending.rgbd"),
                                         to: BeamScanStore.blockURL(1, in: url))
                }
                for _ in 0..<2 {
                    let reader = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
                    try verifyCommittedPrefix(url: url, count: 2)
                    let passes = try reader.capturePasses()
                    precondition(passes.map(\.blocks) == (resuming ? [0..<1, 1..<2] : [0..<2]))
                    precondition(passes.allSatisfy { !$0.inferred })
                }
            }
        }

        // A different recording can have a valid block at the expected ordinal and a later timestamp.
        let url = directory.appendingPathComponent("foreign-tail.beamscan")
        let store = try BeamScanStore(url: url)
        precondition(store.offer(at: 1) { first })
        _ = try finish(store)
        let donor = directory.appendingPathComponent("crash-published-false.beamscan")
        let foreign = try Data(contentsOf: BeamScanStore.blockURL(1, in: donor))
        let candidate = BeamScanStore.blockURL(1, in: url)
        try foreign.write(to: candidate)
        for _ in 0..<2 {
            let reader = try BeamScanStore.Reader.recoveringLocalRecording(at: url)
            precondition(reader.summary.frameCount == 1, "A matching ordinal and increasing timestamp cannot prove ownership")
            try verifyCommittedPrefix(url: url, count: 1)
            precondition(!manager.fileExists(atPath: candidate.path))
            let files = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let preserved = try files.filter { $0.pathExtension == "rgbd" && $0.lastPathComponent != "block-0.rgbd" }
                .map { try Data(contentsOf: $0) }
            precondition(preserved == [foreign], "Unconfirmed bytes must survive separately")
        }
    }

    private static func verifyBackpressure(directory: URL) throws {
        let url = directory.appendingPathComponent("queue.beamscan")
        let queue = DispatchQueue(label: "test.scan-backpressure")
        let store = try BeamScanStore(url: url, maximumPendingFrames: 2, writingOn: queue)
        let before = try makeFrame(timestamp: 1, confidence: false)
        let after = try makeFrame(timestamp: 2, confidence: false)
        queue.suspend()
        precondition(store.offer(at: 1) { before })
        precondition(!store.offer(at: 1.2) { fatalError("Frames too close in time must not be copied") })
        precondition(!store.offer(at: 0.5) { fatalError("Reordered frames must not be copied") })
        precondition(store.offer(at: 2) { after })
        precondition(store.offerStatus(at: 3) { fatalError("Frames in excess of the queue capacity must not be copied") } == .backpressure)
        queue.resume()
        store.waitForPendingWrites()
        let latest = try makeFrame(timestamp: 3, confidence: false)
        precondition(store.offer(at: 3) { latest }, "The producer must resume when capacity is available")
        let summary = try finish(store)
        precondition(summary.frameCount == 3)
        precondition(!store.offer(at: 4) { fatalError("Finished stores must not copy more frames") })
        let repeatedSummary = try finish(store)
        precondition(repeatedSummary.frameCount == 3 && repeatedSummary.blockCount == 1)
        try verifyCommittedPrefix(url: url, count: 3)
    }

    private static func verifySerialWriter(directory: URL) throws {
        let url = directory.appendingPathComponent("serial-writer.beamscan")
        let executor = DispatchQueue(label: "test.scan-concurrent-executor", attributes: .concurrent)
        let store = try BeamScanStore(url: url, writingOn: executor)
        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondFinished = DispatchSemaphore(value: 0)
        store.finish { _ in
            firstStarted.signal()
            precondition(releaseFirst.wait(timeout: .now() + 5) == .success)
        }
        precondition(firstStarted.wait(timeout: .now() + 5) == .success)
        store.finish { _ in secondFinished.signal() }
        let finishedWhileFirstWasRunning = secondFinished.wait(timeout: .now() + 0.1) == .success
        releaseFirst.signal()
        precondition(!finishedWhileFirstWasRunning, "The writer must serialize work on a concurrent executor")
        precondition(secondFinished.wait(timeout: .now() + 5) == .success)
    }

    private static func verifyLongScan(directory: URL) throws {
        let url = directory.appendingPathComponent("long.beamscan")
        let queue = DispatchQueue(label: "test.scan-long")
        let store = try BeamScanStore(url: url, writingOn: queue)
        var pixels = Data(repeating: 128, count: 32 * 32 * 3 / 2)
        let depths = Array(repeating: Float(6).bitPattern.littleEndian, count: 256 * 192)
        depths.withUnsafeBytes { pixels.append(contentsOf: $0) }
        for frame in 1...18 {
            let metadata = BeamScanStore.Metadata(timestamp: TimeInterval(frame),
                cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, Float(frame) * 8, 0, 0, 1],
                intrinsics: [32, 0, 0, 0, 32, 0, 16, 16, 1], colorWidth: 32, colorHeight: 32,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
                colorPrimaries: nil, transferFunction: nil, depthWidth: 256, depthHeight: 192, hasConfidence: false
            )
            let captured = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
            precondition(store.offer(at: metadata.timestamp) { captured })
            store.waitForPendingWrites()
        }
        let summary = try finish(store)
        precondition(summary.frameCount == 18 && summary.blockCount == 3)
        let reader = try BeamScanStore.Reader(url: url)
        var total = 0
        try reader.forEachFrame { frame in total += frame.makePointCloud().count }
        precondition(total == 18 * 128 * 96 && total > 180_000)
        // Direct random access to the final page does not depend on reading the earlier pages.
        try FileManager.default.removeItem(at: url.appendingPathComponent("block-0.rgbd"))
        var last = [TimeInterval]()
        try reader.readBlock(2) { last.append($0.metadata.timestamp) }
        precondition(last == [17, 18])
    }

    private static func verifyCommittedPrefix(url: URL, count: Int) throws {
        let reader = try BeamScanStore.Reader(url: url)
        precondition(reader.summary.frameCount == count)
        var timestamps = [TimeInterval]()
        try reader.forEachFrame { timestamps.append($0.metadata.timestamp) }
        precondition(timestamps == (1...count).map(TimeInterval.init))
    }

    private static func finish(_ store: BeamScanStore, cancel: Bool = false) throws -> BeamScanStore.Summary {
        let completed = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        let receive: (Result<BeamScanStore.Summary, Error>) -> Void = {
            result = $0
            completed.signal()
        }
        if cancel { store.cancel(receive) } else { store.finish(receive) }
        precondition(completed.wait(timeout: .now() + 5) == .success)
        return try result!.get()
    }

    private static func makeFrame(timestamp: TimeInterval, confidence: Bool, colorWidth: Int = 32,
                                  colorHeight: Int = 32, cameraPose: simd_float4x4? = nil) throws -> BeamScanStore.Frame {
        let lumaCount = colorWidth * colorHeight
        let pose = cameraPose.flatMap { BeamScanStore.archivePose($0) } ?? [0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 3, 4, 5, 1]
        let metadata = BeamScanStore.Metadata(
            timestamp: timestamp, cameraToWorld: pose,
            intrinsics: [32, 0, 0, 0, 32, 0, 16, 16, 1], colorWidth: colorWidth, colorHeight: colorHeight,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, yCbCrMatrix: "ITU_R_601_4",
            colorPrimaries: nil, transferFunction: nil, depthWidth: 4, depthHeight: 2, hasConfidence: confidence
        )
        var pixels = Data(repeating: 81, count: lumaCount)
        for _ in 0..<(lumaCount / 4) { pixels.append(contentsOf: [90, 240]) }
        let depths: [Float] = [2, 0, 2, -1, 2, .nan, 0, 1]
        for depth in depths {
            var sample = depth.bitPattern.littleEndian
            withUnsafeBytes(of: &sample) { pixels.append(contentsOf: $0) }
        }
        if confidence { pixels.append(contentsOf: [1, 0, 2, 0, 2, 0, 0, 1]) }
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
    }
}
