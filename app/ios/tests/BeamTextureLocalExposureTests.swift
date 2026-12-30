// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import CoreVideo
import Foundation

@main
enum BeamTextureLocalExposureTests {
    private static let imageSide = 128, depthSide = 64
    private static let cameras: [Float] = [-0.125, 0.125, 8]
    private static let left: [Float] = [-0.625, -0.53125, -0.4375]
    private static let right = left.map { -$0 }

    static func main() throws {
        let files = FileManager.default
        let diagnosticRoot = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let root = diagnosticRoot ?? files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { if diagnosticRoot == nil { try? files.removeItem(at: root) } }

        var failures: [String] = []
        try verifyVisibleSharpSource(in: root)
        let plain = try verifyWall(in: root, occluder: false, failures: &failures)
        let occluded = try verifyWall(in: root, occluder: true, failures: &failures)
        let wallChanges = zip(plain, occluded).map { abs($0 - $1) }.sorted()
        let occluderEffect = wallChanges[Int((Float(wallChanges.count - 1) * 0.9).rounded())]
        print("Visible wall brightness change when adding foreground, p90: \(occluderEffect) levels")
        if occluderEffect > 8 {
            failures.append("An occluding foreground changed the correction on the visible wall")
        }
        if !failures.isEmpty {
            throw NSError(domain: "BeamTextureLocalExposureTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: failures.joined(separator: ". ")
            ])
        }
    }

    private static func verifyWall(in root: URL, occluder: Bool, failures: inout [String]) throws -> [Int] {
        let name = occluder ? "with-foreground" : "without-foreground"
        let source = root.appendingPathComponent(name + ".beamscan")
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        for index in cameras.indices {
            store.waitForPendingWrites()
            let frame = try makeFrame(index, occluder: occluder)
            precondition(store.offer(at: frame.metadata.timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()

        let raw = try export(source, in: root, name: name + "-raw", refined: false)
        let refined = try export(source, in: root, name: name + "-refined", refined: true)
        let context = CIContext(options: [.cacheIntermediates: false])
        let before = try (0...1).map { try Image(reading: texture($0, in: raw), context: context) }
        let after = try (0...1).map { try Image(reading: texture($0, in: refined), context: context) }
        let sampleRows: [Float] = [-0.15625, -0.09375, 0.09375, 0.15625]

        func differences(_ images: [Image], at xs: [Float]) -> [Int] {
            xs.flatMap { x in
                sampleRows.map { y in
                    images[0].pixel(x: x, y: y, cameraX: cameras[0]).y
                        - images[1].pixel(x: x, y: y, cameraX: cameras[1]).y
                }
            }
        }
        func quantile(_ values: [Int], _ fraction: Float) -> Int {
            values.sorted()[Int((Float(values.count - 1) * fraction).rounded())]
        }

        let leftBefore = differences(before, at: left)
        let rightBefore = differences(before, at: right)
        let mean = (leftBefore + rightBefore).reduce(0, +) / (leftBefore.count + rightBefore.count)
        precondition(quantile(leftBefore, 0.5) < -22 && quantile(rightBefore, 0.5) > 22 && abs(mean) <= 5,
                     "Fixture needs opposing local differences with the same overall exposure")
        for (side, xs, rawSigned) in [("left", left, leftBefore), ("right", right, rightBefore)] {
            let initial = quantile(rawSigned.map { abs($0) }, 0.5)
            let corrected = differences(after, at: xs).map { abs($0) }
            let median = quantile(corrected, 0.5)
            let upperTail = quantile(corrected, 0.9)
            print("\(name) \(side): median mismatch \(initial) → \(median), p90 after \(upperTail)")
            if median > max(10, initial / 3) || upperTail > 16 {
                failures.append("\(name) \(side) still has a local illumination seam")
            }
        }

        for frame in 0...1 {
            let x: Float = frame == 0 ? -0.4375 : 0.4375
            func lineContrast(in image: Image) -> Int {
                image.pixel(x: x, y: -0.25, cameraX: cameras[frame]).y
                    - image.pixel(x: x, y: -0.30, cameraX: cameras[frame]).y
            }
            func edgeContrast(in image: Image) -> Int {
                image.pixel(x: x, y: 0.10, cameraX: cameras[frame]).y
                    - image.pixel(x: x, y: -0.10, cameraX: cameras[frame]).y
            }
            let oldLine = lineContrast(in: before[frame]), newLine = lineContrast(in: after[frame])
            let oldEdge = edgeContrast(in: before[frame]), newEdge = edgeContrast(in: after[frame])
            precondition(oldLine >= 10 && oldEdge >= 13, "Fixture did not export both wall details")
            if newLine < max(8, oldLine * 3 / 5) || newEdge < max(10, oldEdge * 3 / 5) {
                failures.append("\(name) frame \(frame) lost its fine line or real material edge")
            }

            let paint = after[frame].pixel(x: 0, y: -0.52, cameraX: cameras[frame])
            let rawPaint = before[frame].pixel(x: 0, y: -0.52, cameraX: cameras[frame])
            print("\(name) frame \(frame): fine line \(oldLine) → \(newLine), material edge \(oldEdge) → \(newEdge), paint \(rawPaint) → \(paint)")
            precondition(rawPaint.x - rawPaint.y >= 85 && rawPaint.x - rawPaint.z >= 100)
            if paint.x - paint.y < (rawPaint.x - rawPaint.y) * 4 / 5
                || paint.x - paint.z < (rawPaint.x - rawPaint.z) * 4 / 5 {
                failures.append("\(name) frame \(frame) desaturated the painted surface")
            }
        }
        if occluder {
            func depthBoundaryContrast(_ image: Image) -> Int {
                image.pixel(x: -0.4375, y: 0.50, cameraX: cameras[1]).y
                    - image.pixel(x: -0.4375, y: 0.145, cameraX: cameras[1]).y
            }
            let beforeContrast = depthBoundaryContrast(before[1])
            let afterContrast = depthBoundaryContrast(after[1])
            print("Same-frame foreground/wall boundary: \(beforeContrast) → \(afterContrast) levels")
            precondition(beforeContrast >= 25, "Fixture needs a visible step across the depth boundary")
            if afterContrast < max(16, beforeContrast * 3 / 5) {
                failures.append("The correction flattened a boundary between surfaces at different depths")
            }
        }
        let original = try Data(contentsOf: texture(2, in: raw))
        let output = try Data(contentsOf: texture(2, in: refined))
        if original != output {
            failures.append("\(name) changed a disconnected observation's color")
        }
        return (0...1).flatMap { frame in
            (left + right).flatMap { x in
                sampleRows.map { y in
                    after[frame].pixel(x: x, y: y, cameraX: cameras[frame]).y
                }
            }
        }
    }

    private static func makeFrame(_ index: Int, occluder: Bool) throws -> BeamScanStore.Frame {
        let cameraX = cameras[index]
        let metadata = BeamScanStore.Metadata(timestamp: Double(index + 1),
            cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, cameraX,0,0,1],
            intrinsics: [128,0,0, 0,128,0, 64,64,1], colorWidth: imageSide, colorHeight: imageSide,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String, colorPrimaries: nil, transferFunction: nil,
            depthWidth: depthSide, depthHeight: depthSide, hasConfidence: true)

        func isForeground(_ x: Int, _ y: Int) -> Bool {
            occluder && index == 1 && (20..<62).contains(x) && (12..<50).contains(y)
        }
        func encode(_ linear: Float) -> Float {
            let value = min(1, max(0, linear))
            return value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
        }
        func color(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let worldX = cameraX + (Float(x) + 0.5 - 64) / 64
            let worldY = (64 - Float(y) - 0.5) / 64
            let linear: SIMD3<Float>
            if index == 2 {
                linear = SIMD3(0.15, 0.27, 0.34)
            } else if isForeground(x, y) {
                linear = SIMD3(0.58, 0.53, 0.47)
            } else {
                // Camera exposure gradients oppose one another. The wall reflectance is common.
                let stops = min(0.60, max(-0.60, worldX * 0.82)) * (index == 0 ? 1 : -1)
                let gain = exp2(stops)
                let reflectance: SIMD3<Float>
                if abs(worldX) < 0.17 && (-0.66 ... -0.41).contains(worldY) {
                    reflectance = SIMD3(0.61, 0.065, 0.030)
                } else {
                    let tone: Float = worldY > 0.015 ? 0.265 : 0.175
                    let line: Float = abs(worldY + 0.30) < 0.023 ? 0.67 : 1
                    reflectance = SIMD3(repeating: tone * line)
                }
                linear = reflectance * gain
            }
            let r = encode(linear.x), g = encode(linear.y), b = encode(linear.z)
            let y = 0.299 * r + 0.587 * g + 0.114 * b
            return SIMD3(y * 255, 128 + (b - y) * (255 / 1.772), 128 + (r - y) * (255 / 1.402))
        }
        func byte(_ value: Float) -> UInt8 { UInt8(clamping: Int(value.rounded())) }

        var pixels = Data()
        for y in 0..<imageSide {
            for x in 0..<imageSide { pixels.append(byte(color(x, y).x)) }
        }
        for y in stride(from: 0, to: imageSide, by: 2) {
            for x in stride(from: 0, to: imageSide, by: 2) {
                let average = (color(x, y) + color(x + 1, y) + color(x, y + 1) + color(x + 1, y + 1)) / 4
                pixels.append(byte(average.y))
                pixels.append(byte(average.z))
            }
        }
        for y in 0..<depthSide {
            for x in 0..<depthSide {
                let depth: Float = isForeground(x * 2 + 1, y * 2 + 1) ? 1 : 2
                var bits = depth.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
            }
        }
        pixels.append(Data(repeating: 2, count: depthSide * depthSide))
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
    }

    private static func export(_ scan: URL, in root: URL, name: String, refined: Bool,
                               sharp: Bool = false) throws -> URL {
        let output = root.appendingPathComponent(name + ".zip")
        try BeamNativeOBJExporter.writePackage(from: scan, to: output, planarOverlap: refined,
                                               preferSharpTextures: sharp, isCancelled: { false })
        let folder = root.appendingPathComponent(name)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", output.path, "-d", folder.path]
        try unzip.run()
        unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)
        return folder
    }

    private static func texture(_ index: Int, in folder: URL) -> URL {
        folder.appendingPathComponent("frame-\(index).jpg")
    }

    private struct Image {
        var bytes: [UInt8]

        init(reading url: URL, context: CIContext) throws {
            guard let image = CIImage(contentsOf: url), image.extent.width == 128, image.extent.height == 128 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            bytes = Array(repeating: 0, count: imageSide * imageSide * 4)
            context.render(image, toBitmap: &bytes, rowBytes: imageSide * 4, bounds: image.extent, format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }

        func pixel(x: Float, y: Float, cameraX: Float) -> SIMD3<Int> {
            let px = Int(64 + (x - cameraX) * 64)
            let py = imageSide - 1 - Int(64 + y * 64)
            let offset = (py * imageSide + px) * 4
            return SIMD3(Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]))
        }
    }
}

