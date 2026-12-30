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

import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Metal
import simd

/// A model is derived from a committed scan. Its cache lives with the scan and
/// is replaced only after a complete OBJ archive has been published.
enum BeamNativeModel {
    private static let unregisteredVersion = "beam-native-model-v17"
    private static let version = "beam-native-model-v19"
    private static let previewVersions = (BeamPoseRefinement.isAvailable ? ["beam-native-model-v18", unregisteredVersion] : [])
        + ["beam-native-model-v16", "beam-native-model-v15", "beam-native-model-v14", "beam-native-model-v13",
           "beam-native-model-v12", "beam-native-model-v11",
           "beam-native-model-v10", "beam-native-model-v9", "beam-native-model-v8", "beam-native-model-v7", "beam-native-model-v6", "beam-native-model-v5", "beam-native-model-v4"]

    struct Preview {
        let archive: URL
        let requiresUpgrade: Bool
    }

    /// The automatic model follows its registration inputs and algorithm.
    /// Explicit trajectories require exact agreement, even for original poses.
    private static func version(for reader: BeamScanStore.Reader, trajectory: BeamScanTrajectory?,
                                while shouldContinue: () -> Bool = { true }) throws -> String {
        if let trajectory {
            try trajectory.validate(reader: reader, while: shouldContinue)
            let input = trajectory.mode == .refined ? trajectory.inputKey
                : try BeamScanTrajectory.inputKey(reader: reader, while: shouldContinue)
            return "\(version)/\(trajectory.identifier)/\(input)"
        }
        guard BeamPoseRefinement.isAvailable else { return unregisteredVersion }
        return "\(version)/auto/\(try BeamScanTrajectory.inputKey(reader: reader, while: shouldContinue))"
    }

    private static func cachedURL(for reader: BeamScanStore.Reader, filter: BeamDepthFilter, version: String) -> URL {
        var digest = SHA256()
        digest.update(data: Data("\(version)/\(filter.minimum)/\(filter.maximum)/\(filter.confidence)".utf8))
        digest.update(data: reader.committedIndexBytes)
        if let selection = reader.selectionKey { digest.update(data: Data(selection.utf8)) }
        let key = digest.finalize().map { String(format: "%02x", $0) }.joined()
        return reader.url.appendingPathComponent(".models", isDirectory: true).appendingPathComponent(key + ".zip")
    }

    static func geometryKey(for scan: URL) throws -> BeamPipeGeometryKey {
        if let fingerprint = try? BeamScanStore.Reader(url: scan).coordinateFingerprint {
            return BeamPipeGeometryKey(variant: .originalScan, fingerprint: fingerprint)
        }
        let index = try Data(contentsOf: scan.appendingPathComponent("index.json"), options: .mappedIfSafe)
        let fingerprint = SHA256.hash(data: index).map { String(format: "%02x", $0) }.joined()
        return BeamPipeGeometryKey(variant: .originalScan, fingerprint: fingerprint)
    }

    static func cached(for scan: URL, filter: BeamDepthFilter, trajectory: BeamScanTrajectory? = nil) -> URL? {
        guard let reader = try? BeamScanStore.Reader(url: scan),
              let version = try? version(for: reader, trajectory: trajectory) else { return nil }
        return cached(for: reader, filter: filter, version: version)
    }

    static func preview(for scan: URL, filter: BeamDepthFilter, trajectory: BeamScanTrajectory? = nil,
                        excluding rejected: Set<URL> = []) -> Preview? {
        guard let reader = try? BeamScanStore.Reader(url: scan) else { return nil }
        return preview(for: reader, filter: filter, trajectory: trajectory, excluding: rejected)
    }

