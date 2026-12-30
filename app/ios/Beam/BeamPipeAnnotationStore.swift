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

import CryptoKit
import Darwin
import Foundation
import simd

struct BeamPipeGeometryKey: Hashable, Codable {
    enum Variant: String, Hashable, Codable {
        case originalScan = "original_scan"
        case refinedModel = "refined_model"
    }

    static let coordinateSystem = "beam_saved_scan_world_rh_x_right_y_up_minus_z_forward"
    let variant: Variant
    let fingerprint: String
}

/// Hashes the actual saved scene's valid flags, positions, topology and rigid transforms.
/// Camera projection, color, normals, and presentation settings do not define the frame.
struct BeamPipeGeometryHasher {
    private var digest = SHA256()

    init() {
        digest.update(data: Data("BeamPipeGeometry/v1".utf8))
    }

    mutating func appendSurface(id: Int32, model: simd_float4x4, vertexCount: Int,
                                vertices: UnsafeRawBufferPointer, vertexStride: Int,
                                indices: UnsafeRawBufferPointer, isCancelled: () -> Bool = { false }) throws {
        let positionSize = MemoryLayout<SIMD4<Float>>.stride
        guard vertexStride >= positionSize, vertexCount > 0, vertexCount <= vertices.count / vertexStride,
              indices.count.isMultiple(of: MemoryLayout<UInt32>.stride) else { throw CocoaError(.fileReadCorruptFile) }
        appendInteger(id)
        appendInteger(UInt64(vertexCount))
        appendInteger(UInt64(indices.count))
        var matrix = model
        withUnsafeBytes(of: &matrix) { append($0) }
        var offset = 0
        var positions = [SIMD4<Float>](repeating: .zero, count: min(vertexCount, 2048))
        while offset < vertexCount {
            if isCancelled() { throw CancellationError() }
            let count = min(positions.count, vertexCount - offset)
            for i in 0..<count {
                positions[i] = vertices.loadUnaligned(fromByteOffset: (offset + i) * vertexStride, as: SIMD4<Float>.self)
            }
            positions.withUnsafeBytes {
                append(UnsafeRawBufferPointer(rebasing: $0[..<(count * positionSize)]))
            }
            offset += count
        }
        append(indices)
    }

    private mutating func appendInteger<T: FixedWidthInteger>(_ number: T) {
        var littleEndian = number.littleEndian
        withUnsafeBytes(of: &littleEndian) { append($0) }
    }

    private mutating func append(_ bytes: UnsafeRawBufferPointer) {
        guard let address = bytes.baseAddress, !bytes.isEmpty else { return }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: address), count: bytes.count, deallocator: .none)
        digest.update(data: data)
    }

    var fingerprint: String { digest.finalize().map { String(format: "%02x", $0) }.joined() }
}

struct BeamPipeAnnotationStore {
    private struct Entry: Codable {
        let geometry: BeamPipeGeometryKey
        let axes: [BeamPipeFitter.Fit]?
        let network: BeamPipeNetwork?
    }

    private struct Archive: Codable {
        var version: Int
        var entries: [Entry]
        var removedGeometry: [BeamPipeGeometryKey]?
        var suppressLegacy: Bool?
        var marker: String?
    }

    private static let surfaceMarker = "BeamPipeAnnotations/v6"
    private static let mutex = NSLock()
    private static let fileName = "pipe-annotations.json"
    private static let maximumBytes = 4 * 1024 * 1024
    private static let maximumEntries = 128
    private static let maximumSegments = 256
    private let portableFile: URL?
    private let legacyFile: URL

    init(scan: URL) throws {
        try self.init(scan: scan, legacyDirectory: Self.legacyDirectory())
    }

