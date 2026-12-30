// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import Darwin
import Foundation
import simd

/// Cold map rebuild on copied archives. Run each sample in its own process for an independent peak RSS.
/// Defaults to the strict replay filter. BEAM_SLOPE_CONFIDENCE=1 selects the app's default filter.
@main
enum BeamSlopeLoadTests {
    private enum Variant: String { case baseline, slope, confirmed }

    private static func usage() -> rusage {
        var value = rusage()
        precondition(getrusage(RUSAGE_SELF, &value) == 0)
        return value
    }

    private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private static func cpu(_ usage: rusage) -> Double {
        let user = usage.ru_utime, system = usage.ru_stime
        return Double(user.tv_sec + system.tv_sec) + Double(user.tv_usec + system.tv_usec) / 1e6
    }

    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3, let variant = Variant(rawValue: arguments[1]) else {
            print("Expected baseline|slope|confirmed followed by copied .beamscan packages")
            exit(64)
        }
        guard let confidence = UInt8(ProcessInfo.processInfo.environment["BEAM_SLOPE_CONFIDENCE"] ?? "2"),
              (1...2).contains(confidence) else {
            print("Expected BEAM_SLOPE_CONFIDENCE=1 or 2")
            exit(64)
        }
        for (index, path) in arguments.dropFirst(2).enumerated() {
            do {
                try autoreleasepool {
                    try replay(URL(fileURLWithPath: path), variant: variant, confidence: confidence, sample: index + 1)
                }
            } catch {
                print("sample=\(index + 1) variant=\(variant.rawValue) confidence=\(confidence) replay_failed")
                exit(1)
            }
        }
    }

    private static func replay(_ url: URL, variant: Variant, confidence: UInt8, sample: Int) throws {
        let startCPU = cpu(usage()), start = now()
        let reader = try BeamScanStore.Reader(url: url)
        let blocks = reader.summary.blockCount
        if variant == .confirmed, try reader.capturePasses().filter(\.included).count != 1 {
            throw BeamScanStore.StoreError.invalidIndex
        }
        var supplement = BeamSlopeSupplement()
        let map = BeamLivePointMap()
        let filter = BeamDepthFilter(confidence: confidence)
        var previous: TimeInterval?
        var frames = 0, input = 0, added = 0
        var preparation = 0.0, candidates = 0.0, staging = 0.0, publishing = 0.0
        var camera = SIMD3<Float>.zero

        // Mirror BeamGeometrySource.replay. Keep both arms inside the same pixel access so
        // appending observations neither decodes twice nor copies a retained baseline array.
        for block in 0..<blocks {
            try autoreleasepool {
                try reader.readBlock(block) { frame in
                    let timestamp = frame.metadata.timestamp
                    guard previous.map({ timestamp > $0 }) ?? true else {
                        throw BeamScanStore.StoreError.damagedBlock(block)
                    }
                    previous = timestamp
                    let begin = now()
                    let geometry = frame.metadata.geometry
                    let position = geometry.cameraToWorld.columns.3
                    camera = SIMD3(position.x, position.y, position.z)
                    frame.withPixels { color, depth in
                        var observations = depth.makeWeightedMapAndPreviewPointClouds(
                            geometry: geometry, color: color, filter: filter, includePreview: false
                        ).observations
                        let visibility = map.measureVisibility(geometry, depth: depth, filter: filter, at: timestamp)
                        let count = observations.count
                        input += count
                        let prepared = now()
                        preparation += prepared - begin
                        if variant == .slope {
                            BeamSlopeExperiment.appendCandidates(to: &observations, depth: depth, color: color,
                                                                 geometry: geometry, camera: camera)
                            added += observations.count - count
                        } else if variant == .confirmed {
                            var extra: [BeamPointObservation] = []
                            BeamSlopeExperiment.appendCandidates(to: &extra, depth: depth, color: color,
                                                                 geometry: geometry, camera: camera)
                            supplement.observe(frame, candidates: extra[...])
                            added = supplement.points.count
                        }
                        let ready = now()
                        if variant != .baseline { candidates += ready - prepared }
                        map.stage(observations: observations, around: camera, visibility: visibility)
                        staging += now() - ready
                    }
                    if let error = map.error { throw error }
                    frames += 1
                }
                let begin = now()
                map.publish(throughBlockCount: block + 1, refreshing: false)
                publishing += now() - begin
                if let error = map.error { throw error }
            }
        }
        if variant == .confirmed {
            let begin = now()
            try supplement.publish(into: map)
            publishing += now() - begin
        }
        let refresh = now()
        map.refresh(around: camera)
        if let error = map.error { throw error }
        let end = now(), resources = usage()
        guard frames > 0, frames == reader.summary.frameCount, map.committedBlockCount == blocks,
              map.workingSnapshot.publishedBlocks == blocks else { throw BeamScanStore.StoreError.invalidIndex }
        print("sample=\(sample) variant=\(variant.rawValue) confidence=\(confidence) blocks=\(blocks) frames=\(frames) " +
              "input=\(input) added=\(added) published=\(map.workingSnapshot.archivedPointCount) " +
              "wall_s=\(end - start) cpu_s=\(cpu(resources) - startCPU) process_peak_rss_bytes=\(resources.ru_maxrss) " +
              "prepare_s=\(preparation) candidates_s=\(candidates) stage_s=\(staging) publish_s=\(publishing) refresh_s=\(end - refresh)")
    }
}
#endif