    static func preview(for reader: BeamScanStore.Reader, filter: BeamDepthFilter, trajectory: BeamScanTrajectory? = nil,
                        excluding rejected: Set<URL> = []) -> Preview? {
        if let current = try? version(for: reader, trajectory: trajectory),
           let archive = cached(for: reader, filter: filter, version: current), !rejected.contains(archive) {
            return Preview(archive: archive, requiresUpgrade: false)
        }
        guard trajectory == nil else { return nil }
        for previewVersion in previewVersions {
            guard let archive = cached(for: reader, filter: filter, version: previewVersion),
                  !rejected.contains(archive) else { continue }
            return Preview(archive: archive, requiresUpgrade: true)
        }
        return nil
    }

    private static func cached(for reader: BeamScanStore.Reader, filter: BeamDepthFilter, version: String) -> URL? {
        let artifact = cachedURL(for: reader, filter: filter, version: version)
        return isReadableModel(artifact) ? artifact : nil
    }

    private static func isReadableModel(_ artifact: URL) -> Bool {
        guard let values = try? artifact.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, values.fileSize ?? 0 > 0 else { return false }
        return true
    }

    static func prepare(for scan: URL, filter: BeamDepthFilter, trajectory: BeamScanTrajectory? = nil,
                        replacing invalidArchive: URL? = nil,
                        progress: (BeamNativeOBJExporter.Progress) -> Void,
                        isCancelled: () -> Bool) throws -> URL {
        if isCancelled() { throw CancellationError() }
        let reader = try BeamScanStore.Reader(url: scan)
        let revision = try version(for: reader, trajectory: trajectory, while: { !isCancelled() })
        let artifact = cachedURL(for: reader, filter: filter, version: revision)
        if artifact != invalidArchive, isReadableModel(artifact) { return artifact }
        var directory = artifact.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        // Keep every existing archive readable until the new one can be published atomically.
        let destination = directory.appendingPathComponent(UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: destination) }
        try BeamNativeOBJExporter.writePackage(reading: reader, to: destination, filter: filter,
                                               trajectory: trajectory, progress: progress, isCancelled: isCancelled)
        guard try version(for: reader, trajectory: trajectory, while: { !isCancelled() }) == revision else {
            throw BeamScanTrajectory.Failure.staleInput
        }
        if isCancelled() { throw CancellationError() }
        guard rename(destination.path, artifact.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return artifact
    }

    static func shareableCopy(of archive: URL, named name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let destination = directory.appendingPathComponent(name).appendingPathExtension("zip")
        do {
            try FileManager.default.linkItem(at: archive, to: destination)
        } catch {
            try FileManager.default.copyItem(at: archive, to: destination)
        }
        return destination
    }

    struct ViewModel {
        let scene: BeamMetalScene
        let center: SIMD3<Float>
        let extent: SIMD3<Float>
        let distance: Float
        let fullTriangleCount: Int
        let displayedTriangleCount: Int
        let contours: BeamSavedContours?
    }

    enum ReadError: LocalizedError {
        case geometryBudgetExceeded

        var errorDescription: String? {
            switch self {
            case .geometryBudgetExceeded:
                return "Not enough memory to open the complete measured model."
            }
        }
    }