    init(scan: URL, legacyDirectory: URL) throws {
        let values = try scan.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw CocoaError(.fileReadUnknown) }
        let index = scan.appendingPathComponent("index.json")
        portableFile = scan.appendingPathComponent(Self.fileName)
        legacyFile = try Self.legacyFile(for: index, in: legacyDirectory)
    }

    init(source: URL) throws {
        try self.init(source: source, directory: Self.legacyDirectory())
    }

    init(source: URL, directory: URL) throws {
        let parent = source.deletingLastPathComponent()
        if source.lastPathComponent == "index.json", parent.pathExtension.lowercased() == "beamscan" {
            try self.init(scan: parent, legacyDirectory: directory)
        } else {
            try self.init(legacySource: source, directory: directory)
        }
    }

    private init(legacySource source: URL, directory: URL) throws {
        portableFile = nil
        legacyFile = try Self.legacyFile(for: source, in: directory)
    }

    private static func legacyDirectory() throws -> URL {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return support.appendingPathComponent("BeamPipeAxes", isDirectory: true)
    }

    private static func legacyFile(for source: URL, in directory: URL) throws -> URL {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date else { throw CocoaError(.fileReadUnknown) }
        // Match existing annotation sidecars, including after a local scan rename.
        let identity = "\(device.uint64Value):\(inode.uint64Value):\(created.timeIntervalSince1970.bitPattern)"
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    func load(for geometry: BeamPipeGeometryKey) throws -> [BeamPipeFitter.Fit] {
        try loadNetwork(for: geometry).axes
    }

    func loadNetwork(for geometry: BeamPipeGeometryKey) throws -> BeamPipeNetwork {
        Self.mutex.lock()
        defer { Self.mutex.unlock() }
        guard let entry = try currentArchive().entries.first(where: { $0.geometry == geometry }) else {
            return BeamPipeNetwork()
        }
        return Self.network(for: entry)
    }

    private static func network(for entry: Entry) -> BeamPipeNetwork {
        if let network = entry.network { return network }
        var network = BeamPipeNetwork()
        network.segments = (entry.axes ?? []).enumerated().map { index, fit in
            let input = "BeamPipeAxis/v1/\(entry.geometry.variant.rawValue)/\(entry.geometry.fingerprint)/\(index)"
            let digest = Array(SHA256.hash(data: Data(input.utf8)))
            let id = UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5],
                                 (digest[6] & 0x0f) | 0x80, digest[7], (digest[8] & 0x3f) | 0x80,
                                 digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
            return BeamPipeNetwork.Segment(id: id, measurement: fit)
        }
        return network
    }

    func save(_ axes: [BeamPipeFitter.Fit], for geometry: BeamPipeGeometryKey) throws {
        var network = BeamPipeNetwork()
        network.segments = axes.map { BeamPipeNetwork.Segment(measurement: $0) }
        try saveNetwork(network, for: geometry)
    }

    func saveNetwork(_ network: BeamPipeNetwork, for geometry: BeamPipeGeometryKey) throws {
        guard Self.validGeometry(geometry), Self.validNetwork(network) else { throw CocoaError(.fileWriteUnknown) }
        Self.mutex.lock()
        defer { Self.mutex.unlock() }
        var archive = try currentArchive()
        archive.entries.removeAll { $0.geometry == geometry }
        var removed = Set(archive.removedGeometry ?? [])
        if network.hasGeometry || network.usesDetectionEdits || network.placement != BeamPipeProjectPlacement() {
            archive.entries.append(Entry(geometry: geometry, axes: nil, network: network))
            removed.remove(geometry)
        } else if portableFile != nil, archive.suppressLegacy != true {
            // Keep an explicit deletion so a stale sidecar cannot restore it.
            removed.insert(geometry)
        }
        archive.removedGeometry = removed.isEmpty ? nil : removed.sorted(by: Self.geometryOrder)
        if let portableFile {
            try Self.write(archive, to: portableFile)
        } else if archive.entries.isEmpty {
            try Self.removeIfPresent(legacyFile)
        } else {
            try FileManager.default.createDirectory(at: legacyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.write(archive, to: legacyFile)
        }
    }

    func removeAll() throws {
        Self.mutex.lock()
        defer { Self.mutex.unlock() }
        if let portableFile {
            _ = try currentArchive()
            try Self.write(Archive(version: 3, entries: [], suppressLegacy: true), to: portableFile)
        } else {
            try Self.removeIfPresent(legacyFile)
        }
    }

    /// Preserve annotations keyed to the old index inode before the recording replaces it.
    func prepareForIndexReplacement() throws {
        guard FileManager.default.fileExists(atPath: legacyFile.path) else { return }
        try prepareForSharing()
    }

    /// Copies legacy annotations into the local scan before sharing it or replacing its index.
    /// Existing archive entries win on matching geometry. Legacy files stay available as backups.
    func prepareForSharing() throws {
        guard let portableFile else { return }
        Self.mutex.lock()
        defer { Self.mutex.unlock() }
        let portable = try Self.read(portableFile)
        let snapshot = try currentArchive(portable: portable)
        guard snapshot.entries.count > (portable?.entries.count ?? 0) else { return }
        try Self.write(snapshot, to: portableFile)
    }

    /// Reads only the portable manifest of an external archive. Geometry still needs caller validation.
    static func annotationGeometryKeys(in scan: URL) throws -> [BeamPipeGeometryKey] {
        mutex.lock()
        defer { mutex.unlock() }
        let file = scan.appendingPathComponent(fileName)
        return try read(file)?.entries.map(\.geometry) ?? []
    }

    /// Copies the entry verified against the imported geometry into the unpublished destination scan.
    /// A colliding destination entry remains authoritative. The external source stays read-only.
    static func copyAnnotations(from source: URL, to destination: URL, geometry: BeamPipeGeometryKey) throws {
        guard validGeometry(geometry) else { throw CocoaError(.fileReadCorruptFile) }
        mutex.lock()
        defer { mutex.unlock() }
        let sourceFile = source.appendingPathComponent(fileName)
        guard let entry = try read(sourceFile)?.entries.first(where: { $0.geometry == geometry }) else {
            return
        }
        let destinationFile = destination.appendingPathComponent(fileName)
        var archive = try read(destinationFile) ?? Archive(version: 3, entries: [])
        guard !archive.entries.contains(where: { $0.geometry == geometry }),
              !(archive.removedGeometry ?? []).contains(geometry), archive.suppressLegacy != true else { return }
        archive.version = max(3, archive.version)
        archive.entries.append(entry)
        try write(archive, to: destinationFile)
    }

    private func currentArchive() throws -> Archive {
        guard let portableFile else {
            var archive = try Self.read(legacyFile) ?? Archive(version: 2, entries: [])
            archive.version = max(2, archive.version)
            return archive
        }
        return try currentArchive(portable: Self.read(portableFile))
    }

    private func currentArchive(portable: Archive?) throws -> Archive {
        var result = portable ?? Archive(version: 3, entries: [])
        result.version = max(3, result.version)
        guard result.suppressLegacy != true,
              let legacy = try Self.read(legacyFile) else { return result }
        let present = Set(result.entries.map(\.geometry)).union(result.removedGeometry ?? [])
        result.entries.append(contentsOf: legacy.entries.filter { !present.contains($0.geometry) })
        result.version = max(result.version, legacy.version)
        if result.version == 6 { result.marker = Self.surfaceMarker }
        guard Self.validArchive(result) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private static func read(_ file: URL) throws -> Archive? {
        let descriptor = try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw CocoaError(.fileReadCorruptFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var details = stat()
        guard fstat(descriptor, &details) == 0, details.st_mode & S_IFMT == S_IFREG,
              (1...Int64(maximumBytes)).contains(details.st_size),
              let bytes = try handle.read(upToCount: maximumBytes + 1),
              bytes.count == details.st_size else { throw CocoaError(.fileReadCorruptFile) }
        let archive = try JSONDecoder().decode(Archive.self, from: bytes)
        guard validArchive(archive) else { throw CocoaError(.fileReadCorruptFile) }
        return archive
    }

    private static func write(_ archive: Archive, to file: URL) throws {
        var archive = archive
        if archive.entries.contains(where: { $0.network?.usesSurfaceDetails == true }) {
            archive.version = 6
            archive.marker = surfaceMarker
        } else if archive.entries.contains(where: { $0.network?.usesDetectionEdits == true }) {
            archive.version = max(5, archive.version)
        } else if archive.entries.contains(where: { $0.network?.equipment.isEmpty == false }) {
            archive.version = max(4, archive.version)
        }
        guard validArchive(archive) else { throw CocoaError(.fileWriteUnknown) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(archive)
        guard data.count <= maximumBytes else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: file, options: .atomic)
    }

    private static func validArchive(_ archive: Archive) -> Bool {
        let removed = archive.removedGeometry ?? []
        let geometryKeys = Set(archive.entries.map(\.geometry))
        guard (1...6).contains(archive.version), archive.marker == (archive.version == 6 ? surfaceMarker : nil),
              archive.entries.count <= maximumEntries, removed.count <= maximumEntries,
              geometryKeys.count == archive.entries.count,
              Set(removed).count == removed.count, removed.allSatisfy(validGeometry),
              geometryKeys.isDisjoint(with: removed),
              archive.version >= 3 || (archive.removedGeometry == nil && archive.suppressLegacy == nil) else {
            return false
        }
        return archive.entries.allSatisfy { entry in
            guard validGeometry(entry.geometry) else { return false }
            if let network = entry.network {
                return archive.version >= 2 && entry.axes == nil && validNetwork(network)
                    && (archive.version >= 4 || network.equipment.isEmpty)
                    && (archive.version >= 5 || !network.usesDetectionEdits)
                    && (archive.version >= 6 || !network.usesSurfaceDetails)
            }
            return entry.axes.map { $0.count <= maximumSegments && $0.allSatisfy(validAxis) } ?? false
        }
    }

    private static func validNetwork(_ network: BeamPipeNetwork) -> Bool {
        network.segments.count <= maximumSegments && network.equipment.count <= maximumSegments &&
            network.equipment.allSatisfy { $0.measurement.ports.count <= maximumSegments } &&
            network.acceptedJoints.count <= network.segments.count * 2 && network.isValid
    }

    private static func geometryOrder(_ a: BeamPipeGeometryKey, _ b: BeamPipeGeometryKey) -> Bool {
        if a.variant != b.variant { return a.variant.rawValue < b.variant.rawValue }
        return a.fingerprint < b.fingerprint
    }

    private static func removeIfPresent(_ file: URL) throws {
        do {
            try FileManager.default.removeItem(at: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
    }

    static func validGeometry(_ key: BeamPipeGeometryKey) -> Bool {
        key.fingerprint.utf8.count == 64 && key.fingerprint.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func validAxis(_ fit: BeamPipeFitter.Fit) -> Bool {
        [fit.start.x, fit.start.y, fit.start.z, fit.end.x, fit.end.y, fit.end.z, fit.length,
         fit.outsideDiameter, fit.radialRMSError, fit.angularCoverageDegrees].allSatisfy(\.isFinite)
            && fit.length > 0 && fit.outsideDiameter > 0 && fit.radialRMSError >= 0
            && (0...360).contains(fit.angularCoverageDegrees)
    }

    static func csv(_ axes: [BeamPipeFitter.Fit], geometry: BeamPipeGeometryKey) throws -> Data {
        guard !axes.isEmpty, validGeometry(geometry), axes.allSatisfy(validAxis) else { throw CocoaError(.fileWriteUnknown) }
        var rows = ["pipe_id,geometry_variant,geometry_sha256,coordinate_system,length_unit,start_x,start_y,start_z,end_x,end_y,end_z,outside_diameter,observed_length,radial_rms,angular_coverage_deg"]
        let locale = Locale(identifier: "en_US_POSIX")
        for (i, fit) in axes.enumerated() {
            let values = [fit.start.x, fit.start.y, fit.start.z, fit.end.x, fit.end.y, fit.end.z, fit.outsideDiameter,
                          fit.length, fit.radialRMSError, fit.angularCoverageDegrees].map {
                String(format: "%.6f", locale: locale, $0)
            }
            rows.append(([String(i + 1), geometry.variant.rawValue, geometry.fingerprint,
                          BeamPipeGeometryKey.coordinateSystem, "m"] + values).joined(separator: ","))
        }
        return Data((rows.joined(separator: "\r\n") + "\r\n").utf8)
    }
}

#if os(iOS)
import Metal

extension BeamPipeGeometryHasher {
    struct SurfaceIdentity: Equatable {
        let id: Int32
        let vertices: ObjectIdentifier
        let indices: ObjectIdentifier?
        let vertexCount: Int
        let vertexLayout: BeamSurfaceVertexLayout
        let indexCount: Int
        let model: [SIMD4<Float>]

        init(_ surface: BeamMetalSurface) {
            id = surface.id
            vertices = ObjectIdentifier(surface.vertices)
            indices = surface.triangles.map { ObjectIdentifier($0) }
            vertexCount = surface.vertexCount
            vertexLayout = surface.vertexLayout
            indexCount = surface.indexCount
            let columns = surface.model.columns
            model = [columns.0, columns.1, columns.2, columns.3]
        }
    }

    static func key(for scene: BeamMetalScene, variant: BeamPipeGeometryKey.Variant, progress: Progress) throws -> BeamPipeGeometryKey {
        var hasher = Self()
        let indexStride = MemoryLayout<UInt32>.stride
        for surface in scene.surfaces.sorted(by: { $0.id < $1.id }) {
            let vertexStride = surface.vertexLayout.stride
            guard surface.vertexCount > 0, surface.vertices.storageMode == .shared,
                  surface.vertexCount <= surface.vertices.length / vertexStride else { throw CocoaError(.fileReadCorruptFile) }
            let vertices = UnsafeRawBufferPointer(start: surface.vertices.contents(), count: surface.vertexCount * vertexStride)
            let indices: UnsafeRawBufferPointer
            if let triangles = surface.triangles {
                guard triangles.storageMode == .shared, surface.indexCount >= 0,
                      surface.indexCount <= triangles.length / indexStride else { throw CocoaError(.fileReadCorruptFile) }
                indices = UnsafeRawBufferPointer(start: triangles.contents(), count: surface.indexCount * indexStride)
            } else {
                indices = UnsafeRawBufferPointer(start: nil, count: 0)
            }
            try hasher.appendSurface(id: surface.id, model: surface.model, vertexCount: surface.vertexCount,
                                     vertices: vertices, vertexStride: vertexStride, indices: indices,
                                     isCancelled: { progress.isCancelled })
        }
        return BeamPipeGeometryKey(variant: variant, fingerprint: hasher.fingerprint)
    }
}
#endif
