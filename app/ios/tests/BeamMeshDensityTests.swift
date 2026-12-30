// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

/// The same calibrated ROI in two buffer widths exercises the exporter's regular
/// step-one and step-two grids without overriding production sampling parameters.
/// The two-frame case is a diagnostic of the seam, not a production LOD switch.
@main
enum BeamMeshDensityTests {
    private struct Region {
        let width: Int
        let columns: ClosedRange<Int>
    }
    private struct Mesh {
        var vertices: [SIMD3<Float>] = []
        var triangles: [[Int]] = []
        var duplicates = 0
        var archiveBytes = 0
        var seconds = 0.0
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fine = try record([Region(width: 192, columns: 20...172)], named: "fine", in: root)
        let coarse = try record([Region(width: 194, columns: 20...172)], named: "coarse", in: root)
        let fineLeft = try record([Region(width: 192, columns: 20...96), Region(width: 194, columns: 96...172)],
                                  named: "fineLeft", in: root)
        let fineRight = try record([Region(width: 194, columns: 20...96), Region(width: 192, columns: 96...172)],
                                   named: "fineRight", in: root)
        let scans = [fine, coarse, fineLeft, fineRight]
        let sourceBytes = try scans.map(snapshot)
        try verifyCancellation(fine, in: root)
        for planar in [false, true] {
            for source in scans {
                let mesh = try export(source, planar: planar)
                let label = source.deletingPathExtension().lastPathComponent
                let findings = verifyMixedResolutionSeam(mesh, uniform: source == fine || source == coarse,
                                                         fineAtProtrusion: source == fine || source == fineRight)
                print("G04 \(label) planar=\(planar) triangles=\(mesh.triangles.count) zipBytes=\(mesh.archiveBytes) " +
                      "exportSeconds=\(mesh.seconds) duplicates=\(mesh.duplicates) \(findings)")
                fflush(stdout)
            }
        }
        let after = try scans.map(snapshot)
        precondition(after == sourceBytes)
        print("E07 OBJ cancellation, retry, ZIP, geometry, materials and JPEG textures passed")
    }

