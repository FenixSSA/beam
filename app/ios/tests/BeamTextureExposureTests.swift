// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import CoreVideo
import Foundation

@main
enum BeamTextureExposureTests {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let scan = root.appendingPathComponent("lighting.beamscan")
        let store = try BeamScanStore(url: scan, framesPerBlock: 1)
        let frames = try [
            frame(timestamp: 1, cameraX: 0, depth: 2, luma: (74, 90)),
            frame(timestamp: 2, cameraX: 0.4, depth: 2, luma: (130, 155)),
            frame(timestamp: 3, cameraX: 0.4, depth: 1, luma: (95, 175)),
            frame(timestamp: 4, cameraX: 9, depth: 2, luma: (150, 190))
        ]
        for frame in frames {
            store.waitForPendingWrites()
            precondition(store.offer(at: frame.metadata.timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()
        let index = scan.appendingPathComponent("index.json")
        let originalIndex = try Data(contentsOf: index)
        let package = root.appendingPathComponent("surface.zip")
        try BeamNativeOBJExporter.writePackage(from: scan, to: package, isCancelled: { false })
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", package.path, "-d", root.path]
        try unzip.run()
        unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)

        let context = CIContext(options: [.cacheIntermediates: false])
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func levels(_ url: URL, x: Int = 32) throws -> [Int] {
            guard let image = CIImage(contentsOf: url) else { throw CocoaError(.fileReadCorruptFile) }
            return [16, 48].map { y in
                var pixel = [UInt8](repeating: 0, count: 4)
                context.render(image, toBitmap: &pixel, rowBytes: 4,
                               bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: srgb)
                return Int(pixel[1])
            }
        }
        var raw: [[Int]] = [], exported: [[Int]] = []
        for (index, frame) in frames.enumerated() {
            let reference = root.appendingPathComponent("raw-\(index).jpg")
            try context.writeJPEGRepresentation(of: frame.cameraImage(), to: reference, colorSpace: srgb)
            raw.append(try levels(reference))
            exported.append(try levels(root.appendingPathComponent("frame-\(index).jpg")))
        }
        for band in 0..<2 {
            let initial = abs(raw[0][band] - raw[1][band])
            let corrected = abs(exported[0][band] - exported[1][band])
            guard initial > 40, corrected <= 9 else {
                throw NSError(domain: "BeamTextureExposureTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Same wall under two exposures still has a seam: \(initial) → \(corrected) levels"
                ])
            }
        }
        for index in 0..<2 {
            precondition(abs(exported[index][0] - exported[index][1]) >= 12, "Wall detail was flattened")
        }
        precondition(Array(exported[2...]) == Array(raw[2...]), "Occluded or disconnected surfaces changed exposure")
        let highlights = try levels(root.appendingPathComponent("frame-0.jpg"), x: 4).sorted()
        precondition(highlights[0] > 208 && highlights[1] - highlights[0] >= 5,
                     "Raising midtones clipped the two highlight levels to white")
        let after = try Data(contentsOf: index)
        precondition(after == originalIndex)
        try verifyWhiteBalance(in: root)
        try verifyReturningViewBalancesExposure()
        print("Exposure, detail, occlusions, separate rooms and original source verified: \(raw) → \(exported)")
    }

    private static func verifyReturningViewBalancesExposure() throws {
        var exposure = BeamTextureExposure()
        for index in 0...8 {
            let cameraX = index == 0 ? Float.zero : index == 8 ? 0.22 : Float(index * 6)
            let luma: (UInt8, UInt8) = index == 0 ? (72, 90) : (130, 155)
            let observation = try frame(timestamp: Double(index + 1), cameraX: cameraX, depth: 2, luma: luma)
            try observation.withPixels { color, depth in
                try exposure.observe(frame: index, color: color, depth: depth, geometry: observation.metadata.geometry,
                                     filter: BeamDepthFilter(), isCancelled: { false })
            }
        }
        let adjusted = try exposure.adjustments(isCancelled: { false })
        precondition(adjusted[0].stops - adjusted[8].stops > 0.5,
                     "A later pass must balance the same wall after leaving the recent-frame window")
        precondition(adjusted[1...7].allSatisfy { abs($0.stops) < 0.01 },
                     "Disconnected walls must keep their original exposure")
    }

