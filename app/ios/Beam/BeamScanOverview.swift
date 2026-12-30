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
import Foundation

/// A bounded, metric preview of the complete scan. Coarsening keeps measured
/// positions rather than synthesizing a point at the center of each cell.
struct BeamScanOverview {
    static let defaultPointLimit = 160_000

    private var map: BeamPointMap
    private var cellSize: Float
    private let pointLimit: Int

    init(cellSize: Float = 0.025, pointLimit: Int = Self.defaultPointLimit) {
        precondition(pointLimit >= 16)
        self.cellSize = cellSize
        self.pointLimit = pointLimit
        map = BeamPointMap(cellSize: cellSize, pointLimit: pointLimit)
    }

    var points: [BeamMetalPoint] { map.points }

    mutating func include(_ points: [BeamMetalPoint]) {
        includeSamples { $0.insert(points) }
    }

    mutating func include(_ frame: BeamScanStore.Frame, filter: BeamDepthFilter) {
        let geometry = frame.metadata.geometry
        frame.withPixels { color, depth in
            includeSamples { $0.insert(depth: depth, geometry: geometry, color: color, filter: filter) }
        }
    }

    private mutating func includeSamples(_ insert: (inout BeamPointMap) -> Void) {
        insert(&map)
        while map.isFull {
            let existing = map.points
            cellSize *= 2
            map = BeamPointMap(cellSize: cellSize, pointLimit: pointLimit)
            map.insert(existing)
            // The last insert may have reached the limit partway through this frame.
            insert(&map)
        }
    }
}

extension BeamScanOverview {
    private static func cacheDigest(_ payload: UnsafeRawBufferPointer, at file: URL) -> SHA256.Digest {
        var hash = SHA256()
        hash.update(data: Data(file.lastPathComponent.utf8))
        hash.update(bufferPointer: payload)
        return hash.finalize()
    }

    static func readCache(_ file: URL) throws -> [BeamMetalPoint] {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let hashSize = SHA256.byteCount
        let stride = MemoryLayout<BeamMetalPoint>.stride
        let size = try handle.seekToEnd()
        guard (UInt64(hashSize)...UInt64(hashSize + defaultPointLimit * stride)).contains(size),
              (Int(size) - hashSize).isMultiple(of: stride) else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: 0)
        guard let data = try handle.read(upToCount: Int(size)), data.count == Int(size) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let payload = data.dropFirst(hashSize)
        return try payload.withUnsafeBytes { bytes in
            guard cacheDigest(bytes, at: file).elementsEqual(data.prefix(hashSize)) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return (0..<(bytes.count / stride)).map { index in
                bytes.loadUnaligned(fromByteOffset: index * stride, as: BeamMetalPoint.self)
            }
        }
    }

    static func writeCache(_ points: [BeamMetalPoint], to file: URL) throws {
        let files = FileManager.default
        let directory = file.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = points.withUnsafeBytes { bytes in
            var data = Data(capacity: SHA256.byteCount + bytes.count)
            data.append(contentsOf: cacheDigest(bytes, at: file))
            data.append(contentsOf: bytes)
            return data
        }
        try data.write(to: file, options: .atomic)

        // Keep at most 12 recent completed previews, or about 59 MiB at the point limit.
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        let dates = entries.filter { $0.pathExtension == file.pathExtension }.compactMap { entry -> (URL, Date)? in
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey]),
                  let date = values.contentModificationDate else { return nil }
            return (entry, date)
        }
        for (entry, _) in dates.sorted(by: { $0.1 > $1.1 }).dropFirst(12) {
            try? files.removeItem(at: entry)
        }
    }
}
