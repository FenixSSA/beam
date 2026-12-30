// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import Foundation
import simd

/// Quality replay only. Comparing two full sets here must not affect the timed cold starts.
@main
enum BeamSlopeMapTests {
    static func main() {
        let paths = CommandLine.arguments.dropFirst()
        guard paths.count == 15 else { exit(64) }
        for (index, path) in paths.enumerated() {
            do {
                try autoreleasepool { try compare(URL(fileURLWithPath: path), sample: index + 1) }
                fflush(stdout)
            } catch {
                print("sample=\(index + 1) map_replay_failed")
                exit(1)
            }
        }
    }

    private static func positions(_ map: BeamLivePointMap, blocks: Int) throws -> Set<SIMD4<Float>> {
        // A deferred publish does not refresh the count in the working snapshot.
        map.refresh(around: .zero)
        if let error = map.error { throw error }
        var result = Set<SIMD4<Float>>()
        var visited = 0
        try map.visitRebuiltBlocks(matching: blocks, while: { true }) { points in
            visited += points.count
            for point in points { result.insert(point.position) }
        }
        guard visited == map.workingSnapshot.archivedPointCount, result.count == visited else {
            throw BeamScanStore.StoreError.invalidIndex
        }
        return result
    }

    private static func compare(_ url: URL, sample: Int) throws {
        let reader = try BeamScanStore.Reader(url: url)
        guard try reader.capturePasses().filter(\.included).count == 1 else {
            throw BeamScanStore.StoreError.invalidIndex
        }
        let original = BeamLivePointMap(), trial = BeamLivePointMap()
        let blocks = reader.summary.blockCount
        let filter = BeamDepthFilter()
        var candidates: [SIMD4<Float>] = []
        var supplement = BeamSlopeSupplement()
        var frames = 0
        for block in 0..<blocks {
            try autoreleasepool {
                try reader.readBlock(block) { frame in
                    let input = BeamGeometrySource.coverageFrame(frame, filter: filter, map: original)
                    original.stage(observations: input.observations, around: input.camera, visibility: input.visibility)
                    var points = input.observations
                    frame.withPixels { color, depth in
                        BeamSlopeExperiment.appendCandidates(to: &points, depth: depth, color: color,
                                                             geometry: frame.metadata.geometry, camera: input.camera)
                    }
                    let extra = points.dropFirst(input.observations.count)
                    supplement.observe(frame, candidates: extra)
                    for point in extra { candidates.append(point.point.position) }
                    // Visibility depends on the input pose and raw depth only, common to both maps.
                    trial.stage(observations: points, around: input.camera, visibility: input.visibility)
                    frames += 1
                }
                for map in [original, trial] {
                    map.publish(throughBlockCount: block + 1, refreshing: false)
                    if let error = map.error { throw error }
                }
            }
        }
        guard frames == reader.summary.frameCount else { throw BeamScanStore.StoreError.invalidIndex }
        let before = try positions(original, blocks: blocks)
        let after = try positions(trial, blocks: blocks)
        let lost = before.subtracting(after)
        let gained = after.subtracting(before)
        // The baseline snapshot is complete. Append only to its disposable in-memory/SQLite copy.
        try supplement.publish(into: original)
        let final = try positions(original, blocks: blocks)
        guard before.isSubset(of: final) else { throw BeamScanStore.StoreError.invalidIndex }
        let filled = final.subtracting(before)
        // Record only ordinals in row-major candidate order. No image, position or source name.
        let kept = candidates.indices.filter { gained.contains(candidates[$0]) }
        let additions = candidates.indices.filter { filled.contains(candidates[$0]) }
        guard additions.count == filled.count else { throw BeamScanStore.StoreError.invalidIndex }
        try JSONEncoder().encode(kept).write(to: URL(fileURLWithPath: "\(sample).kept"), options: .withoutOverwriting)
        try JSONEncoder().encode(additions).write(to: URL(fileURLWithPath: "\(sample).filled"), options: .withoutOverwriting)
        print("sample=\(sample) frames=\(frames) candidates=\(candidates.count) before=\(before.count) " +
              "after=\(after.count) absent=\(lost.count) gained=\(gained.count) retained=\(kept.count) " +
              "confirmed=\(supplement.points.count) filled=\(filled.count)")
    }
}
#endif