    private static func frame(timestamp: Double, cameraX: Float, depth: Float, luma: (UInt8, UInt8),
                              chroma: (UInt8, UInt8) = (128,128)) throws -> BeamScanStore.Frame {
        let side = 64
        let metadata = BeamScanStore.Metadata(timestamp: timestamp,
            cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, cameraX,0,0,1],
            intrinsics: [64,0,0, 0,64,0, 32,32,1], colorWidth: side, colorHeight: side,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
            depthWidth: side, depthHeight: side, hasConfidence: true)
        let half = side * side / 2
        var pixels = Data(repeating: luma.0, count: half)
        pixels.append(Data(repeating: luma.1, count: half))
        // Narrow specular highlights must retain their gradation when the dark frame is brightened.
        for y in 0..<side {
            for x in 0..<8 { pixels[y * side + x] = y < side / 2 ? 208 : 230 }
        }
        for _ in 0..<(half / 2) {
            pixels.append(chroma.0)
            pixels.append(chroma.1)
        }
        let depths = [Float](repeating: depth, count: side * side)
        depths.withUnsafeBytes { pixels.append(contentsOf: $0) }
        pixels.append(Data(repeating: 2, count: side * side))
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
    }

    private static func verifyWhiteBalance(in root: URL) throws {
        let scan = root.appendingPathComponent("color.beamscan")
        let store = try BeamScanStore(url: scan, framesPerBlock: 1)
        let frames = try [
            frame(timestamp: 1, cameraX: 0, depth: 2, luma: (95, 133), chroma: (115, 141)),
            frame(timestamp: 2, cameraX: 0.22, depth: 2, luma: (95, 133), chroma: (141, 115)),
            frame(timestamp: 3, cameraX: 0.22, depth: 1, luma: (107, 153), chroma: (150, 112)),
            frame(timestamp: 4, cameraX: 8, depth: 2, luma: (103, 143), chroma: (117, 145))
        ]
        for frame in frames {
            store.waitForPendingWrites()
            precondition(store.offer(at: frame.metadata.timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()

        let context = CIContext(options: [.cacheIntermediates: false])
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        func levels(_ path: URL) throws -> [SIMD3<Int>] {
            guard let image = CIImage(contentsOf: path) else { throw CocoaError(.fileReadCorruptFile) }
            return [16, 48].map { y in
                var bytes = [UInt8](repeating: 0, count: 4)
                context.render(image, toBitmap: &bytes, rowBytes: 4,
                               bounds: CGRect(x: 32, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: srgb)
                return SIMD3(Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
            }
        }

        func export(planarOverlap: Bool, name: String) throws -> URL {
            let output = root.appendingPathComponent(name + ".zip")
            try BeamNativeOBJExporter.writePackage(from: scan, to: output, planarOverlap: planarOverlap,
                                                   isCancelled: { false })
            let directory = root.appendingPathComponent(name)
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            unzip.arguments = ["-qq", output.path, "-d", directory.path]
            try unzip.run()
            unzip.waitUntilExit()
            precondition(unzip.terminationStatus == 0)
            return directory
        }

        let rawDir = try export(planarOverlap: false, name: "color-raw")
        let outputDir = try export(planarOverlap: true, name: "color-corrected")
        let raw = try frames.indices.map { try levels(rawDir.appendingPathComponent("frame-\($0).jpg")) }
        let balanced = try frames.indices.map { try levels(outputDir.appendingPathComponent("frame-\($0).jpg")) }
        print("RGB values on two exposures of the same wall, an occluder and an isolated surface: \(raw) → \(balanced)")
        for level in 0..<2 {
            let rawChromaMismatch = (raw[0][level].x - raw[0][level].z) - (raw[1][level].x - raw[1][level].z)
            let a = balanced[0][level], b = balanced[1][level]
            guard abs(rawChromaMismatch) > 50,
                  abs(a.x - b.x) <= 11 && abs(a.y - b.y) <= 11 && abs(a.z - b.z) <= 11,
                  abs(a.x - a.z) <= 11 && abs(b.x - b.z) <= 11 else {
                throw NSError(domain: "BeamTextureExposureTests", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Opposite color casts on the same wall remain visible"
                ])
            }
        }
        for index in 0..<2 {
            precondition(abs(balanced[index][0].y - balanced[index][1].y) >= 32,
                         "The correction reduced the contrast of two real wall tones")
        }
        for index in 2..<4 {
            let rawJPEG = try Data(contentsOf: rawDir.appendingPathComponent("frame-\(index).jpg"))
            let correctedJPEG = try Data(contentsOf: outputDir.appendingPathComponent("frame-\(index).jpg"))
            precondition(rawJPEG == correctedJPEG, "Changed a texture without geometrically confirmed observations")
        }

        let aborted = root.appendingPathComponent("canceled-color.zip")
        var writing = false
        do {
            try BeamNativeOBJExporter.writePackage(from: scan, to: aborted, progress: {
                if case .measuringPlanes = $0 { writing = true }
            }, isCancelled: { writing })
            fatalError("Ignoring cancellation in overlap measurement published an archive")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: aborted.path))
    }
}