    static func read(_ archive: URL, device: MTLDevice, availableBytes: Int,
                     textureCacheDirectory: URL? = nil, isCancelled: () -> Bool) throws -> ViewModel {
        let archiveIdentity = textureCacheDirectory.flatMap { _ in TextureCache.archiveIdentity(archive) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BeamModel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try BeamZIP.unpackModel(archive, into: directory, isCancelled: isCancelled)
        let obj = directory.appendingPathComponent("mesh.obj")
        let materials = try readMaterials(directory.appendingPathComponent("mesh.mtl"))
        let textureBudget = min(128 * 1024 * 1024, max(4 * 1024 * 1024, availableBytes / 8))
        let edge = min(2048, max(32, Int(sqrt(Double(textureBudget / max(1, materials.count) / 4)))))
        var textureCache: TextureCache?
        if let textureCacheDirectory, let archiveIdentity,
           TextureCache.archiveIdentity(archive) == archiveIdentity {
            textureCache = try? TextureCache(root: textureCacheDirectory, archiveIdentity: archiveIdentity, edge: edge)
        }
        let tables = try makeTables(from: obj, in: directory, isCancelled: isCancelled)
        let geometryBudget = min(256 * 1024 * 1024, max(4 * 1024 * 1024, availableBytes / 5))
        var surfaces: [BeamMetalSurface] = []
        var textures: [String: MTLTexture] = [:]
        var material: String?
        var vertices: [BeamTexturedVertex] = []
        var triangleIndices: [UInt32] = []
        var localIndices: [Tables.VertexReference: UInt32] = [:]
        let maximumBatchVertices = 48_000
        let maximumBatchIndices = 144_000
        var geometryBytes = 0
        var shown = 0
        #if DEBUG || BEAM_DIAGNOSTICS
        var cacheHits = 0
        #endif

        func flush() throws {
            guard !triangleIndices.isEmpty else { return }
            if isCancelled() { throw CancellationError() }
            guard let material, let imageName = materials[material] else { throw CocoaError(.fileReadCorruptFile) }
            let batchBytes = vertices.count * MemoryLayout<BeamTexturedVertex>.stride
                + triangleIndices.count * MemoryLayout<UInt32>.stride
            guard batchBytes <= geometryBudget - geometryBytes else { throw ReadError.geometryBudgetExceeded }
            let texture: MTLTexture
            if let cached = textures[imageName] {
                texture = cached
            } else {
                texture = try autoreleasepool {
                    if let cached = textureCache?.read(imageName) {
                        #if DEBUG || BEAM_DIAGNOSTICS
                        cacheHits += 1
                        #endif
                        return try cached.bytes.withUnsafeBytes { bytes in
                            try uploadTexture(width: cached.width, height: cached.height, bytes: bytes.baseAddress!,
                                              rowBytes: cached.width * 4, device: device)
                        }
                    }
                    let url = directory.appendingPathComponent(imageName)
                    guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: edge,
                            kCGImageSourceShouldCacheImmediately: true
                          ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
                    return try makeTexture(from: thumbnail, device: device) { width, height, bytes, rowBytes in
                        guard !isCancelled() else { return }
                        try? textureCache?.write(imageName, width: width, height: height, bytes: bytes, rowBytes: rowBytes)
                    }
                }
                textures[imageName] = texture
            }
            guard let buffer = vertices.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }), let indexed = triangleIndices.withUnsafeBytes({
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }) else { throw BeamMetalRendererError.resourceCreation }
            surfaces.append(BeamMetalSurface(vertices: buffer, vertexCount: vertices.count, triangles: indexed,
                                             indexCount: triangleIndices.count, texture: texture, gains: SIMD3(repeating: 1),
                                             vertexLayout: .textured, id: Int32(clamping: surfaces.count)))
            geometryBytes += batchBytes
            shown += triangleIndices.count / 3
            vertices.removeAll(keepingCapacity: true)
            triangleIndices.removeAll(keepingCapacity: true)
            localIndices.removeAll(keepingCapacity: true)
        }

        typealias ResolvedVertex = (reference: Tables.VertexReference, index: UInt32?, vertex: BeamTexturedVertex)
        func resolve(_ word: Substring, counts: SIMD3<Int>) throws -> ResolvedVertex {
            let reference = try tables.reference(word, counts: counts)
            let existing = localIndices[reference]
            return (reference, existing, existing.map { vertices[Int($0)] } ?? tables.vertex(reference))
        }

        func append(_ item: ResolvedVertex) {
            if let index = item.index {
                triangleIndices.append(index)
            } else {
                let index = UInt32(vertices.count)
                localIndices[item.reference] = index
                vertices.append(item.vertex)
                triangleIndices.append(index)
            }
        }

