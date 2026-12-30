// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

#if os(macOS)
import CoreVideo
import Foundation
import simd

/// Offline hypothesis only. A same-frame match measures coverage, not accuracy or thermal cost.
@main
enum BeamSlopeReplayTests {
    static func main() {
        verifySlope()
        try! verifySupplement()
        let paths = CommandLine.arguments.dropFirst()
        if paths.isEmpty { print("Slope controls passed") }
        for (index, path) in paths.enumerated() {
            do {
                try autoreleasepool { try replay(URL(fileURLWithPath: path), index: index + 1) }
            } catch {
                print("sample=\(index + 1) replay_failed")
                exit(1)
            }
        }
    }

    private static func replay(_ url: URL, index: Int) throws {
        let reader = try BeamScanStore.Reader(url: url)
        let frame = try reader.readFrame(inSelectedBlock: 0, at: 0, while: { true })
        let filter = BeamDepthFilter(confidence: 2)
        let geometry = frame.metadata.geometry
        let original = BeamLivePointMap()
        let source = BeamGeometrySource.coverageFrame(frame, filter: filter, map: original)

        // Reconstruct the test phone's portrait aspect-fill crop. The exact live UVs are not stored.
        let half = Float(geometry.imageSize.x) / Float(geometry.imageSize.y) * 393 / 852 / 2
        let uvs: [SIMD2<Float>] = [[1, 0.5 + half], [1, 0.5 - half], [0, 0.5 + half], [0, 0.5 - half]]
        try frame.withPixels { color, depth in
            func measure(_ map: BeamLivePointMap, _ samples: [BeamPointObservation]) throws -> BeamCoverageProbe {
                map.stage(observations: samples, around: source.camera, visibility: source.visibility)
                map.publish(throughBlockCount: 1)
                if let error = map.error { throw error }
                return BeamCoverageProbe.sample(depth: depth, geometry: geometry, uvs: uvs, filter: filter,
                                                blocks: map.workingSnapshot.blocks, archiveFromSession: matrix_identity_float4x4)
            }
            let baseline = try measure(original, source.observations)
            let trial = BeamLivePointMap()
            var expanded = source.observations
            BeamSlopeExperiment.appendCandidates(to: &expanded, depth: depth, color: color,
                                                 geometry: geometry, camera: source.camera)
            let candidate = try measure(trial, expanded)
            precondition(baseline.valid == candidate.valid && baseline.supported == candidate.supported)
            print("sample=\(index) valid=\(baseline.valid) supported=\(baseline.supported) " +
                  "saved=\(baseline.saved) savedSupported=\(baseline.savedSupported) points=\(original.workingSnapshot.archivedPointCount) " +
                  "slopeSaved=\(candidate.saved) slopeSavedSupported=\(candidate.savedSupported) slopePoints=\(trial.workingSnapshot.archivedPointCount)")
        }
    }

