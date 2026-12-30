// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import Foundation
import simd

/// Temporary depth-only inputs to the independent-view check. No color or scan names in the output.
@main
enum BeamSlopeValidationTests {
    private struct Calibration: Encodable {
        let pose: [Float]
        let intrinsics: [Float]
        let elapsed: Double
    }

    static func main() {
        let paths = CommandLine.arguments.dropFirst()
        guard paths.count == 15 else { exit(64) }
        for (index, path) in paths.enumerated() {
            do {
                try export(URL(fileURLWithPath: path), sample: index + 1)
            } catch {
                print("sample=\(index + 1) validation_failed")
                exit(1)
            }
        }
    }

    private static func export(_ url: URL, sample: Int) throws {
        let reader = try BeamScanStore.Reader(url: url)
        // The fixed corpus has exactly one active pass per scan. Never project across restarts.
        guard try reader.capturePasses().filter(\.included).count == 1 else {
            throw BeamScanStore.StoreError.invalidFrame
        }
        let file = URL(fileURLWithPath: "\(sample).depth")
        try Data().write(to: file, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var calibrations: [Calibration] = []
        var first: Double?
        var baseline = 0, extra = 0
        try reader.forEachFrame { frame in
            let m = frame.metadata
            let g = m.geometry
            let sx = Float(m.depthWidth) / Float(m.colorWidth), sy = Float(m.depthHeight) / Float(m.colorHeight)
            let k = [m.intrinsics[0] * sx, m.intrinsics[4] * sy, m.intrinsics[6] * sx, m.intrinsics[7] * sy]
            if first == nil { first = m.timestamp }
            calibrations.append(Calibration(pose: m.cameraToWorld, intrinsics: k, elapsed: m.timestamp - first!))
            try frame.withPixels { color, depth in
                guard depth.width == 256, depth.height == 192, let levels = depth.confidence,
                      depth.samples.rowBytes == 256 * 4, levels.rowBytes == 256 else {
                    throw BeamScanStore.StoreError.invalidFrame
                }
                let inverse = g.cameraToWorld.inverse
                let camera = g.cameraToWorld.columns.3
                var points = depth.makeWeightedMapAndPreviewPointClouds(geometry: g, color: color,
                    filter: BeamDepthFilter(confidence: 2), includePreview: false).observations
                let count = points.count
                BeamSlopeExperiment.appendCandidates(to: &points, depth: depth, color: color, geometry: g,
                                                     camera: SIMD3(camera.x, camera.y, camera.z))
                baseline += count
                extra += points.count - count
                // Label the actual two sets by inverting their pixel-center projection.
                var flags = [UInt8](repeating: 0, count: 256 * 192)
                var lastCandidate = -1
                for (i, point) in points.enumerated() {
                    let p = inverse * point.point.position
                    let x = Int(floor(k[2] - k[0] * p.x / p.z)), y = Int(floor(k[3] + k[1] * p.y / p.z))
                    guard (0..<256).contains(x), (0..<192).contains(y), x % 2 == 0, y % 2 == 0,
                          flags[y * 256 + x] == 0, levels.row(y).load(fromByteOffset: x, as: UInt8.self) == 2,
                          abs(depth.samples.row(y).loadUnaligned(fromByteOffset: 4 * x, as: Float.self) + p.z) < 0.0001
                    else { throw BeamScanStore.StoreError.invalidFrame }
                    let pixel = y * 256 + x
                    if i >= count {
                        // BeamSlopeMapTests references these measurements by scanline ordinal.
                        guard pixel > lastCandidate else { throw BeamScanStore.StoreError.invalidFrame }
                        lastCandidate = pixel
                    }
                    flags[pixel] = i < count ? 1 : 2
                }
                try handle.write(contentsOf: Data(bytes: depth.samples.address, count: flags.count * 4))
                try handle.write(contentsOf: Data(bytes: levels.address, count: flags.count))
                try handle.write(contentsOf: Data(flags))
            }
        }
        precondition(calibrations.count == reader.summary.frameCount)
        try JSONEncoder().encode(calibrations).write(to: URL(fileURLWithPath: "\(sample).json"), options: .withoutOverwriting)
        print("sample=\(sample) frames=\(calibrations.count) baseline=\(baseline) added=\(extra)")
    }
}
#endif