        var seenPositions = 0, seenUVs = 0, seenNormals = 0
        try OBJLines.visit(obj, isCancelled: isCancelled, argumentsFor: { $0 == "f" || $0 == "usemtl" }) { components in
            guard let operation = components.first else { return }
            switch operation {
            case "usemtl":
                try flush()
                material = components.dropFirst().first.map(String.init)
            case "v": seenPositions += 1
            case "vt": seenUVs += 1
            case "vn": seenNormals += 1
            case "f":
                guard components.count == 4 else { throw CocoaError(.fileReadCorruptFile) }
                // Leave room for a whole face. Resolve indices only after any flush.
                if vertices.count + 3 > maximumBatchVertices || triangleIndices.count + 3 > maximumBatchIndices {
                    try flush()
                }
                let counts = SIMD3(seenPositions, seenUVs, seenNormals)
                let a = try resolve(components[1], counts: counts)
                let b = try resolve(components[2], counts: counts)
                let c = try resolve(components[3], counts: counts)
                let first = b.vertex.position - a.vertex.position
                let second = c.vertex.position - a.vertex.position
                let cross = simd_cross(SIMD3(first.x, first.y, first.z), SIMD3(second.x, second.y, second.z))
                guard simd_length(cross) > 0 else { return }
                // Distinct positions on any nondegenerate face have distinct references.
                append(a)
                append(b)
                append(c)
            default: break
            }
        }
        try flush()
        if isCancelled() { throw CancellationError() }
        guard shown > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let distance = max(0.35, simd_distance(tables.minimum, tables.maximum) * 1.3)
        let contours = BeamSavedContours.load(from: directory.appendingPathComponent("planes.json"),
                                               isCancelled: isCancelled)
        if isCancelled() { throw CancellationError() }
        #if DEBUG || BEAM_DIAGNOSTICS
        BeamScanTelemetry.shared?.mark("model_texture_cache", [
            "hits": cacheHits, "textures": textures.count, "edge": edge,
            "source_triangles": tables.faceCount, "displayed_triangles": shown,
            "geometry_bytes": geometryBytes, "geometry_budget_bytes": geometryBudget
        ])
        #endif
        return ViewModel(scene: BeamMetalScene(surfaces: surfaces), center: (tables.minimum + tables.maximum) * 0.5,
                         extent: tables.maximum - tables.minimum,
                         distance: distance, fullTriangleCount: tables.faceCount, displayedTriangleCount: shown,
                         contours: contours)
    }

    private static func makeTexture(from image: CGImage, device: MTLDevice,
                                    savePixels: (Int, Int, UnsafeRawPointer, Int) -> Void) throws -> MTLTexture {
        let width = image.width, height = image.height
        // ImageIO may supply XRGB for a JPEG thumbnail. Draw explicit RGBA before uploading
        // so the padding byte cannot be interpreted as the blue channel.
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo),
              let bytes = context.data else { throw BeamMetalRendererError.resourceCreation }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return try withExtendedLifetime(context) {
            let texture = try uploadTexture(width: width, height: height, bytes: bytes, rowBytes: context.bytesPerRow,
                                            device: device)
            savePixels(width, height, bytes, context.bytesPerRow)
            return texture
        }
    }

    private static func uploadTexture(width: Int, height: Int, bytes: UnsafeRawPointer,
                                      rowBytes: Int, device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                   height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw BeamMetalRendererError.resourceCreation
        }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: rowBytes)
        return texture
    }

    private static func readMaterials(_ mtl: URL) throws -> [String: String] {
        var material: String?
        var files: [String: String] = [:]
        try OBJLines.visit(mtl, isCancelled: { false }) { line in
            guard let operation = line.first, line.count >= 2 else { return }
            if operation == "newmtl" { material = String(line[1]) }
            if operation == "map_Kd", let material {
                let name = String(line[1])
                guard name.hasSuffix(".jpg"), BeamZIP.safeModelName(name), files[material] == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                files[material] = name
            }
        }
        guard !files.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return files
    }

    private final class VectorFile {
        let url: URL
        private let output: FileHandle
        private var pending: [SIMD4<Float>] = []

        init(_ url: URL) throws {
            self.url = url
            try Data().write(to: url, options: .withoutOverwriting)
            output = try FileHandle(forWritingTo: url)
            pending.reserveCapacity(4096)
        }

        func append(_ value: SIMD4<Float>) throws {
            pending.append(value)
            if pending.count == 4096 { try flush() }
        }

        func flush() throws {
            try pending.withUnsafeBytes { try output.write(contentsOf: Data($0)) }
            pending.removeAll(keepingCapacity: true)
        }

        func finish() throws -> Data {
            try flush()
            try output.close()
            return try Data(contentsOf: url, options: .alwaysMapped)
        }
    }

    private struct Tables {
        let positions: Data
        let coordinates: Data
        let minimum: SIMD3<Float>
        let maximum: SIMD3<Float>
        let faceCount: Int

        struct VertexReference: Hashable {
            let position: Int
            let coordinate: Int
            let normal: Int?
        }

        func reference(_ word: Substring, counts: SIMD3<Int>) throws -> VertexReference {
            guard let separator = word.utf8.firstIndex(of: UInt8(ascii: "/")),
                  let position = Int(word[..<separator]) else { throw CocoaError(.fileReadCorruptFile) }
            let remainder = word[word.utf8.index(after: separator)...]
            let normalSeparator = remainder.utf8.firstIndex(of: UInt8(ascii: "/"))
            let coordinateEnd = normalSeparator ?? remainder.endIndex
            guard let coordinate = Int(remainder[..<coordinateEnd]) else { throw CocoaError(.fileReadCorruptFile) }
            let normal = normalSeparator.flatMap { Int(remainder[remainder.utf8.index(after: $0)...]) }
            return try VertexReference(position: index(position, count: counts.x),
                                       coordinate: index(coordinate, count: counts.y),
                                       normal: normal.map { try index($0, count: counts.z) })
        }

        func vertex(_ reference: VertexReference) -> BeamTexturedVertex {
            let position = read(positions, at: reference.position)
            let coordinate = read(coordinates, at: reference.coordinate)
            // Refined models are unlit. Distinct OBJ normal references still have distinct keys.
            return BeamTexturedVertex(position: position, uv: SIMD2(coordinate.x, 1 - coordinate.y))
        }

        private func index(_ index: Int, count: Int) throws -> Int {
            // Positive indices are one-based. Negative indices are relative to this face.
            guard index != 0, index >= -count, index <= count else { throw CocoaError(.fileReadCorruptFile) }
            return index > 0 ? index - 1 : count + index
        }

        private func read(_ table: Data, at index: Int) -> SIMD4<Float> {
            let offset = index * MemoryLayout<SIMD4<Float>>.stride
            return table.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self) }
        }
    }

    private static func makeTables(from obj: URL, in directory: URL, isCancelled: () -> Bool) throws -> Tables {
        let positions = try VectorFile(directory.appendingPathComponent("positions.bin"))
        let coordinates = try VectorFile(directory.appendingPathComponent("coordinates.bin"))
        var minimum = SIMD3<Float>(repeating: .infinity)
        var maximum = SIMD3<Float>(repeating: -.infinity)
        var faces = 0
        try OBJLines.visit(obj, isCancelled: isCancelled, argumentsFor: { $0 == "v" || $0 == "vn" || $0 == "vt" }) { line in
            guard let operation = line.first else { return }
            switch operation {
            case "v", "vn":
                guard line.count >= 4, let x = Float(line[1]), let y = Float(line[2]), let z = Float(line[3]),
                      x.isFinite, y.isFinite, z.isFinite else { throw CocoaError(.fileReadCorruptFile) }
                if operation == "v" {
                    minimum = simd_min(minimum, SIMD3(x, y, z))
                    maximum = simd_max(maximum, SIMD3(x, y, z))
                    try positions.append(SIMD4(x, y, z, 1))
                }
            case "vt":
                guard line.count >= 3, let x = Float(line[1]), let y = Float(line[2]), x.isFinite, y.isFinite else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try coordinates.append(SIMD4(x, y, 0, 0))
            case "f": faces += 1
            default: break
            }
        }
        guard faces > 0, minimum.x.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        return try Tables(positions: positions.finish(), coordinates: coordinates.finish(),
                          minimum: minimum, maximum: maximum, faceCount: faces)
    }

    private enum OBJLines {
        static func visit(_ source: URL, isCancelled: () -> Bool,
                          argumentsFor: (Substring) -> Bool = { _ in true },
                          _ visit: ([Substring]) throws -> Void) throws {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            var pending = Data()

            func emit(_ data: Data) throws {
                guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                // Beam emits ASCII OBJ. Keep the general UTF-8 parser for other valid text.
                let handled = try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                    guard bytes.allSatisfy({ ($0 >= 32 && $0 < 127) || $0 == 9 || $0 == 10 }) else { return false }
                    let utf8 = text.utf8
                    let base = utf8.startIndex
                    var fields: [Substring] = []
                    fields.reserveCapacity(4)
                    var fieldStart: Int?
                    var skipArguments = false
                    for offset in 0...bytes.count {
                        let byte = offset < bytes.count ? bytes[offset] : 10
                        if skipArguments && byte != 10 { continue }
                        if byte == 9 || byte == 10 || byte == 32 {
                            if let start = fieldStart {
                                let field = text[utf8.index(base, offsetBy: start)..<utf8.index(base, offsetBy: offset)]
                                if fields.isEmpty { skipArguments = !argumentsFor(field) }
                                fields.append(field)
                                fieldStart = nil
                            }
                            if byte == 10 {
                                if !fields.isEmpty { try visit(fields) }
                                fields.removeAll(keepingCapacity: true)
                                skipArguments = false
                            }
                        } else if fieldStart == nil {
                            fieldStart = offset
                        }
                    }
                    return true
                }
                if !handled {
                    for line in text.split(whereSeparator: \.isNewline) {
                        let head = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                        guard let operation = head.first else { continue }
                        if let tail = head.dropFirst().first, argumentsFor(operation) {
                            try visit([operation] + tail.split(whereSeparator: \.isWhitespace))
                        } else {
                            try visit([operation])
                        }
                    }
                }
            }

            // FileHandle can keep reads alive in the job's outer autorelease pool.
            while try autoreleasepool(invoking: {
                guard let block = try input.read(upToCount: 128 * 1024), !block.isEmpty else { return false }
                if isCancelled() { throw CancellationError() }
                pending.append(block)
                if let last = pending.lastIndex(of: 10) {
                    try emit(pending.prefix(through: last))
                    pending = Data(pending.suffix(from: pending.index(after: last)))
                }
                // Beam's own material names and OBJ output never use multi-KiB lines.
                guard pending.count < 4096 else { throw CocoaError(.fileReadCorruptFile) }
                return true
            }) {}
            try emit(pending)
        }
    }
}