extension BeamTextureLocalExposureTests {
    // A front-facing blurred view, a sharp 14° oblique view, clipped highlights
    // and a high-contrast obstruction at half the wall distance.
    private enum View: Int, CaseIterable { case blurred, sharp, glare, obstructed, slats }
    private static let digits = ["111101101101111", "111001111100111", "101101111001001"] // 024

    private static func labelFrame(_ view: View) throws -> BeamScanStore.Frame {
        let angle: Float = view == .sharp ? 14 * .pi / 180 : 0
        let c = cos(angle), s = sin(angle)
        let side = view == .slats ? 256 : depthSide
        let pose: [Float] = [c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 2 * s, 0, 2 * c - 2, 1]
        let metadata = BeamScanStore.Metadata(
            timestamp: Double(view.rawValue + 1), cameraToWorld: pose,
            intrinsics: [128, 0, 0, 0, 128, 0, 64, 64, 1], colorWidth: imageSide, colorHeight: imageSide,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil, colorPrimaries: nil,
            transferFunction: nil, depthWidth: side, depthHeight: side, hasConfidence: true)
        func depth(_ x: Float, _ y: Float) -> Float {
            if view == .obstructed && abs(x - 64) < 32 && abs(y - 64) < 20 { return 1 }
            return 2 * c / (c + s * ((x - 64) / 128))
        }
        let masks = digits.map { Array($0.utf8) }
        func label(_ x: Int, _ y: Int) -> Int {
            guard (0..<48).contains(x), (0..<20).contains(y), x % 16 < 12 else { return 194 }
            return masks[x / 16][y / 4 * 3 + (x % 16) / 4] == 49 ? 36 : 194
        }
        var data = Data()
        for y in 0..<imageSide {
            for x in 0..<imageSide {
                let u = Float(x) + 0.5, v = Float(y) + 0.5
                let z = depth(u, v)
                let px = Int(floor((2 * s + z * (c * ((u - 64) / 128) - s)) * 64 + 22))
                let py = Int(floor(z * (v - 64) / 2 + 10))
                switch view {
                case .blurred:
                    var sum = 0
                    for dy in -4...4 { for dx in -4...4 { sum += label(px + dx, py + dy) } }
                    data.append(UInt8(sum / 81))
                case .sharp:
                    data.append(UInt8(label(px, py)))
                case .glare:
                    data.append((x + y).isMultiple(of: 3) ? 218 : 255)
                case .obstructed:
                    data.append(z < 2 ? ((x + y).isMultiple(of: 2) ? 24 : 226) : 194)
                case .slats:
                    data.append(x.isMultiple(of: 2) ? 24 : 226)
                }
            }
        }
        data.append(Data(repeating: 128, count: imageSide * imageSide / 2))
        let scale = Float(imageSide) / Float(side)
        for y in 0..<side {
            for x in 0..<side {
                var z = depth((Float(x) + 0.5) * scale, (Float(y) + 0.5) * scale)
                // Thin foreground slats are invisible on a stride-two depth grid.
                if view == .slats && x % 4 == 1 { z = 1 }
                withUnsafeBytes(of: &z) { data.append(contentsOf: $0) }
            }
        }
        data.append(Data(repeating: 2, count: side * side))
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: data)
    }

    private struct Plate {
        var geometry: [String] = []
        var sample = [Int](repeating: -1, count: 45)
        var source = [Int](repeating: -1, count: 45)

        var readable: Int {
            digits.indices.filter { digit in
                let values = sample[(digit * 15)..<(digit * 15 + 15)]
                let pattern = values.map { $0 < 115 ? "1" : "0" }.joined()
                return pattern == digits[digit] && values.max()! - values.min()! > 100
            }.count
        }

        // Compare brightness across equal-reflectance neighbors at each material boundary.
        var seam: Int {
            let mask = Array(digits.joined())
            var worst = 0
            for i in mask.indices {
                var neighbors: [Int] = []
                if i % 3 != 2 { neighbors.append(i + 1) }
                if i % 15 < 12 { neighbors.append(i + 3) }
                if i % 3 == 2 && i < 30 { neighbors.append(i + 13) }
                for j in neighbors where mask[i] == mask[j] && source[i] != source[j] {
                    worst = max(worst, abs(sample[i] - sample[j]))
                }
            }
            return worst
        }
    }

    private static func readPlate(_ folder: URL) throws -> Plate {
        let text = try String(contentsOf: folder.appendingPathComponent("mesh.obj"), encoding: .utf8)
        let context = CIContext()
        var images: [Int: Image] = [:], material = -1
        var positions: [SIMD3<Float>] = [], uv: [SIMD2<Float>] = []
        var result = Plate()
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "usemtl": material = Int(words[1].split(separator: "-").last!)!
            case "v":
                positions.append([Float(words[1])!, Float(words[2])!, Float(words[3])!])
                result.geometry.append(String(line))
            case "vt": uv.append([Float(words[1])!, 1 - Float(words[2])!])
            case "f":
                let face = words.dropFirst().map { $0.split(separator: "/").map { Int($0)! - 1 } }
                result.geometry.append(face.map { String($0[0]) }.joined(separator: " "))
                let xyz = face.map { positions[$0[0]] }
                guard xyz.allSatisfy({ abs($0.z + 2) < 0.003 }) else { continue }
                let p = xyz.map { SIMD2($0.x, -$0.y) * 64 }
                let a = p[1] - p[0], b = p[2] - p[0], determinant = a.x * b.y - b.x * a.y
                guard abs(determinant) > 1e-8 else { continue }
                for i in result.sample.indices where result.sample[i] < 0 {
                    let x = Float(i / 15 * 16 + i % 3 * 4 - 20) + 0.17
                    let y = Float(i % 15 / 3 * 4 - 8) + 0.23
                    let d = SIMD2(x, y) - p[0]
                    let u = (d.x * b.y - d.y * b.x) / determinant
                    let v = (a.x * d.y - a.y * d.x) / determinant
                    guard u >= 0, v >= 0, u + v <= 1 else { continue }
                    let coords = face.map { uv[$0[1]] }
                    let point = ((1 - u - v) * coords[0] + u * coords[1] + v * coords[2]) * Float(imageSide)
                    if images[material] == nil { images[material] = try Image(reading: texture(material, in: folder), context: context) }
                    let offset = (Int(point.y) * imageSide + Int(point.x)) * 4
                    result.sample[i] = Int(images[material]!.bytes[offset + 1])
                    result.source[i] = material
                }
            default: break
            }
        }
        precondition(!result.sample.contains(-1), "Missing sampled wall behind the label")
        return result
    }

    private static func verifyVisibleSharpSource(in root: URL) throws {
        for views in [[View.blurred, .sharp], Array(View.allCases.prefix(4)), View.allCases] {
            let name = "label-\(views.count)"
            let scan = root.appendingPathComponent(name + ".beamscan")
            let store = try BeamScanStore(url: scan, framesPerBlock: 1)
            for view in views {
                store.waitForPendingWrites()
                let frame = try labelFrame(view)
                precondition(store.offer(at: frame.metadata.timestamp) { frame })
            }
            let done = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 10) == .success)
            _ = try result!.get()
            let base = try readPlate(export(scan, in: root, name: name + "-base", refined: true))
            let chosen = try readPlate(export(scan, in: root, name: name + "-sharp", refined: true, sharp: true))
            print("G05 \(name) characters \(base.readable) → \(chosen.readable), seam \(base.seam) → \(chosen.seam), " +
                  "sources \(Set(base.source).sorted()) → \(Set(chosen.source).sorted())")
            fflush(stdout)
            precondition(base.geometry == chosen.geometry)
            precondition(chosen.source.allSatisfy { $0 == View.sharp.rawValue })
            precondition(chosen.readable == 3 && chosen.seam <= base.seam)
            if views.count >= 4 { precondition(base.readable < chosen.readable) }
        }
    }
}