    private static func verifySupplement() throws {
        func frame(_ time: Double, _ x: Float, _ z: Float = 3, _ level: UInt8 = 2) throws -> BeamScanStore.Frame {
            let metadata = BeamScanStore.Metadata(
                timestamp: time, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, x,0,0,1],
                intrinsics: [15,0,0, 0,15,0, 4.5,4.5,1],
                colorWidth: 8, colorHeight: 8, colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: 8, depthHeight: 8, hasConfidence: true)
            var bytes = Data(repeating: 128, count: 96)
            [Float](repeating: z, count: 64).withUnsafeBytes { bytes.append(contentsOf: $0) }
            bytes.append(Data(repeating: level, count: 64))
            return try BeamScanStore.Frame(metadata: metadata, packedPixels: bytes)
        }
        let test = BeamPointObservation(point: BeamMetalPoint(position: [0, 0, -3], color: .zero))
        for (dx, z, level, time, expected) in [(Float(0.2), Float(3.01), UInt8(2), 2.0, 1),
                (0, 3, 2, 2, 0), (0.2, 3, 1, 2, 0), (0.2, 2.94, 2, 2, 0), (0.2, 3, 2, 7, 0)] {
            var supplement = BeamSlopeSupplement()
            supplement.observe(try frame(0, 0, z, level), candidates: [test][...])
            supplement.observe(try frame(1, dx), candidates: [test][...])
            precondition(supplement.points.isEmpty)
            supplement.observe(try frame(time, dx), candidates: [test][...])
            precondition(supplement.points.count == expected)
        }
    }

    private static func verifySlope() {
        let high = [UInt8](repeating: 2, count: 25)
        func sample(_ meters: [Float], levels: [UInt8]? = high, x: Int = 2, y: Int = 2) -> Float? {
            meters.withUnsafeBytes { raw in
                (levels ?? []).withUnsafeBytes { flags in
                    let values = BeamPixelPlane(address: raw.baseAddress!, rowBytes: 20, widthBytes: 20, height: 5)
                    let confidence = levels.map { _ in
                        BeamPixelPlane(address: flags.baseAddress!, rowBytes: 5, widthBytes: 5, height: 5)
                    }
                    return BeamSlopeExperiment.candidate(BeamDepthPixels(samples: values, confidence: confidence), x: x, y: y)
                }
            }
        }

        // Perspective projection of a plane. Center depth is measured, never replaced by a fit.
        func plane(_ dx: Float, _ dy: Float = 0, z: Float = 4) -> [Float] {
            (0..<25).map { i in
                let slope = Float(i % 5 - 2) * dx + Float(i / 5 - 2) * dy
                return z / (1 - slope)
            }
        }
        for sign: Float in [-1, 1] {
            for vertical in [false, true] {
                var ramp = vertical ? plane(0, sign * 0.005) : plane(sign * 0.005)
                ramp[12] += 0.002
                precondition(sample(ramp) == ramp[12], "The original measurement on a continuous slope must survive")
                precondition(sample(ramp, levels: nil) == nil)
                // All 15 samples of the patch plus both transverse witnesses must be trustworthy.
                for i in 0..<25 {
                    let u = (vertical ? i / 5 : i % 5) - 2
                    let v = (vertical ? i % 5 : i / 5) - 2
                    guard abs(v) <= 1 || u == 0 else { continue }
                    for level: UInt8 in [0, 1, 3] {
                        var flags = high
                        flags[i] = level
                        precondition(sample(ramp, levels: flags) == nil)
                    }
                    for invalid: Float in [0, -1, .nan, .infinity, -.infinity] {
                        var broken = ramp
                        broken[i] = invalid
                        precondition(sample(broken) == nil)
                    }
                }
            }
        }
        let ramp = plane(0.005)
        for edge in [0, 1, 3, 4] {
            precondition(sample(ramp, x: edge) == nil && sample(ramp, y: edge) == nil)
        }
        for z: Float in [2.5, 5] { precondition(sample(plane(0.006, z: z)) == z) }
        for z: Float in [2.499, 5.001] { precondition(sample(plane(0.006, z: z)) == nil) }
        precondition(sample(plane(0.003)) == nil, "The 25 mm rule already covers the center")
        precondition(sample(plane(0.005, 0.005)) == nil, "Both axes without support")
        precondition(sample(plane(0.012)) == nil, "Too steep")
        var spike = plane(0)
        spike[12] -= 0.05
        precondition(sample(spike) == nil)
        let pipe: [Float] = (0..<25).map { $0 % 5 == 2 ? 3.95 : 4 }
        precondition(sample(pipe) == nil)
        let step: [Float] = (0..<25).map { [3.96, 3.96, 4, 4.04, 4.04][$0 % 5] }
        precondition(sample(step) == nil, "Endpoints alone must not bridge two steps")
        var broken = ramp
        broken[7] += 0.006
        precondition(sample(broken) == nil, "A parallel row exceeds the residual limit")
    }
}
#endif