private extension BeamNativeModel {
    struct TextureCache {
        private static let byteLimit = 128 * 1024 * 1024
        private static let dimensionsBytes = 2 * MemoryLayout<UInt32>.stride
        private static let headerBytes = dimensionsBytes + SHA256.byteCount

        private let directory: URL
        private let edge: Int
        private var remainingBytes: Int

        static func archiveIdentity(_ archive: URL) -> String? {
            var info = stat()
            guard lstat(archive.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return "\(info.st_dev)/\(info.st_ino)/\(info.st_size)/\(info.st_ctimespec.tv_sec)/\(info.st_ctimespec.tv_nsec)"
        }

        init(root: URL, archiveIdentity: String, edge: Int) throws {
            let files = FileManager.default
            self.edge = edge
            let os = ProcessInfo.processInfo.operatingSystemVersion
            // The version covers the pixel layout and the thumbnail/color conversion.
            let key = "beam-refined-rgba-v1/\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)/\(archiveIdentity)/\(edge)"
            let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            directory = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            let storedBytes = entries.filter { $0.pathExtension == "rgba" }.reduce(0) { bytes, file in
                bytes + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            remainingBytes = Self.byteLimit - storedBytes

            // Keep this size of this model and one other recently used set.
            let siblingKeys: Set<URLResourceKey> = [.contentModificationDateKey, .isDirectoryKey]
            let siblings = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(siblingKeys))
            let other = siblings.filter { $0.lastPathComponent != name && $0.lastPathComponent.utf8.count == 64 }
            let dates = other.compactMap { url -> (URL, Date)? in
                guard let values = try? url.resourceValues(forKeys: siblingKeys), values.isDirectory == true,
                      let date = values.contentModificationDate else { return nil }
                return (url, date)
            }
            for (url, _) in dates.sorted(by: { $0.1 > $1.1 }).dropFirst() { try? files.removeItem(at: url) }
            var current = directory
            var values = URLResourceValues()
            values.contentModificationDate = Date()
            try? current.setResourceValues(values)
        }

        func read(_ name: String) -> (width: Int, height: Int, bytes: Data)? {
            let file = fileURL(named: name)
            guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd(),
                  (UInt64(Self.headerBytes + 4)...UInt64(Self.headerBytes + edge * edge * 4)).contains(size),
                  (try? handle.seek(toOffset: 0)) != nil,
                  let data = try? handle.read(upToCount: Int(size)), data.count == Int(size) else { return nil }
            return data.withUnsafeBytes { bytes in
                let width = Int(UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self)))
                let height = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                guard (1...edge).contains(width), (1...edge).contains(height),
                      Self.headerBytes + width * height * 4 == bytes.count,
                      digest(bytes, named: name).elementsEqual(bytes[Self.dimensionsBytes..<Self.headerBytes])
                else { return nil }
                return (width, height, data.dropFirst(Self.headerBytes))
            }
        }

