// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

@main
enum BeamNativeModelMemoryTests {
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("Model read regression: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw failure("Metal device unavailable") }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }

        let geometry = root.appendingPathComponent("mesh.obj")
        let material = root.appendingPathComponent("mesh.mtl")
        let texture = root.appendingPathComponent("texture.jpg")
        let archive = root.appendingPathComponent("model.zip")

        try writeGeometry(to: geometry)
        try Data("newmtl scan\nmap_Kd texture.jpg\n".utf8).write(to: material)
        try writeTexture(to: texture)
        try autoreleasepool {
            try BeamZIP.write([geometry, material, texture], to: archive, isCancelled: { false })
        }

        let before = peakFootprint()
        let model = try autoreleasepool {
            try BeamNativeModel.read(archive, device: device, availableBytes: 256 * 1024 * 1024, isCancelled: { false })
        }
        let additionalPeak = peakFootprint() - before
        print("Model read peak increase: \(additionalPeak) bytes")
        guard additionalPeak < 96 * 1024 * 1024 else { throw failure("OBJ reads retained more than 96 MiB") }
        guard model.fullTriangleCount == 1, model.displayedTriangleCount == 1,
              model.center == SIMD3(0.5, 0.5, 0),
              model.scene.surfaces.count == 1, let surface = model.scene.surfaces.first,
              surface.vertexCount == 3, let uploaded = surface.texture, uploaded.width == 4, uploaded.height == 4 else {
            throw failure("Model reader lost geometry or texture")
        }
        let vertices = surface.vertices.contents().bindMemory(to: BeamTexturedVertex.self, capacity: 3)
        let positions = (0..<3).map { vertices[$0].position }
        guard positions == [SIMD4(0, 0, 0, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1)] else {
            throw failure("Model reader changed triangle coordinates")
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes {
            uploaded.getBytes($0.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(2, 2, 1, 1), mipmapLevel: 0)
        }
        let rgb: [UInt8]
        switch uploaded.pixelFormat {
        case .rgba8Unorm: rgb = [pixel[0], pixel[1], pixel[2]]
        case .bgra8Unorm: rgb = [pixel[2], pixel[1], pixel[0]]
        default: throw failure("Unexpected texture pixel format")
        }
        let reference = [128, 51, 230]
        guard zip(rgb, reference).allSatisfy({ abs(Int($0.0) - $0.1) <= 6 }), pixel[3] == 255 else {
            throw failure("Metal received RGB \(rgb) and alpha \(pixel[3]), expected \(reference) and opaque alpha")
        }
        print("Final triangle without a newline and its original JPEG color reached Metal")
        guard surface.vertexLayout == .textured, surface.vertices.length == 72,
              (0..<3).map({ vertices[$0].uv }) == [SIMD2(0, 1), SIMD2(1, 1), SIMD2(0, 0)] else {
            throw failure("The compact vertex buffer changed UV coordinates or copied unused attributes")
        }
        try verifyTextureCache(root: root, device: device)
        try verifyOBJTextVariants(root: root, material: material, texture: texture, device: device)
        try verifyDenseModelAtLowHeadroom(root: root, material: material, texture: texture, device: device)
    }

    private static func verifyTextureCache(root: URL, device: MTLDevice) throws {
        let source = root.appendingPathComponent("preview-fixture")
        let cache = root.appendingPathComponent("thumbnail-cache")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let obj = source.appendingPathComponent("mesh.obj")
        let mtl = source.appendingPathComponent("mesh.mtl")
        let jpeg = source.appendingPathComponent("texture.jpg")
        let archive = source.appendingPathComponent("preview.zip")
        let geometry = "v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nusemtl scan\nf 1/1 2/2 3/3\n"
        try Data(geometry.utf8).write(to: obj)
        try Data("newmtl scan\nmap_Kd texture.jpg\n".utf8).write(to: mtl)
        try writeTexture(to: jpeg)
        try BeamZIP.write([obj, mtl, jpeg], to: archive, isCancelled: { false })

        func loadedPixels(useCache: Bool) throws -> Data {
            let model = try BeamNativeModel.read(archive, device: device, availableBytes: 32 * 1024 * 1024,
                                                textureCacheDirectory: useCache ? cache : nil, isCancelled: { false })
            guard model.displayedTriangleCount == 1, let surface = model.scene.surfaces.first,
                  let texture = surface.texture, texture.width == 4, texture.height == 4 else {
                throw failure("Model preview lost its material or triangle")
            }
            var data = Data(count: 4 * 4 * 4)
            data.withUnsafeMutableBytes { bytes in
                texture.getBytes(bytes.baseAddress!, bytesPerRow: 16,
                                 from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
            }
            return data
        }

        func cacheFiles() throws -> [URL] {
            guard let entries = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: nil) else {
                throw failure("Opening a model did not persist its prepared texture")
            }
            let files = entries.compactMap { $0 as? URL }.filter { $0.pathExtension == "rgba" }
            guard files.count == 1 else { throw failure("Expected one persisted texture") }
            return files
        }

        let baseline = try loadedPixels(useCache: false)
        let initial = try loadedPixels(useCache: true)
        guard initial == baseline else { throw failure("Preparing a cached texture changed its pixels") }
        let file = try cacheFiles()[0]
        let intact = try Data(contentsOf: file)
        let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let repeatPixels = try loadedPixels(useCache: true)
        let repeatedDate = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard repeatPixels == baseline, repeatedDate == modified else {
            throw failure("Reopening changed the thumbnail or regenerated the cached file")
        }

        var damaged = intact
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file, options: .atomic)
        let recovered = try loadedPixels(useCache: true)
        let recoveredFile = try Data(contentsOf: file)
        guard recovered == baseline, recoveredFile == intact else {
            throw failure("A damaged cached texture failed to fall back to the original JPEG")
        }

        try writeTexture(to: jpeg, red: 0.9)
        let replacement = source.appendingPathComponent("replacement.zip")
        try BeamZIP.write([obj, mtl, jpeg], to: replacement, isCancelled: { false })
        _ = try FileManager.default.replaceItemAt(archive, withItemAt: replacement)
        let changedPixels = try loadedPixels(useCache: true)
        let changedBaseline = try loadedPixels(useCache: false)
        guard changedPixels != baseline, changedPixels == changedBaseline else {
            throw failure("The replaced ZIP reused a previous model's colors")
        }
        print("Model texture cache preserves exact RGBA and handles corruption and replacement")
    }

