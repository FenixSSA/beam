// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamDepthControl {
    private static let radius = 5
    private static let samplesPerWindow = (2 * radius + 1) * (2 * radius + 1)

    static func main() {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, let tapeMM = Double(arguments[2]), tapeMM.isFinite, tapeMM > 0 else {
            fail("Использование: beam-depth-control <запись.beamscan> <отметка рулетки в мм>")
        }
        do {
            let url = URL(fileURLWithPath: arguments[1], isDirectory: true)
            let reader = try BeamScanStore.Reader(url: url)
            var windowFrames = 0
            var eligibleSamples = 0
            var medians: [Double] = []
            var centers: [Double] = []

            try reader.forEachDepthFrame(while: { true }, selecting: { $0 }) { metadata, depth in
                // Invert Beam's normalized texel-center mapping at the principal point.
                let u = Double(metadata.intrinsics[6]) / Double(metadata.colorWidth)
                let v = Double(metadata.intrinsics[7]) / Double(metadata.colorHeight)
                let x = (u * Double(depth.width) - 0.5).rounded(.toNearestOrEven)
                let y = (v * Double(depth.height) - 0.5).rounded(.toNearestOrEven)
                guard x >= 0, x < Double(depth.width), y >= 0, y < Double(depth.height) else { return }
                let cx = Int(x), cy = Int(y)
                if let center = sample(depth, x: cx, y: cy) { centers.append(center) }
                guard cx >= radius, cy >= radius, cx + radius < depth.width, cy + radius < depth.height else { return }

                windowFrames += 1
                var values: [Double] = []
                values.reserveCapacity(samplesPerWindow)
                for row in (cy - radius)...(cy + radius) {
                    for column in (cx - radius)...(cx + radius) {
                        if let sample = sample(depth, x: column, y: row) { values.append(sample) }
                    }
                }
                eligibleSamples += values.count
                if !values.isEmpty { medians.append(median(values.sorted())) }
            }

            let frames = reader.summary.frameCount
            print("Осевые показания LiDAR для \(url.lastPathComponent)")
            print("Контрольная отметка рулетки: \(mm(tapeMM)). Сравнение относится к этой записи.")
            print("Полные окна 11×11: \(windowFrames)/\(frames) кадров. Медианы окна: \(medians.count)/\(frames) кадров.")
            print("Положительные конечные отсчёты с confidence == 2: \(fraction(eligibleSamples, of: windowFrames * samplesPerWindow)).")
            printSummary("Медианы окна по кадрам", values: medians, tapeMM: tapeMM)
            print("Центральный пиксель с confidence == 2: \(fraction(centers.count, of: frames)) кадров.")
            printSummary("Центральный пиксель по кадрам", values: centers, tapeMM: tapeMM)
            if medians.isEmpty { exit(EXIT_FAILURE) }
        } catch {
            fail("Ошибка чтения записи: \(error.localizedDescription)")
        }
    }

    private static func sample(_ depth: BeamDepthPixels, x: Int, y: Int) -> Double? {
        guard let confidence = depth.confidence,
              confidence.row(y).load(fromByteOffset: x, as: UInt8.self) == 2 else { return nil }
        let meters = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
        guard meters.isFinite, meters > 0 else { return nil }
        return Double(meters) * 1_000
    }

    private static func median(_ sorted: [Double]) -> Double {
        (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    private static func printSummary(_ label: String, values: [Double], tapeMM: Double) {
        let sorted = values.sorted()
        guard let minimum = sorted.first, let maximum = sorted.last else {
            print("\(label): нет подходящих отсчётов.")
            return
        }
        let middle = median(sorted)
        print("\(label): минимум \(mm(minimum)), медиана \(mm(middle)), максимум \(mm(maximum)).")
        print("Медиана минус отметка рулетки: \(String(format: "%+.3f мм", middle - tapeMM)).")
    }

    private static func mm(_ value: Double) -> String {
        String(format: "%.3f мм", value)
    }

    private static func fraction(_ part: Int, of total: Int) -> String {
        guard total > 0 else { return "\(part)/\(total)" }
        return "\(part)/\(total) (\(String(format: "%.2f%%", 100 * Double(part) / Double(total))))"
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(EXIT_FAILURE)
    }
}