        mutating func write(_ name: String, width: Int, height: Int, bytes: UnsafeRawPointer, rowBytes: Int) throws {
            guard (1...edge).contains(width), (1...edge).contains(height) else { return }
            let file = fileURL(named: name)
            let existing = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let packedRow = width * 4
            let count = Self.headerBytes + height * packedRow
            guard count <= remainingBytes + existing else { return }
            var data = Data(count: count)
            data.withUnsafeMutableBytes { (record: UnsafeMutableRawBufferPointer) in
                record.storeBytes(of: UInt32(width).littleEndian, as: UInt32.self)
                record.storeBytes(of: UInt32(height).littleEndian, toByteOffset: 4, as: UInt32.self)
                let destination = record.baseAddress!.advanced(by: Self.headerBytes)
                for row in 0..<height {
                    destination.advanced(by: row * packedRow)
                        .copyMemory(from: bytes.advanced(by: row * rowBytes), byteCount: packedRow)
                }
                digest(UnsafeRawBufferPointer(record), named: name).withUnsafeBytes { checksum in
                    record.baseAddress!.advanced(by: Self.dimensionsBytes)
                        .copyMemory(from: checksum.baseAddress!, byteCount: checksum.count)
                }
            }
            try data.write(to: file, options: .atomic)
            remainingBytes += existing - count
        }

        private func fileURL(named name: String) -> URL {
            directory.appendingPathComponent(name).appendingPathExtension("rgba")
        }

        private func digest(_ record: UnsafeRawBufferPointer, named name: String) -> SHA256.Digest {
            var hash = SHA256()
            hash.update(data: Data((directory.lastPathComponent + "/" + name).utf8))
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: record[..<Self.dimensionsBytes]))
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: record[Self.headerBytes...]))
            return hash.finalize()
        }
    }
}