    private static func snapshot(_ scan: URL) throws -> [String: Data] {
        let paths = try FileManager.default.contentsOfDirectory(at: scan, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: paths.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    private static func verifyCancellation(_ scan: URL, in root: URL) throws {
        let target = root.appendingPathComponent("existing.zip")
        let original = Data("previous shared model".utf8)
        try original.write(to: target)
        let files = FileManager.default
        let before = try files.contentsOfDirectory(atPath: root.path).sorted()
        let stages: [BeamNativeOBJExporter.Progress] = [.measuringPlanes, .writingSurface, .packaging]
        for stop in stages {
            var active = false, polls = 0
            do {
                try BeamNativeOBJExporter.writePackage(from: scan, to: target, refinePhotoEdges: false,
                                                       alignCameraPoses: false, progress: { active = $0 == stop },
                                                       isCancelled: {
                    guard active else { return false }
                    polls += 1
                    // Interrupt the ZIP stream after it has started writing.
                    return polls >= (stop == .packaging ? 3 : 1)
                })
                preconditionFailure("A cancelled OBJ export was published")
            } catch is CancellationError {}
            let after = try files.contentsOfDirectory(atPath: root.path).sorted()
            let destination = try Data(contentsOf: target)
            precondition(polls > 0 && after == before && destination == original)
        }

        // Damage a completed central directory before publication. The previous
        // result must survive, and a retry must replace it at the very same URL.
        var packaging = false, damaged = false
        do {
            try BeamNativeOBJExporter.writePackage(from: scan, to: target, refinePhotoEdges: false,
                                                   alignCameraPoses: false, progress: { packaging = $0 == .packaging },
                                                   isCancelled: {
                if packaging && !damaged {
                    let folders = try! files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    for folder in folders where !before.contains(folder.lastPathComponent) {
                        let zip = folder.appendingPathComponent("model.zip")
                        guard var data = try? Data(contentsOf: zip), data.count > 22,
                              data.suffix(22).starts(with: [0x50, 0x4b, 0x05, 0x06]),
                              let central = data.range(of: Data([0x50, 0x4b, 0x01, 0x02])) else { continue }
                        data[central.lowerBound + 16] ^= 1
                        try! data.write(to: zip, options: .atomic)
                        damaged = true
                    }
                }
                return false
            })
            preconditionFailure("A corrupt OBJ ZIP was published")
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {}
        let after = try files.contentsOfDirectory(atPath: root.path).sorted()
        let preserved = try Data(contentsOf: target)
        precondition(damaged && after == before && preserved == original)
        try BeamNativeOBJExporter.writePackage(from: scan, to: target, refinePhotoEdges: false,
                                               alignCameraPoses: false, isCancelled: { false })
        let replaced = try Data(contentsOf: target)
        precondition(replaced.starts(with: [0x50, 0x4b, 0x03, 0x04]))
    }

    private static func record(_ regions: [Region], named name: String, in root: URL) throws -> URL {
        let source = root.appendingPathComponent(name).appendingPathExtension("beamscan")
        let store = try BeamScanStore(url: source, framesPerBlock: 1)
        let height = 128
        for (i, region) in regions.enumerated() {
            let timestamp = Double(i + 1), width = region.width
            let metadata = BeamScanStore.Metadata(
                timestamp: timestamp, cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
                intrinsics: [192, 0, 0, 0, 192, 0, 96.5, 64.5, 1], colorWidth: width, colorHeight: height,
                colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, yCbCrMatrix: nil,
                colorPrimaries: nil, transferFunction: nil, depthWidth: width, depthHeight: height, hasConfidence: true)
            var bytes = Data(repeating: 128, count: width * height * 3 / 2)
            var samples = [Float](repeating: 0, count: width * height)
            for y in 20...106 {
                for x in region.columns {
                    let depth: Float
                    switch (x, y) {
                    case (48...67, 38...67): depth = 3 // measured wall behind the opening
                    case (108...128, 34...89): depth = 1.991 // 9 mm step
                    case (143...145, 28...90): depth = 1.5 // narrow protrusion
                    default: depth = 2
                    }
                    samples[y * width + x] = depth
                }
            }
            samples.withUnsafeBytes { bytes.append(contentsOf: $0) }
            bytes.append(Data(repeating: 2, count: width * height))
            let frame = try BeamScanStore.Frame(metadata: metadata, packedPixels: bytes)
            precondition(store.offer(at: timestamp) { frame })
        }
        let done = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success)
        let summary = try result!.get()
        precondition(summary.frameCount == regions.count)
        return source
    }

    private static func export(_ source: URL, planar: Bool) throws -> Mesh {
        let name = source.deletingPathExtension().lastPathComponent + "-\(planar)"
        let folder = source.deletingLastPathComponent().appendingPathComponent(name)
        let zip = folder.appendingPathExtension("zip")
        let start = ProcessInfo.processInfo.systemUptime
        try BeamNativeOBJExporter.writePackage(from: source, to: zip, planarOverlap: planar, refinePhotoEdges: false,
                                               alignCameraPoses: false, isCancelled: { false })
        var mesh = Mesh()
        mesh.seconds = ProcessInfo.processInfo.systemUptime - start
        mesh.archiveBytes = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-qq", zip.path, "-d", folder.path]
        try unzip.run()
        unzip.waitUntilExit()
        precondition(unzip.terminationStatus == 0)
        let obj = try String(contentsOf: folder.appendingPathComponent("mesh.obj"), encoding: .utf8)
        precondition(obj.hasPrefix("# Beam RGB-D surface, meters, Y up\n"))
        let materials = try readMaterials(in: folder, source: source)
        var hasLibrary = false, current: String?
        var used = Set<String>()
        var unique = Set<Set<SIMD3<Float>>>()
        var texcoords = 0
        for line in obj.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "mtllib":
                precondition(!hasLibrary && words == ["mtllib", "mesh.mtl"])
                hasLibrary = true
            case "usemtl":
                precondition(hasLibrary && words.count == 2 && materials.contains(String(words[1])))
                current = String(words[1])
            case "v":
                precondition(words.count == 4)
                let p = SIMD3(Float(words[1])!, Float(words[2])!, Float(words[3])!)
                precondition(p.x.isFinite && p.y.isFinite && (1.499...3.001).contains(-p.z))
                mesh.vertices.append(p)
            case "vt":
                precondition(words.count == 3 && words.dropFirst().allSatisfy { (0...1).contains(Float($0)!) })
                texcoords += 1
            case "f":
                used.insert(current!)
                let indices = words.dropFirst().map { vertex -> Int in
                    let values = vertex.split(separator: "/", omittingEmptySubsequences: false).map { Int($0)! }
                    precondition(values.count == 2 && mesh.vertices.indices.contains(values[0] - 1))
                    precondition(values[1] > 0 && values[1] <= texcoords)
                    return values[0] - 1
                }
                precondition(indices.count == 3)
                let points = Set(indices.map { mesh.vertices[$0] })
                precondition(points.count == 3)
                if !unique.insert(points).inserted { mesh.duplicates += 1 }
                mesh.triangles.append(indices)
            default: break
            }
        }
        precondition(!mesh.triangles.isEmpty && used == materials)
        // Synthetic camera has 192 px focal length, a 2 m wall, and a 3 m backing through the opening.
        let x = mesh.vertices.map(\.x), y = mesh.vertices.map(\.y)
        precondition(abs(x.min()! + 152.0 / 192) < 0.003 && abs(x.max()! - 152.0 / 192) < 0.003)
        precondition(abs(y.min()! + 84.0 / 192) < 0.003 && abs(y.max()! - 88.0 / 192) < 0.003)
        return mesh
    }

