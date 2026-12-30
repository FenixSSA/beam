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

import CoreVideo
import Foundation
import simd

@main
enum BeamNativeOBJTests {
    static func main() throws {
        var overview = BeamScanOverview(cellSize: 0.01, pointLimit: 32)
        let positions = (0..<250).map { BeamMetalPoint(position: SIMD3(Float($0) * 0.05, 0, 0), color: .zero) }
        overview.include(Array(positions.prefix(125)))
        overview.include(Array(positions.suffix(125)))
        precondition(overview.points.count < 32)
        precondition(overview.points.first?.position.x == 0 && overview.points.contains { $0.position.x > 12 })
        precondition(overview.points.allSatisfy { sample in positions.contains { $0.position == sample.position } })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.beamscan")
        let store = try BeamScanStore(url: url, framesPerBlock: 1)
        for t in [1.0, 2.0] {
            let m = BeamScanStore.Metadata(timestamp: t, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, 2,3,4,1],
                                           intrinsics: [32,0,0, 0,32,0, 16,16,1], colorWidth: 32, colorHeight: 32,
                                           colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                           yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                                           depthWidth: 4, depthHeight: 4, hasConfidence: true)
            var pixels = Data(repeating: 200, count: 32*32)
            pixels.append(Data(repeating: 128, count: 32*16))
            for _ in 0..<4 {
                for x in 0..<4 {
                    let d: Float = x == 3 ? 4 : 2
                    var bits = d.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
                }
            }
            pixels.append(Data(repeating: 2, count: 16))
            let frame = try BeamScanStore.Frame(metadata: m, packedPixels: pixels)
            precondition(store.offer(at: t) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()
        let zip = root.appendingPathComponent("scan.zip")
        do {
            try BeamNativeOBJExporter.writePackage(from: url, to: zip, isCancelled: { true })
            fatalError("Cancellation ignored")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: zip.path))
        try BeamNativeOBJExporter.writePackage(from: url, to: zip, isCancelled: { false })
        let originalArchive = try Data(contentsOf: zip)
        let initialEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        var checks = 0
        do {
            try BeamNativeOBJExporter.writePackage(from: url, to: zip, isCancelled: {
                checks += 1
                return checks >= 18
            })
            fatalError("Cancellation during reconstruction ignored")
        } catch is CancellationError {}
        let updatedArchive = try Data(contentsOf: zip)
        let finalEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(updatedArchive == originalArchive && Set(initialEntries) == Set(finalEntries))
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", zip.path, "-d", root.path]
        try unzip.run(); unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)
        let obj = try String(contentsOf: root.appendingPathComponent("mesh.obj"), encoding: .utf8)
        let lines = obj.split(separator: "\n")
        let faces = lines.filter { $0.hasPrefix("f ") }
        precondition(faces.count == 12, "Expected 12 faces on two aligned passes, got \(faces.count)")
        let v = lines.filter { $0.hasPrefix("v ") }.map { line in line.split(separator: " ").dropFirst().map { Float($0)! } }
        precondition(v.count == 12 && v.allSatisfy { $0[2] == 2 }, "Connected the two sides of a depth jump")
        precondition(v.map { $0[0] }.max()! - v.map { $0[0] }.min()! == 1, "Scale changed")
        precondition(lines.filter { $0.hasPrefix("vt ") }.count == v.count)
        let material = try String(contentsOf: root.appendingPathComponent("mesh.mtl"), encoding: .utf8)
        let used = Set(lines.filter { $0.hasPrefix("usemtl ") }.map { String($0.dropFirst(7)) })
        let entries = material.components(separatedBy: .newlines)
        let declared = entries.filter { $0.hasPrefix("newmtl ") }.map { String($0.dropFirst(7)) }
        let maps = entries.filter { $0.hasPrefix("map_Kd ") }.map { String($0.dropFirst(7)) }
        precondition(declared.count == 1 && Set(declared) == used)
        let images = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".jpg") }
        precondition(maps.count == 1 && Set(images) == Set(maps), "Identical observations should share one referenced JPEG")
        let jpeg = try Data(contentsOf: root.appendingPathComponent(maps[0]))
        precondition(jpeg.starts(with: [0xff,0xd8]))
        let hash = try Data(contentsOf: url.appendingPathComponent("index.json"))
        guard try BeamScanStore.Reader(url: url).summary.frameCount == 2, !hash.isEmpty else { fatalError("Damaged source") }
        if CommandLine.arguments.count > 1 {
            try FileManager.default.copyItem(at: zip, to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        try verifyPhotoContour(in: root)
        try verifySteppedDepthContour(in: root)
        try verifySurfaceVisibility(in: root)
        try verifyLoopOverlap(in: root)
        try verifyFlatWallWithOpening(in: root, name: "single", translations: [0])
        try verifyFlatWallWithOpening(in: root, name: "separate", translations: [0, 4])
        try verifyFlatWallWithOpening(in: root, name: "repeated", translations: [0, 4, 4])
        try verifyFlatWallWithOpening(in: root, name: "changed-texture", translations: [0, 0],
                                      alterSecondTexture: true)
        for filename in ["mesh.obj", "mesh.mtl", "planes.json", "frame-0.jpg", "frame-1.jpg"] {
            let separate = try Data(contentsOf: root.appendingPathComponent("wall-separate-true/\(filename)"))
            let repeated = try Data(contentsOf: root.appendingPathComponent("wall-repeated-true/\(filename)"))
            precondition(separate == repeated, "Repeating an identical observation changed \(filename)")
        }
        try verifyThinTwoSidedWall(in: root)
        try verifyMultiviewWall(in: root)
        print("Native Beam OBJ verified: duplicate views, measured one-meter span, depth jump, JPEG, UV, cancellation.")
    }

    private static func verifySteppedDepthContour(in root: URL) throws {
        let archive = root.appendingPathComponent("stepped-edge.beamscan")
        let store = try BeamScanStore(url: archive, framesPerBlock: 1)
        let colorSize = 128, depthSize = 32
        let metadata = BeamScanStore.Metadata(
            timestamp: 1, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1],
            intrinsics: [128,0,0, 0,128,0, 64,64,1], colorWidth: colorSize, colorHeight: colorSize,
            colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
            depthWidth: depthSize, depthHeight: depthSize, hasConfidence: true)
        var data = Data(repeating: 128, count: colorSize * colorSize * 3 / 2)
        for y in 0..<depthSize {
            for x in 0..<depthSize {
                var bits = (x < 8 + y / 2 ? Float(1) : 2).bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        data.append(Data(repeating: 2, count: depthSize * depthSize))
        let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: data)
        precondition(store.offer(at: 1) { frame })
        let done = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()

        func contourVariance(_ triangles: [[SIMD3<Float>]]) -> Float {
            var contour: [Int: SIMD2<Float>] = [:]
            for point in triangles.joined() where point.z == -1 {
                let pixel = SIMD2(point.x, -point.y) * Float(depthSize) + 16
                let row = Int(floor(pixel.y))
                guard (6...24).contains(row), pixel.x > (contour[row]?.x ?? -.infinity) else { continue }
                contour[row] = pixel
            }
            let residuals = contour.keys.sorted().map { row in
                let pixel = contour[row]!
                return pixel.x - 0.5 * pixel.y
            }
            precondition(residuals.count == 19)
            let mean = residuals.reduce(0, +) / Float(residuals.count)
            return residuals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(residuals.count)
        }
        let before = try readFaces(from: archive, in: root, planarOverlap: false, refinePhotoEdges: false)
        let after = try readFaces(from: archive, in: root, planarOverlap: false, refinePhotoEdges: true)
        precondition(after.count == before.count && after.allSatisfy { Set($0.map(\.z)).count == 1 },
                     "Silhouette smoothing must not fill gaps or connect foreground and background")
        let beforeVariance = contourVariance(before), afterVariance = contourVariance(after)
        precondition(afterVariance < beforeVariance * 0.65, "The stepped edge should deviate less from a straight line")
        print("Stepped depth boundary variance: \(beforeVariance) → \(afterVariance) square depth samples.")
    }

    private static func verifyPhotoContour(in root: URL) throws {
        for (hasColorEdge, hasBackground) in [(false, true), (true, true), (true, false)] {
            let archive = root.appendingPathComponent("photo-edge-\(hasColorEdge)-\(hasBackground).beamscan")
            let store = try BeamScanStore(url: archive, framesPerBlock: 1)
            let colorSize = 256, depthSize = 32
            let metadata = BeamScanStore.Metadata(
                timestamp: 1, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1],
                intrinsics: [256,0,0, 0,256,0, 128,128,1], colorWidth: colorSize, colorHeight: colorSize,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: depthSize, depthHeight: depthSize, hasConfidence: true)
            let row = (0..<colorSize).map { UInt8(hasColorEdge && $0 >= 128 ? 60 : 190) }
            var data = Data()
            for _ in 0..<colorSize { data.append(contentsOf: row) }
            data.append(Data(repeating: 128, count: colorSize*colorSize/2))
            for _ in 0..<depthSize {
                for x in 0..<depthSize {
                    var bits = (x < 16 ? Float(1) : hasBackground ? 2 : 0).bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
                }
            }
            data.append(Data(repeating: 2, count: depthSize*depthSize))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: data)
            precondition(store.offer(at: 1) { frame })
            let done = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; done.signal() }
            precondition(done.wait(timeout: .now() + 10) == .success)
            _ = try result!.get()
            func edge(_ enabled: Bool) throws -> Float {
                let faces = try readFaces(from: archive, in: root, planarOverlap: false, refinePhotoEdges: enabled)
                precondition(!faces.isEmpty && faces.allSatisfy { Set($0.map(\.z)).count == 1 }, "Depth layers must stay separate")
                return faces.flatMap { $0 }.filter { $0.z == -1 }.map(\.x).max()!
            }
            let original = try edge(false), refined = try edge(true)
            precondition(abs(original + 0.015625) < 0.0001)
            if hasColorEdge {
                let minimum: Float = hasBackground ? -0.004 : -0.006
                precondition(refined > minimum && refined < 0.003,
                             "Contour did not follow the supported image edge: \(refined)")
            } else {
                precondition(original == refined, "An untextured depth edge must stay at the measured position")
            }
        }
    }

    private static func verifySurfaceVisibility(in root: URL) throws {
        typealias View = (x: Float, depth: Float, confidence: UInt8)
        let background: [View] = [(0.13, 2, 2), (-0.13, 2, 2)]
        let separatedBackground: [View] = [(-0.34, 2, 2), (-0.18, 2, 2), (0.18, 2, 2)]
        let confirmation: View = (0.29, 1.4, 2)
        let cases: [(name: String, witnesses: [View], keepPatch: Bool, depthStep: Float)] = [
            ("free-space", background, false, 0),
            ("close-views", [(0.13, 2, 2), (0.19, 2, 2)], true, 0),
            ("low-confidence", [(0.13, 2, 1), (-0.13, 2, 1)], true, 0),
            ("occlusion", [(0.13, 1, 2), (-0.13, 1, 2)], true, 0),
            ("confirmation", background + [confirmation], true, 0),
            ("disappeared", [confirmation] + separatedBackground, false, 0),
            ("disappeared-with-depth-edges", [confirmation] + separatedBackground, false, 0.08),
            ("foreground-at-depth-edges", [confirmation] + separatedBackground, true, -0.65),
            ("latest-confirmation", separatedBackground + [confirmation], true, 0),
            ("two-later-views", [confirmation] + background, true, 0),
            ("similar-later-views", [confirmation, (-0.31, 2, 2), (-0.25, 2, 2), (-0.19, 2, 2)], true, 0)
        ]
        for (name, witnesses, keepPatch, depthStep) in cases {
            let url = root.appendingPathComponent(name + ".beamscan")
            let store = try BeamScanStore(url: url, framesPerBlock: 1)
            let width = 16
            let views: [View] = [(0, 2, 2)] + witnesses
            for (i, view) in views.enumerated() {
                store.waitForPendingWrites()
                let timestamp = Double(i + 1)
                let metadata = BeamScanStore.Metadata(
                    timestamp: timestamp, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, view.x,0,0,1],
                    intrinsics: [16,0,0, 0,16,0, 8,8,1], colorWidth: width, colorHeight: width,
                    colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                    yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                    depthWidth: width, depthHeight: width, hasConfidence: true)
                var pixels = Data(repeating: 128, count: width * width * 3 / 2)
                for y in 0..<width {
                    for x in 0..<width {
                        let isPatch = i == 0 && (6..<10).contains(x) && (6..<10).contains(y)
                        let step = i > 1 && x.isMultiple(of: 2) ? depthStep : 0
                        var bits = (isPatch ? Float(1.4) : view.depth + step).bitPattern.littleEndian
                        withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
                    }
                }
                pixels.append(Data(repeating: view.confidence, count: width * width))
                let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
                precondition(store.offer(at: timestamp) { frame })
            }
            let finished = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; finished.signal() }
            precondition(finished.wait(timeout: .now() + 10) == .success)
            _ = try result!.get()
            let faces = try readFaces(from: url, in: root, planarOverlap: false)
            // Match a vertex belonging to the first frame. The confirming view
            // can emit its own surface at z = -1.4 with a shifted sampling grid.
            let patchEdge = (-1.5 as Float) * 1.4 / 16
            let patchPresent = faces.contains { face in
                face.contains { abs($0.z + 1.4) < 0.001 && abs($0.x - patchEdge) < 0.0001 }
            }
            if patchPresent != keepPatch {
                FileHandle.standardError.write(Data("Unexpected front patch in \(name): \(patchPresent)\n".utf8))
                preconditionFailure("Surface visibility regression")
            }
        }
        print("Surface visibility verified: free space, confidence, occlusion and chronological support.")
    }

    private static func verifyLoopOverlap(in root: URL) throws {
        let source = root.appendingPathComponent("loop.beamscan")
        let width = 20
        let store = try BeamScanStore(url: source, framesPerBlock: 1, maximumPendingFrames: 12)
        let returnFrame = 68
        let oppositeFrame = returnFrame + 1
        for index in 0...oppositeFrame {
            store.waitForPendingWrites()
            let xOffset: Float = index == returnFrame ? 0 : 10 * Float(index)
            let timestamp = Double(index + 1)
            // The last camera sees the same surface from the opposite side.
            let pose: [Float] = index == oppositeFrame ? [-1,0,0,0, 0,1,0,0, 0,0,-1,0, 0,0,-4,1]
                                           : [1,0,0,0, 0,1,0,0, 0,0,1,0, xOffset,0,0,1]
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp, cameraToWorld: pose,
                intrinsics: [20,0,0, 0,20,0, 10,10,1], colorWidth: width, colorHeight: width,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: width, depthHeight: width, hasConfidence: true)
            var pixels = Data(repeating: 200, count: width * width)
            pixels.append(Data(repeating: 128, count: width * width / 2))
            for y in 0..<width {
                for x in 0..<width {
                    let depth: Float
                    if (7...12).contains(x), (7...12).contains(y) {
                        // A measured surface behind the opening is seen only on the return pass.
                        depth = index == returnFrame ? 3 : 0
                    } else if index == returnFrame, (14...18).contains(x), (2...6).contains(y) {
                        // A previously occluded protrusion. The second surface is real.
                        depth = 1.65 + Float(x - 14) * 0.04 + Float(y % 2) * 0.015
                    } else {
                        depth = 2
                    }
                    var bits = depth.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
                }
            }
            pixels.append(Data(repeating: 2, count: width * width))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
            precondition(store.offer(at: timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        let scan = try result!.get()
        precondition(scan.frameCount == oppositeFrame + 1)
        let reader = try BeamScanStore.Reader(url: source)
        var reference = BeamScanOverview(cellSize: 0.01, pointLimit: 32)
        var streamed = reference
        let filter = BeamDepthFilter(confidence: 2)
        try reader.forEachFrame { frame in
            reference.include(frame.makePointCloud(filter: filter))
            streamed.include(frame, filter: filter)
            precondition(streamed.points.map(\.position) == reference.points.map(\.position))
            precondition(streamed.points.map(\.color) == reference.points.map(\.color))
        }
        precondition(streamed.points.count > 1 && streamed.points.count < 32)

        let raw = try readFaces(from: source, in: root, planarOverlap: false)
        let merged = try readFaces(from: source, in: root, planarOverlap: true)
        guard merged.count < raw.count - 150 else { print("The return pass kept overlapping wall faces: \(raw.count) → \(merged.count)"); exit(1) }
        let rawDetails = raw.filter { $0.contains { $0.z != -2 } }
        let mergedDetails = merged.filter { $0.contains { $0.z != -2 } }
        precondition(!rawDetails.isEmpty && mergedDetails == rawDetails,
                     "Depth behind the opening or the protruding detail changed")

        func backFaces(_ faces: [[SIMD3<Float>]]) -> [[SIMD3<Float>]] {
            faces.filter { simd_cross($0[1] - $0[0], $0[2] - $0[0]).z < 0 }
        }
        let rawBackFaces = backFaces(raw)
        precondition(!rawBackFaces.isEmpty && backFaces(merged) == rawBackFaces,
                     "Removed the measured opposite side of the plane")

        let rawVertices = Set(raw.flatMap { $0 })
        let mergedVertices = Set(merged.flatMap { $0 })
        precondition(mergedVertices.isSubset(of: rawVertices), "The exporter inserted unsampled vertices")
        for x: Float in [-0.95, 0.95] {
            precondition(mergedVertices.contains { abs($0.x - x) < 0.0001 && $0.z == -2 },
                         "The measured wall edge changed")
        }
        let coversOpening = merged.contains { face in
            guard face.allSatisfy({ abs($0.x) < 2 && $0.z == -2 }) else { return false }
            let center = (face[0] + face[1] + face[2]) / 3
            return abs(center.x) < 0.24 && abs(center.y) < 0.24
        }
        precondition(!coversOpening, "The measured opening was filled")
        print("Planar return pass: \(raw.count)→\(merged.count) faces; opening, background depth, protrusion, opposite side and UV retained.")
    }

    private static func readFaces(from source: URL, in root: URL, planarOverlap: Bool,
                                  verifySharedIndices: Bool = false, refinePhotoEdges: Bool? = nil) throws -> [[SIMD3<Float>]] {
        let filename = "\(source.deletingPathExtension().lastPathComponent)-\(planarOverlap)"
            + (refinePhotoEdges.map { "-photo-\($0)" } ?? "")
        let destination = root.appendingPathComponent(filename + ".zip")
        try BeamNativeOBJExporter.writePackage(from: source, to: destination, planarOverlap: planarOverlap,
                                               refinePhotoEdges: refinePhotoEdges ?? true, isCancelled: { false })
        let contents = root.appendingPathComponent(filename, isDirectory: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", destination.path, "-d", contents.path]
        try unzip.run()
        unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)
        let obj = try String(contentsOf: contents.appendingPathComponent("mesh.obj"), encoding: .utf8)
        var vertices: [SIMD3<Float>] = []
        var uvs = 0
        var faces: [[SIMD3<Float>]] = []
        for line in obj.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "v":
                vertices.append(SIMD3(Float(words[1])!, Float(words[2])!, Float(words[3])!))
            case "vt":
                precondition(words.dropFirst().allSatisfy { (0...1).contains(Float($0)!) })
                uvs += 1
            case "f":
                faces.append(words.dropFirst().map { reference in
                    let indices = reference.split(separator: "/").map { Int($0)! }
                    precondition(indices.count == 2 && (1...uvs).contains(indices[1]))
                    return vertices[indices[0] - 1]
                })
            default:
                break
            }
        }
        if verifySharedIndices {
            precondition(Set(vertices).count == vertices.count, "Coincident wall vertices have different OBJ indices")
        }
        return faces
    }

    private static func verifyFlatWallWithOpening(in root: URL, name: String, translations: [Float],
                                                  alterSecondTexture: Bool = false) throws {
        let source = root.appendingPathComponent("wall-\(name).beamscan")
        let width = 64
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        for (number, translation) in translations.enumerated() {
            let timestamp = Double(number + 1)
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp, cameraToWorld: [1,0,0,0, 0,1,0,0, 0,0,1,0, translation,0,0,1],
                intrinsics: [64,0,0, 0,64,0, 32,32,1], colorWidth: width, colorHeight: width,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: width, depthHeight: width, hasConfidence: true)
            var pixels = Data(repeating: translation == 0 ? 180 : 100, count: width * width)
            if alterSecondTexture && number == 1 {
                pixels[10 * width + 10] = 255
            }
            pixels.append(Data(repeating: 128, count: width * width / 2))
            for y in 0..<width {
                for x in 0..<width {
                    let opening = (22...40).contains(x) && (16...45).contains(y)
                    let rayX = (Float(x) + 0.5 - 32) / 64
                    let depth: Float = opening ? 0 : 2 / (1 + 0.15 * rayX)
                    var bits = depth.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
                }
            }
            pixels.append(Data(repeating: 2, count: width * width))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
            precondition(store.offer(at: timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()

        let clean = try readFaces(from: source, in: root, planarOverlap: true,
                                  verifySharedIndices: !alterSecondTexture)
        let cleanFolder = root.appendingPathComponent("wall-\(name)-true")
        let materials = try String(contentsOf: cleanFolder.appendingPathComponent("mesh.mtl"), encoding: .utf8)
        if alterSecondTexture {
            precondition(materials.contains("map_Kd frame-1.jpg\n"), "A changed image was treated as a repeat")
            print("A second texture with one changed luma byte remained eligible for tile ownership.")
            return
        }
        let raw = try readFaces(from: source, in: root, planarOverlap: false)
        guard clean.count < raw.count * 2 / 3 else {
            throw NSError(domain: "Flat wall was not simplified: \(raw.count) → \(clean.count)", code: 1)
        }

        struct Edge: Hashable {
            let start: SIMD3<Float>
            let end: SIMD3<Float>
        }
        func boundary(_ faces: [[SIMD3<Float>]]) -> Set<Edge> {
            var edges = Set<Edge>()
            for vertices in faces {
                precondition(simd_cross(vertices[1] - vertices[0], vertices[2] - vertices[0]).z > 0,
                             "The patch flipped or degenerated")
                for i in 0..<3 {
                    let start = vertices[i], end = vertices[(i + 1) % 3]
                    if edges.remove(Edge(start: end, end: start)) == nil {
                        edges.insert(Edge(start: start, end: end))
                    }
                }
            }
            return edges
        }
        precondition(clean.allSatisfy { face in
            face.allSatisfy { point in
                let localX = point.x - (point.x > 2 ? 4 : 0)
                return abs(point.z + 2 - 0.15 * localX) < 0.0001
            }
        }, "The tilted wall moved")
        let perimeter = boundary(raw)
        precondition(!perimeter.isEmpty && perimeter == boundary(clean),
                     "Simplification changed the opening, the wall outline, or introduced a seam")
        let contours = try Data(contentsOf: cleanFolder.appendingPathComponent("planes.json"))
        let planeData = try JSONSerialization.jsonObject(with: contours) as! [String: Any]
        let observedPlanes = Set(translations).count
        precondition((planeData["planes"] as! [[String: Any]]).count == observedPlanes)
        let images = try (0..<observedPlanes).map { number in
            let name = "frame-\(number).jpg"
            precondition(materials.contains("map_Kd \(name)\n"))
            return try Data(contentsOf: cleanFolder.appendingPathComponent(name))
        }
        precondition(Set(images).count == observedPlanes)
        print("Tilted walls (\(name)): \(raw.count)→\(clean.count) faces, all \(perimeter.count) boundary edges retained.")
    }

    // Sample triangle intersections in world space so a smaller OBJ alone cannot pass.
    private static func verifyMultiviewWall(in root: URL) throws {
        let source = root.appendingPathComponent("multiview-wall.beamscan")
        let width = 64
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        // Two measured views tilt in opposite directions and cross on the same wall.
        let views: [(origin: SIMD3<Float>, yaw: Float, bias: Float, slope: Float)] = [
            (SIMD3(-0.16, 0.01, 0),     0.025, -0.0018,  0.0047),
            (SIMD3( 0.12,-0.02,-0.03),  0.035,  0.0023, -0.0047),
            (SIMD3(-0.03, 0.03, 0.05), -0.030, -0.0007, -0.002),
            (SIMD3( 0.48, 0,    0.09), -0.028,  0.0010,  0.002)
        ]
        for (index, view) in views.enumerated() {
            store.waitForPendingWrites()
            let timestamp = Double(index + 1)
            let c = cos(view.yaw), s = sin(view.yaw)
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp,
                cameraToWorld: [c,0,-s,0, 0,1,0,0, s,0,c,0, view.origin.x,view.origin.y,view.origin.z,1],
                intrinsics: [64,0,0, 0,64,0, 32,32,1], colorWidth: width, colorHeight: width,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: width, depthHeight: width, hasConfidence: true)
            var pixels = Data(repeating: UInt8(160 + 12 * index), count: width * width)
            pixels.append(Data(repeating: 128, count: width * width / 2))
            for y in 0..<width {
                for x in 0..<width {
                    let imageX = (Float(x) + 0.5 - 32) / 64
                    let imageY = (32 - Float(y) - 0.5) / 64
                    let ray = SIMD3(c * imageX - s, imageY, -s * imageX - c)
                    func distance(to worldZ: Float) -> Float { (worldZ - view.origin.z) / ray.z }
                    let wallPoint = view.origin + distance(to: -2) * ray
                    let foreground = view.origin + distance(to: -1.81) * ray
                    let insideOpening = (-0.19...0.14).contains(wallPoint.x) && (-0.26...0.24).contains(wallPoint.y)
                    let insideRecess = (0.28...0.69).contains(wallPoint.x) && (-0.57 ... -0.16).contains(wallPoint.y)
                    let depth: Float
                    if (-0.65 ... -0.34).contains(foreground.x) && (-0.52 ... -0.15).contains(foreground.y) {
                        depth = distance(to: -1.81)
                    } else if insideOpening {
                        // The last view measures the back of the lower half of the opening.
                        depth = index == views.count - 1 && wallPoint.y < 0.035 ? distance(to: -2.27) : 0
                    } else if insideRecess {
                        depth = distance(to: -2.009)
                    } else {
                        let ripple = 0.0008 * sin(8 * wallPoint.y + Float(index))
                        depth = distance(to: -2 + view.bias + view.slope * wallPoint.x + ripple)
                    }
                    var bits = depth.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
                }
            }
            pixels.append(Data(repeating: 2, count: width * width))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
            precondition(store.offer(at: timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        let scan = try result!.get()
        precondition(scan.frameCount == views.count)

        let raw = try readFaces(from: source, in: root, planarOverlap: false)
        let resolved = try readFaces(from: source, in: root, planarOverlap: true)
        let regions: [(name: String, x: ClosedRange<Float>, y: ClosedRange<Float>, z: Float?, tolerance: Float)] = [
            ("central wall", -0.54...0.67, 0.31...0.59, -2, 0.003),
            ("recess", 0.37...0.60, -0.48 ... -0.25, -2.009, 0.0015),
            ("foreground", -0.56 ... -0.44, -0.40 ... -0.27, -1.81, 0.001),
            ("unmeasured opening", -0.09...0.05, 0.125...0.17, nil, 0),
            ("late background", -0.09...0, -0.16 ... -0.08, -2.27, 0.001),
            ("late wall extension", 1.13...1.30, 0.31...0.47, -2, 0.005)
        ]
        var failures: [String] = []
        for region in regions {
            let stepX = (region.x.upperBound - region.x.lowerBound) / 20
            let stepY = (region.y.upperBound - region.y.lowerBound) / 12
            var probes: [SIMD2<Float>] = []
            for y in 0..<12 {
                for x in 0..<20 {
                    probes.append(SIMD2(region.x.lowerBound + (Float(x) + 0.37) * stepX,
                                        region.y.lowerBound + (Float(y) + 0.23) * stepY))
                }
            }
            let rawHits = probes.map { surfaceDepths(at: $0, faces: raw) }
            let resolvedHits = probes.map { surfaceDepths(at: $0, faces: resolved) }
            let sourceCoverage = rawHits.filter { !$0.isEmpty }.count
            let coverage = resolvedHits.filter { !$0.isEmpty }.count
            let overlapping = resolvedHits.filter { hits in
                guard let first = hits.min(), let last = hits.max() else { return false }
                return last - first > 0.001
            }.count
            let misplaced = resolvedHits.filter { hits in
                guard let z = region.z else { return !hits.isEmpty }
                return hits.contains { abs($0 - z) > region.tolerance }
            }.count
            print("Multiview \(region.name): measured \(sourceCoverage)/\(probes.count), exported \(coverage), overlapping \(overlapping), displaced \(misplaced)")
            if region.z == nil {
                if sourceCoverage != 0 || coverage != 0 {
                    failures.append("The unmeasured opening was covered")
                }
            } else {
                if sourceCoverage != probes.count || coverage != sourceCoverage {
                    failures.append("Measured coverage changed in the \(region.name)")
                }
                if overlapping != 0 {
                    failures.append("Distinct surfaces remain in the \(region.name)")
                }
                if misplaced != 0 {
                    failures.append("Metric depth changed in the \(region.name)")
                }
            }
        }
        if !failures.isEmpty {
            throw NSError(domain: failures.joined(separator: ". "), code: 1)
        }
    }

    private static func surfaceDepths(at probe: SIMD2<Float>, faces: [[SIMD3<Float>]]) -> [Float] {
        faces.compactMap { vertices in
            let a = vertices[0], b = vertices[1], c = vertices[2]
            let u = b - a, v = c - a
            let denominator = u.x * v.y - u.y * v.x
            guard abs(denominator) > 0.00000001 else { return nil }
            let dx = probe.x - a.x, dy = probe.y - a.y
            let lambda = (dx * v.y - dy * v.x) / denominator
            let mu = (u.x * dy - u.y * dx) / denominator
            guard lambda >= 0, mu >= 0, lambda + mu <= 1 else { return nil }
            return a.z + lambda * u.z + mu * v.z
        }
    }

    private static func verifyThinTwoSidedWall(in root: URL) throws {
        let source = root.appendingPathComponent("thin-two-sided-wall.beamscan")
        let width = 32
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        // The two cameras can see opposite sides of a 9 mm panel.
        for (index, pose) in [
            [Float(1),0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1],
            [-1,0,0,0, 0,1,0,0, 0,0,-1,0, 0,0,-4.009,1]
        ].enumerated() {
            let timestamp = Double(index + 1)
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp, cameraToWorld: pose,
                intrinsics: [32,0,0, 0,32,0, 16,16,1], colorWidth: width, colorHeight: width,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
                depthWidth: width, depthHeight: width, hasConfidence: true)
            var pixels = Data(repeating: 180, count: width * width)
            pixels.append(Data(repeating: 128, count: width * width / 2))
            var bits = Float(2).bitPattern.littleEndian
            let depthBytes = withUnsafeBytes(of: &bits) { Data($0) }
            for _ in 0..<(width * width) { pixels.append(depthBytes) }
            pixels.append(Data(repeating: 2, count: width * width))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
            precondition(store.offer(at: timestamp) { frame })
        }
        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 10) == .success)
        _ = try result!.get()

        let resolved = try readFaces(from: source, in: root, planarOverlap: true)
        let front = resolved.filter { simd_cross($0[1] - $0[0], $0[2] - $0[0]).z > 0 }
        let back = resolved.filter { simd_cross($0[1] - $0[0], $0[2] - $0[0]).z < 0 }
        for point: SIMD2<Float> in [SIMD2(0.036, -0.043), SIMD2(-0.176, 0.245), SIMD2(0.238, 0.186)] {
            let frontHits = surfaceDepths(at: point, faces: front)
            let backHits = surfaceDepths(at: point, faces: back)
            precondition(!frontHits.isEmpty && frontHits.allSatisfy { abs($0 + 2) < 0.0005 })
            precondition(!backHits.isEmpty && backHits.allSatisfy { abs($0 + 2.009) < 0.0005 })
        }
        print("An observed 9 mm panel retained both surfaces and their orientation.")
    }
}