    private static func verifyDenseModelAtLowHeadroom(root: URL, material: URL, texture: URL, device: MTLDevice) throws {
        let geometry = root.appendingPathComponent("mesh.obj")
        let archive = root.appendingPathComponent("dense-model.zip")
        let header = "v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nusemtl scan\n"
        let triangles = 40_000
        let budget = 4 * 1024 * 1024
        try Data((header + String(repeating: "f 1/1 2/2 3/3\n", count: triangles)).utf8).write(to: geometry)
        try BeamZIP.write([geometry, material, texture], to: archive, isCancelled: { false })
        let model = try BeamNativeModel.read(archive, device: device, availableBytes: budget * 5, isCancelled: { false })
        let bytes = model.scene.surfaces.reduce(0) { $0 + $1.vertices.length + ($1.triangles?.length ?? 0) }
        guard model.fullTriangleCount == triangles, model.displayedTriangleCount == triangles,
              bytes <= budget,
              model.scene.surfaces.allSatisfy({ $0.vertexLayout == .textured && $0.vertexCount == 3 }) else {
            throw failure("Refined surfaces were lost or exceeded the same geometry budget")
        }
        print("Compact geometry kept all \(triangles) triangles with \(bytes) bytes at a 4 MiB vertex budget")
    }

    private static func verifyOBJTextVariants(root: URL, material: URL, texture: URL, device: MTLDevice) throws {
        let baseline = "v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nvn 0 0 1\nusemtl scan\nf -3/-3/-1 -2/-2/1 -1/-1/1"
        let ascii = baseline.replacingOccurrences(of: " ", with: "\t ").replacingOccurrences(of: "usemtl", with: " \t\nusemtl")
        let unicode = "# Тест\r\n" + baseline.replacingOccurrences(of: "\n", with: "\r\n")
            .replacingOccurrences(of: " ", with: "\u{2003}")
        let geometry = root.appendingPathComponent("mesh.obj")
        let archive = root.appendingPathComponent("variants.zip")

        func read(_ bytes: Data) throws -> BeamNativeModel.ViewModel {
            try bytes.write(to: geometry)
            try BeamZIP.write([geometry, material, texture], to: archive, isCancelled: { false })
            return try BeamNativeModel.read(archive, device: device, availableBytes: 256 * 1024 * 1024,
                                            isCancelled: { false })
        }
        let expected = [SIMD4<Float>(0, 0, 0, 1), SIMD4<Float>(1, 0, 0, 1), SIMD4<Float>(0, 1, 0, 1)]
        for text in [ascii, unicode] {
            let model = try read(Data(text.utf8))
            guard model.fullTriangleCount == 1, model.displayedTriangleCount == 1,
                  let surface = model.scene.surfaces.first, surface.vertexCount == 3 else {
                throw failure("OBJ text variant lost the triangle")
            }
            let vertices = surface.vertices.contents().bindMemory(to: BeamTexturedVertex.self, capacity: 3)
            guard (0..<3).map({ vertices[$0].position }) == expected else {
                throw failure("OBJ text variant changed triangle coordinates")
            }
        }

        let missingNormal = Data(baseline.replacingOccurrences(of: "-1/-1/1", with: "-1/-1/2").utf8)
        do {
            _ = try read(missingNormal)
            throw failure("Model reader accepted a normal index outside the OBJ")
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {}

        var malformed = Data(baseline.utf8)
        malformed.append(0xff)
        do {
            _ = try read(malformed)
            throw failure("Model reader accepted invalid UTF-8")
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            print("OBJ tabs, Unicode separators, CRLF, negative indices and invalid UTF-8 verified")
        }
    }

    private static func writeGeometry(to geometry: URL) throws {
        let header = "mtllib mesh.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nusemtl scan\n"
        try Data(header.utf8).write(to: geometry)
        let handle = try FileHandle(forWritingTo: geometry)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // Short comments cross read boundaries and force both reader passes to
        // traverse ~128 MiB, without adding any geometry to the Metal scene.
        let comment = "#" + String(repeating: "x", count: 997) + "\n"
        let block = Data(String(repeating: comment, count: 1_024).utf8)
        for _ in 0..<132 {
            try handle.write(contentsOf: block)
        }
        try handle.write(contentsOf: Data("f 1/1 2/2 3/3".utf8))
        try handle.close()
    }

    private static func writeTexture(to texture: URL, red: CGFloat = 0.5) throws {
        guard let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let destination = CGImageDestinationCreateWithURL(texture as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw failure("Could not allocate JPEG fixture")
        }
        context.setFillColor(red: red, green: 0.2, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        guard let image = context.makeImage() else { throw failure("Could not draw JPEG fixture") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw failure("Could not finish JPEG fixture") }
    }

    private static func peakFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS && info.ledger_phys_footprint_peak > 0)
        return UInt64(info.ledger_phys_footprint_peak)
    }

    private static func failure(_ description: String) -> NSError {
        NSError(domain: "BeamNativeModelMemoryTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: description])
    }
}
