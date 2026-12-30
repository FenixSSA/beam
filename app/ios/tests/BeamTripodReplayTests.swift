// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Read-only follow-up to testColdContinuationOfFreshTripodScan on an archive copy.
/// Frame poses are estimates, and same-pixel depth differences are not errors against a surveyed target.
@main
enum BeamTripodReplayTests {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2)
        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let reader = try BeamScanStore.Reader(url: url)
        let passes = try reader.capturePasses()
        precondition(passes.count == 2 && passes.allSatisfy { !$0.inferred && $0.included && !$0.blocks.isEmpty })
        precondition(passes.flatMap { Array($0.blocks) } == Array(0..<reader.summary.blockCount))
        var count = 0
        var previous: TimeInterval?
        var firstFrames: [BeamScanStore.Frame] = []
        for pass in passes {
            let start = count
            for number in pass.blocks {
                try reader.readBlock(number) { frame in
                    precondition(previous.map { frame.metadata.timestamp > $0 } ?? true)
                    previous = frame.metadata.timestamp
                    if count == start { firstFrames.append(frame) }
                    count += 1
                }
            }
            print("blocks=\(pass.blocks) frames=\(count - start)")
        }
        precondition(count == reader.summary.frameCount && firstFrames.count == 2)
        let a = firstFrames[0], b = firstFrames[1]
        let pose = a.metadata.geometry.cameraToWorld.inverse * b.metadata.geometry.cameraToWorld
        let translation = simd_length(SIMD3(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z))
        let cosAngle = (pose.columns.0.x + pose.columns.1.y + pose.columns.2.z - 1) / 2
        let angle = acos(min(1, max(-1, cosAngle))) * 180 / Float.pi
        print("estimated translation_mm=\(translation * 1000) rotation_deg=\(angle)")
        let sampleA = depths(a), sampleB = depths(b)
        precondition(a.metadata.geometry.depthSize == b.metadata.geometry.depthSize)
        let deltas = zip(sampleA, sampleB).compactMap { left, right -> Float? in
            guard let left, let right else { return nil }
            return abs(left - right) * 1000
        }.sorted()
        precondition(!deltas.isEmpty)
        print("valid pairs=\(deltas.count)/\(sampleA.count), same-pixel absolute depth difference (mm), nearest rank")
        print("p50=\(deltas[(deltas.count - 1) / 2]) p95=\(deltas[(95 * deltas.count - 1) / 100])")
    }

    private static func depths(_ frame: BeamScanStore.Frame) -> [Float?] {
        let filter = BeamDepthFilter()
        return frame.withPixels { _, depth in
            var values: [Float?] = []
            for y in 0..<depth.height {
                let row = depth.samples.row(y)
                for x in 0..<depth.width {
                    let value = row.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                    let level = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
                    values.append(filter.accepts(value, confidence: level) ? value : nil)
                }
            }
            return values
        }
    }
}