    private static func readMaterials(in folder: URL, source: URL) throws -> Set<String> {
        let reader = try BeamScanStore.Reader(url: source)
        let mtl = try String(contentsOf: folder.appendingPathComponent("mesh.mtl"), encoding: .utf8)
        var current: String?
        var materials = Set<String>(), textures = Set<String>()
        for line in mtl.split(separator: "\n") {
            let words = line.split(separator: " ")
            switch words.first {
            case "newmtl":
                precondition(current == nil && words.count == 2)
                current = String(words[1])
                precondition(materials.insert(current!).inserted)
            case "map_Kd":
                guard let material = current, material.hasPrefix("frame-"),
                      let frame = Int(material.dropFirst("frame-".count)),
                      (0..<reader.summary.frameCount).contains(frame),
                      words.count == 2, words[1] == material + ".jpg" else {
                    preconditionFailure("Bad MTL texture reference")
                }
                let path = String(words[1])
                precondition(textures.insert(path).inserted)
                let metadata = try reader.readPhotoFrame(at: frame).metadata
                let image = CGImageSourceCreateWithURL(folder.appendingPathComponent(path) as CFURL, nil)!
                precondition(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
                let jpeg = CGImageSourceCreateImageAtIndex(image, 0, nil)!
                precondition(jpeg.width == metadata.colorWidth && jpeg.height == metadata.colorHeight)
                var pixel = [UInt8](repeating: 0, count: 4)
                pixel.withUnsafeMutableBytes { bytes in
                    let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    context.draw(jpeg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                precondition(pixel.prefix(3).allSatisfy { (118...138).contains($0) } && pixel[3] == 255)
                current = nil
            default: break
            }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(current == nil && !materials.isEmpty && textures == Set(names.filter { $0.hasSuffix(".jpg") }))
        return materials
    }

    private static func verifyMixedResolutionSeam(_ mesh: Mesh, uniform: Bool, fineAtProtrusion: Bool) -> String {
        // Intersect test rays in the source pixel coordinate system. Each ray
        // must have exactly one surface at its expected depth away from edges.
        let pixels = mesh.vertices.map { p in SIMD2(p.x, -p.y) * (-192 / p.z) + SIMD2(96, 64) }
        var seam = [Int](repeating: 0, count: 2 * 86)
        var left = Set<Int>(), right = Set<Int>()
        var bridges = 0, nearFaces = 0
        var wall: [Float] = [], step: [Float] = [], opening: [Float] = []
        for face in mesh.triangles {
            let p = face.map { pixels[$0] }
            let depths = face.map { -mesh.vertices[$0].z }
            let minX = p.map(\.x).min()!, maxX = p.map(\.x).max()!
            let minY = p.map(\.y).min()!, maxY = p.map(\.y).max()!
            if depths.max()! - depths.min()! > 0.05 { bridges += 1 }
            if depths.allSatisfy({ abs($0 - 1.5) < 0.001 }) { nearFaces += 1 }
            func hit(_ point: SIMD2<Float>) -> Float? {
                guard (minX...maxX).contains(point.x), (minY...maxY).contains(point.y) else { return nil }
                let a = p[1] - p[0], b = p[2] - p[0], v = point - p[0]
                let det = a.x * b.y - a.y * b.x
                precondition(abs(det) > 1e-8)
                let u = (v.x * b.y - v.y * b.x) / det, w = (a.x * v.y - a.y * v.x) / det
                guard u >= 0, w >= 0, u + w <= 1 else { return nil }
                return 1 / ((1 - u - w) / depths[0] + u / depths[1] + w / depths[2])
            }
            if let z = hit([80.31, 65.29]) { wall.append(z) }
            if let z = hit([117.31, 65.29]) { step.append(z) }
            if let z = hit([57.31, 55.29]) { opening.append(z) }
            if minX < 96.01 && maxX > 95.99 {
                for point in p where abs(point.x - 96) < 0.001 {
                    let key = Int((point.y * 100).rounded())
                    if minX < 95.99 { left.insert(key) }
                    if maxX > 96.01 { right.insert(key) }
                }
                for i in seam.indices {
                    let x: Float = i.isMultiple(of: 2) ? 95.999 : 96.001
                    if hit([x, Float(i / 2) + 20.31]) != nil { seam[i] += 1 }
                }
            }
        }
        precondition(!wall.isEmpty && !step.isEmpty && !opening.isEmpty)
        let delta = (wall[0] - step[0]) * 1000
        let mismatches = left.symmetricDifference(right).count
        let gaps = seam.filter { $0 == 0 }.count, overlaps = seam.filter { $0 > 1 }.count
        let blocked = opening.filter { abs($0 - 3) > 0.001 }.count
        let accepted = gaps + overlaps + blocked + mismatches + bridges + mesh.duplicates == 0 && abs(delta - 9) < 0.5
        if uniform { precondition(accepted, "Regression in the regular grid reference") }
        if fineAtProtrusion { precondition(nearFaces > 0, "The fine grid lost the narrow feature") }
        return "gaps=\(gaps) overlaps=\(overlaps) unmatchedVertices=\(mismatches) layerBridges=\(bridges) " +
               "coveredOpenings=\(blocked) stepMM=\(delta) thinFaces=\(nearFaces) topologyPass=\(accepted)"
    }
}
