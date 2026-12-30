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

import Darwin
import Foundation
import simd

/// Streams measured color points from a committed scan snapshot into a stand-alone file.
enum BeamNativePointCloudExporter {
    enum Processing: String {
        case recorded, restored, verified
    }

    struct ExportProgress {
        enum Phase { case visibility, writing, compression }

        let phase: Phase
        let completed: Int
        let total: Int?
        let trajectoryID: String
    }

    enum ExportError: LocalizedError {
        case unsupportedFormat
        case emptyCloud
        case pointOutsideLASRange
        case cloudTooLarge
        case compressionFailed
        case invalidOutput

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: return "This point cloud format is unavailable."
            case .emptyCloud: return "There are no measured points matching the export filter."
            case .pointOutsideLASRange: return "A point exceeds the LAS millimeter coordinate range."
            case .cloudTooLarge: return "The point count exceeds the LAS 1.2 limit."
            case .compressionFailed: return "There was a problem compressing the point cloud."
            case .invalidOutput: return "The point cloud file did not pass validation."
            }
        }
    }

    private enum Format: String {
        case ply, las, laz

        var recordBytes: Int { self == .ply ? 15 : 26 }
    }

    private struct LASBounds {
        var minimum = SIMD3<Int32>(repeating: .max)
        var maximum = SIMD3<Int32>(repeating: .min)

        mutating func include(_ position: SIMD3<Int32>) {
            minimum = SIMD3(Swift.min(minimum.x, position.x), Swift.min(minimum.y, position.y),
                            Swift.min(minimum.z, position.z))
            maximum = SIMD3(Swift.max(maximum.x, position.x), Swift.max(maximum.y, position.y),
                            Swift.max(maximum.z, position.z))
        }
    }

    private static let lasScale = 0.001
    private static let bufferBytes = 64 * 1024

    static var supportsLAZ: Bool {
        #if (os(iOS) && !targetEnvironment(simulator)) || (os(macOS) && BEAM_MAC_LAZ_TEST)
        true
        #else
        false
        #endif
    }

    @discardableResult
    static func export(from source: URL, to destination: URL, filter: BeamDepthFilter = BeamDepthFilter(),
                       processing: Processing = .recorded, sampling: ArchiveSampling = .stride2,
                       trajectory: BeamScanTrajectory = .original,
                       writeBytes: @escaping (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
                       progress: (ExportProgress) -> Void = { _ in },
                       while shouldContinue: () -> Bool = { true }) throws -> Int {
        guard source.isFileURL else { throw ExportError.unsupportedFormat }
        guard shouldContinue() else { throw CancellationError() }
        let reader = try BeamScanStore.Reader(url: source)
        try trajectory.validate(reader: reader, while: shouldContinue)
        let frames = reader.summary.frameCount
        func report(_ phase: ExportProgress.Phase, _ completed: Int) {
            progress(.init(phase: phase, completed: completed, total: phase == .compression ? nil : frames,
                           trajectoryID: trajectory.identifier))
        }
        return try export(to: destination, frames: frames, writeBytes: writeBytes, report: report,
                          while: shouldContinue) { staging, visit in
            var evidence: BeamSurfaceVisibility?
            if processing == .verified || (processing == .restored && filter.confidence == 1) {
                var checked = 0
                report(.visibility, 0)
                let builder = try BeamSurfaceVisibility.Builder(url: staging.appendingPathComponent("visibility.bin"),
                                                               archiveEvidence: true)
                // Index before filtering. Even an empty frame owns an ordinal in both passes.
                try reader.forEachDepthFrame(while: shouldContinue, selecting: {
                    $0.withCameraPose(trajectory.pose(at: checked)).geometry
                }) { geometry, depth in
                    try builder.observe(geometry, depth: depth, filter: filter, isCancelled: { !shouldContinue() })
                    checked += 1
                    if checked < frames { report(.visibility, checked) }
                }
                guard checked == frames, shouldContinue() else { throw CancellationError() }
                evidence = try builder.finish()
                report(.visibility, checked)
            }
            guard shouldContinue() else { throw CancellationError() }
            var written = 0
            report(.writing, 0)
            try reader.forEachFrame(while: shouldContinue) { frame in
                let geometry = frame.metadata.withCameraPose(trajectory.pose(at: written)).geometry
                let points: [BeamMetalPoint] = try frame.withPixels { color, depth in
                    guard let query = evidence?.archiveQuery(from: geometry.cameraToWorld) else {
                        return depth.makeArchivePointCloud(geometry: geometry, color: color, filter: filter, sampling: sampling)
                    }
                    var points: [BeamMetalPoint] = []
                    points.reserveCapacity((depth.width + 1) / 2 * ((depth.height + 1) / 2))
                    depth.visitArchivePoints(geometry: geometry, filter: filter, sampling: sampling) { position, uv, needsSupport in
                        if needsSupport {
                            guard query.restores(position) else { return }
                        } else if processing == .verified, query.rejects(position) {
                            return
                        }
                        points.append(BeamMetalPoint(position: position, color: color.color(uv: uv)))
                    }
                    if sampling == .adaptive && processing == .verified {
                        try query.visitConfirmedEdges(geometry: geometry, depth: depth, filter: filter,
                                                      isCancelled: { !shouldContinue() }) { position, uv in
                            points.append(BeamMetalPoint(position: position, color: color.color(uv: uv)))
                        }
                    }
                    return points
                }
                try points.forEach(visit)
                written += 1
                if written < frames { report(.writing, written) }
            }
            guard written == frames else { throw CancellationError() }
            // The visibility and color passes must have used the same registration input.
            try trajectory.validate(reader: reader, while: shouldContinue)
        }
    }

    private typealias PointSource = (_ staging: URL, _ visit: (BeamMetalPoint) throws -> Void) throws -> Void

    private static func export(to destination: URL, frames: Int, writeBytes: @escaping (FileHandle, Data) throws -> Void,
                               report: (ExportProgress.Phase, Int) -> Void, while shouldContinue: () -> Bool,
                               points: PointSource) throws -> Int {
        guard destination.isFileURL,
              let format = Format(rawValue: destination.pathExtension.lowercased()),
              format != .laz || supportsLAZ else { throw ExportError.unsupportedFormat }
        guard shouldContinue() else { throw CancellationError() }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".point-cloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }

        let uncompressed = staging.appendingPathComponent(format == .ply ? "cloud.ply" : "cloud.las")
        let count = try writeCloud(to: uncompressed, as: format, writeBytes: writeBytes,
                                   while: shouldContinue, points: points)
        let output: URL
        if format == .laz {
            report(.writing, frames)
            guard shouldContinue() else { throw CancellationError() }
            report(.compression, 0)
            output = staging.appendingPathComponent("cloud.laz")
            try compress(uncompressed, to: output, while: shouldContinue)
            try validateCompressedHeader(output, against: uncompressed)
        } else {
            output = uncompressed
        }

        guard shouldContinue() else { throw CancellationError() }
        let moved = try output.withUnsafeFileSystemRepresentation { from in
            try destination.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { throw ExportError.unsupportedFormat }
                return rename(from, to)
            }
        }
        guard moved == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if format != .laz { report(.writing, frames) }
        return count
    }

    private static func writeCloud(to output: URL, as format: Format, writeBytes: @escaping (FileHandle, Data) throws -> Void,
                                   while shouldContinue: () -> Bool,
                                   points: PointSource) throws -> Int {
        try Data().write(to: output, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        let headerSize = format == .ply ? plyHeader(count: 0).count : 227
        // Reserve a fixed-length header so bounds and point count can be committed after a single pass.
        try writeBytes(file, Data(count: headerSize))

        var total = 0
        var bounds = LASBounds()
        var buffer = Data()
        buffer.reserveCapacity(bufferBytes + format.recordBytes)
        try points(output.deletingLastPathComponent()) { point in
            let position = SIMD3(point.position.x, point.position.y, point.position.z)
            guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return }
            let red = color8(point.color.x)
            let green = color8(point.color.y)
            let blue = color8(point.color.z)
            if format == .ply {
                append(position.x.bitPattern, to: &buffer)
                append(position.y.bitPattern, to: &buffer)
                append(position.z.bitPattern, to: &buffer)
                buffer.append(red)
                buffer.append(green)
                buffer.append(blue)
            } else {
                guard total < UInt32.max else { throw ExportError.cloudTooLarge }
                let quantized = try SIMD3(quantize(position.x), quantize(position.y), quantize(position.z))
                bounds.include(quantized)
                append(quantized.x, to: &buffer)
                append(quantized.y, to: &buffer)
                append(quantized.z, to: &buffer)
                // LAS 1.2 format 2: zero intensity, one return, unclassified, zero scan angle/user/source.
                buffer.append(contentsOf: [0, 0, 9, 0, 0, 0, 0, 0])
                append(UInt16(red) * 257, to: &buffer)
                append(UInt16(green) * 257, to: &buffer)
                append(UInt16(blue) * 257, to: &buffer)
            }
            total += 1
            if buffer.count >= bufferBytes {
                try writeBytes(file, buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }

        guard shouldContinue() else { throw CancellationError() }
        guard total > 0 else { throw ExportError.emptyCloud }
        try writeBytes(file, buffer)
        try file.seek(toOffset: 0)
        let header = format == .ply ? plyHeader(count: total) : lasHeader(count: UInt32(total), bounds: bounds)
        try writeBytes(file, header)
        try file.synchronize()
        try file.close()
        let check = try FileHandle(forReadingFrom: output)
        defer { try? check.close() }
        guard try check.read(upToCount: headerSize) == header,
              try check.seekToEnd() == UInt64(headerSize) + UInt64(total) * UInt64(format.recordBytes) else {
            throw ExportError.invalidOutput
        }
        return total
    }

    /// LASzip may change the point-data offset and metadata records, never the point count or axes.
    private static func validateCompressedHeader(_ compressed: URL, against source: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forReadingFrom: compressed)
        defer { try? output.close() }
        guard let las = try input.read(upToCount: 227), las.count == 227,
              let laz = try output.read(upToCount: 227), laz.count == 227,
              laz.prefix(4) == las.prefix(4), laz[24...25] == las[24...25],
              laz[104] == (las[104] | 0x80), laz[105...226] == las[105...226] else {
            throw ExportError.invalidOutput
        }
        let offset = laz.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 96, as: UInt32.self)) }
        guard offset > 227, try output.seekToEnd() > offset else { throw ExportError.invalidOutput }
    }

    private static func color8(_ value: Float) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8((min(max(value, 0), 1) * 255).rounded())
    }

    private static func quantize(_ meters: Float) throws -> Int32 {
        let millimeters = (Double(meters) / lasScale).rounded()
        guard let value = Int32(exactly: millimeters) else { throw ExportError.pointOutsideLASRange }
        return value
    }

    private static func plyHeader(count: Int) -> Data {
        let countText = String(count)
        let padding = String(repeating: " ", count: 20 - countText.count)
        return Data("""
            ply
            format binary_little_endian 1.0
            comment Beam local gravity-aligned coordinates in meters (Y up)\(padding)
            element vertex \(countText)
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            end_header

            """.utf8)
    }

    private static func lasHeader(count: UInt32, bounds: LASBounds) -> Data {
        let headerSize: UInt16 = 227
        var header = Data(count: Int(headerSize))
        header.replaceSubrange(0..<4, with: "LASF".utf8)
        header[24] = 1
        header[25] = 2
        let system = "Beam local meters (Y up)".utf8
        header.replaceSubrange(26..<(26 + system.count), with: system)
        header.replaceSubrange(58..<62, with: "Beam".utf8)
        store(headerSize, in: &header, at: 94)
        store(UInt32(headerSize), in: &header, at: 96)
        header[104] = 2
        store(UInt16(26), in: &header, at: 105)
        store(count, in: &header, at: 107)
        store(count, in: &header, at: 111)
        // Local scan origin is 0,0,0. Keep the same axes as Beam's OBJ and distance tools.
        for axis in 0..<3 {
            store(lasScale.bitPattern, in: &header, at: 131 + 8 * axis)
            store((Double(bounds.maximum[axis]) * lasScale).bitPattern, in: &header, at: 179 + 16 * axis)
            store((Double(bounds.minimum[axis]) * lasScale).bitPattern, in: &header, at: 187 + 16 * axis)
        }
        return header
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func store<T: FixedWidthInteger>(_ value: T, in data: inout Data, at offset: Int) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { bytes in
            data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }

    private static func compress(_ source: URL, to output: URL, while shouldContinue: () -> Bool) throws {
        #if (os(iOS) && !targetEnvironment(simulator)) || (os(macOS) && BEAM_MAC_LAZ_TEST)
        final class Continuation {
            let shouldContinue: () -> Bool
            init(_ shouldContinue: @escaping () -> Bool) { self.shouldContinue = shouldContinue }
        }
        let completed = withoutActuallyEscaping(shouldContinue) { allowed in
            let continuation = Unmanaged.passRetained(Continuation(allowed))
            defer { continuation.release() }
            let context = continuation.toOpaque()
            return source.withUnsafeFileSystemRepresentation { input in
                output.withUnsafeFileSystemRepresentation { output in
                    beamCompressLASFile(input, output, context) { context in
                        guard let context else { return false }
                        return Unmanaged<Continuation>.fromOpaque(context).takeUnretainedValue().shouldContinue()
                    }
                }
            }
        }
        guard shouldContinue() else { throw CancellationError() }
        guard completed else { throw ExportError.compressionFailed }
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        try file.synchronize()
        #else
        throw ExportError.unsupportedFormat
        #endif
    }
}
