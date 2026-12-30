// Copyright 2026 Beam contributors
// SPDX-License-Identifier: Apache-2.0

import Foundation
import simd

/// Reprojects named OBJ-space control points into the recorded RGB-D views. All distances are in metres.
@main
enum BeamVisibilityControl {
    private struct Probe: Decodable {
        let name: String
        let position: SIMD3<Float>
    }

    private enum Evidence: String, Encodable {
        case observedSurface
        case freeSpace
        case occluded
        case inconclusive
        case outside
    }

    private struct Reading: Encodable {
        let frame: Int
        let timestamp: TimeInterval
        let probe: String
        /// World-space unit vector from the probe toward the camera.
        let viewDirection: SIMD3<Float>
        let state: Evidence
        let projectedDepth: Float
        let measuredDepth: Float?
    }

    private struct Summary: Encodable {
        let frames: Int
        let windowSide: Int
        let toleranceMeters: Float
        let counts: [String: [String: Int]]
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 5, let side = Int(args[3]), side >= 3, !side.isMultiple(of: 2),
              let mm = Float(args[4]), mm.isFinite, mm > 0 else {
            throw error("Usage: beam-visibility-control <archive.beamscan> <probes.json> <odd window side> <depth tolerance in mm>")
        }
        let probes = try JSONDecoder().decode([Probe].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
        guard !probes.isEmpty, Set(probes.map(\.name)).count == probes.count,
              probes.allSatisfy({ !$0.name.isEmpty && $0.position.x.isFinite && $0.position.y.isFinite && $0.position.z.isFinite })
        else { throw error("Each probe requires a unique name and three finite coordinates in metres.") }

        let reader = try BeamScanStore.Reader(url: URL(fileURLWithPath: args[1], isDirectory: true))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let tolerance = mm / 1_000
        var counts = Dictionary(uniqueKeysWithValues: probes.map { ($0.name, [String: Int]()) })
        var frame = 0
        try reader.forEachDepthFrame(while: { true }, selecting: { $0 }) { metadata, depth in
            let camera = metadata.geometry
            guard side <= depth.width, side <= depth.height else { throw error("Window exceeds the recorded depth dimensions.") }
            let inverse = camera.cameraToWorld.inverse
            let origin = camera.cameraToWorld.columns.3
            let eye = SIMD3(origin.x, origin.y, origin.z)
            var lines = Data()
            for probe in probes {
                let cameraPoint = inverse * SIMD4(probe.position, 1)
                let reading = measure(camera: camera, point: cameraPoint, depth: depth, radius: side / 2, tolerance: tolerance)
                counts[probe.name, default: [:]][reading.state.rawValue, default: 0] += 1
                if reading.state != .outside {
                    let record = Reading(frame: frame, timestamp: metadata.timestamp, probe: probe.name,
                                         viewDirection: simd_normalize(eye - probe.position), state: reading.state,
                                         projectedDepth: -cameraPoint.z, measuredDepth: reading.center)
                    lines.append(try encoder.encode(record))
                    lines.append(0x0a)
                }
            }
            try FileHandle.standardOutput.write(contentsOf: lines)
            frame += 1
        }
        let summary = Summary(frames: frame, windowSide: side, toleranceMeters: tolerance, counts: counts)
        var line = try encoder.encode(summary)
        line.append(0x0a)
        try FileHandle.standardOutput.write(contentsOf: line)
    }

    private static func measure(camera: BeamLiDARGeometry, point: SIMD4<Float>, depth: BeamDepthPixels,
                                radius: Int, tolerance: Float) -> (state: Evidence, center: Float?) {
        let z = -point.z
        guard (0.25...6).contains(z) else { return (.outside, nil) }
        let k = camera.intrinsics.columns
        let xy = (SIMD2(k.0.x * point.x, -k.1.y * point.y) / z + SIMD2(k.2.x, k.2.y))
            * SIMD2<Float>(camera.depthSize) / SIMD2<Float>(camera.imageSize)
        guard xy.x >= Float(radius), xy.y >= Float(radius),
              xy.x < Float(depth.width - radius), xy.y < Float(depth.height - radius) else { return (.outside, nil) }
        guard let confidence = depth.confidence else { return (.inconclusive, nil) }

        let x = Int(xy.x)
        let y = Int(xy.y)
        var center: Float?
        var complete = true
        var agreeing = 0
        var low = Float.infinity
        var high = -Float.infinity
        for row in (y - radius)...(y + radius) {
            for col in (x - radius)...(x + radius) {
                let confidenceAtPixel = confidence.row(row).load(fromByteOffset: col, as: UInt8.self)
                let value = depth.samples.row(row).loadUnaligned(fromByteOffset: col * MemoryLayout<Float>.stride, as: Float.self)
                guard confidenceAtPixel == 2, (0.25...6).contains(value) else {
                    complete = false
                    continue
                }
                if row == y && col == x { center = value }
                if abs(value - z) <= tolerance { agreeing += 1 }
                low = min(low, value)
                high = max(high, value)
            }
        }

        if let center, abs(center - z) <= tolerance, agreeing >= 3 { return (.observedSurface, center) }
        // A single distant reading at a depth discontinuity cannot establish free space.
        if complete && high - low <= 0.065 {
            if low > z + tolerance { return (.freeSpace, center) }
            if high < z - tolerance { return (.occluded, center) }
        }
        return (.inconclusive, center)
    }

    private static func error(_ description: String) -> NSError {
        NSError(domain: "BeamVisibilityControl", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
