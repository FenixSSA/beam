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

import Foundation
import Minizip
import zlib

enum BeamZIP {
    static func write(_ paths: [URL], to destination: URL, isCancelled: () -> Bool) throws {
        guard let archive = zipOpen64(destination.path, APPEND_STATUS_CREATE) else { throw CocoaError(.fileWriteUnknown) }
        var open = true
        defer { if open { zipClose(archive, nil) } }
        var expected = [(size: UInt64, crc: UInt)]()
        expected.reserveCapacity(paths.count)
        for path in paths {
            if isCancelled() { throw CancellationError() }
            let input = try FileHandle(forReadingFrom: path)
            defer { try? input.close() }
            let size = try input.seekToEnd()
            try input.seek(toOffset: 0)
            let image = path.pathExtension == "jpg"
            guard zipOpenNewFileInZip64(archive, path.lastPathComponent, nil, nil, 0, nil, 0, nil,
                                        image ? 0 : Z_DEFLATED, image ? 0 : Z_BEST_SPEED,
                                        size >= UInt32.max ? 1 : 0) == ZIP_OK else { throw CocoaError(.fileWriteUnknown) }
            var entryOpen = true
            defer { if entryOpen { zipCloseFileInZip(archive) } }
            var crc: UInt = 0
            // Release each FileHandle read before the next chunk, even inside a job-wide pool.
            while try autoreleasepool(invoking: {
                guard let data = try input.read(upToCount: 128*1024), !data.isEmpty else { return false }
                if isCancelled() { throw CancellationError() }
                let status = data.withUnsafeBytes { bytes in
                    crc = crc32(crc, bytes.bindMemory(to: Bytef.self).baseAddress, UInt32(bytes.count))
                    return zipWriteInFileInZip(archive, bytes.baseAddress, UInt32(bytes.count))
                }
                guard status == ZIP_OK else { throw CocoaError(.fileWriteUnknown) }
                return true
            }) {}
            entryOpen = false
            guard zipCloseFileInZip(archive) == ZIP_OK else { throw CocoaError(.fileWriteUnknown) }
            expected.append((size, crc))
        }
        open = false
        guard zipClose(archive, nil) == ZIP_OK else { throw CocoaError(.fileWriteUnknown) }
        if isCancelled() { throw CancellationError() }
        try validateDirectory(of: destination, paths: paths, expected: expected, isCancelled: isCancelled)
    }

    /// Check closed archive headers against the source streams without a second
    /// decompression of the entire model. Extraction verifies the payload CRC.
    private static func validateDirectory(of file: URL, paths: [URL], expected: [(size: UInt64, crc: UInt)],
                                          isCancelled: () -> Bool) throws {
        guard let archive = unzOpen64(file.path) else { throw CocoaError(.fileReadCorruptFile) }
        defer { unzClose(archive) }
        var status = unzGoToFirstFile(archive)
        var filename = [CChar](repeating: 0, count: 256)
        for (path, entry) in zip(paths, expected) {
            if isCancelled() { throw CancellationError() }
            var info = unz_file_info64()
            guard status == UNZ_OK,
                  unzGetCurrentFileInfo64(archive, &info, &filename, UInt(filename.count), nil, 0, nil, 0) == UNZ_OK,
                  info.size_filename < filename.count, info.uncompressed_size == entry.size,
                  info.crc == entry.crc, info.compressed_size > 0, info.uncompressed_size > 0,
                  filename.prefix(Int(info.size_filename)).map({ UInt8(bitPattern: $0) }).elementsEqual(path.lastPathComponent.utf8),
                  unzOpenCurrentFile(archive) == UNZ_OK, unzCloseCurrentFile(archive) == UNZ_OK else {
                throw CocoaError(.fileReadCorruptFile)
            }
            status = unzGoToNextFile(archive)
        }
        guard status == UNZ_END_OF_LIST_OF_FILE else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// Extract only Beam model files from a cache archive. For each entry validate the
    /// name and declared length before writing, and check CRC when closing the stream.
    static func unpackModel(_ source: URL, into directory: URL, isCancelled: () -> Bool) throws {
        guard let archive = unzOpen64(source.path) else { throw CocoaError(.fileReadCorruptFile) }
        defer { unzClose(archive) }
        var status = unzGoToFirstFile(archive)
        var names = Set<String>()
        var bytes = [UInt8](repeating: 0, count: 128 * 1024)
        while status == UNZ_OK {
            if isCancelled() { throw CancellationError() }
            var info = unz_file_info64()
            var filename = [CChar](repeating: 0, count: 256)
            guard unzGetCurrentFileInfo64(archive, &info, &filename, UInt(filename.count), nil, 0, nil, 0) == UNZ_OK,
                  info.size_filename > 0, Int(info.size_filename) < filename.count else { throw CocoaError(.fileReadCorruptFile) }
            let nameBytes = filename.prefix(Int(info.size_filename)).map { UInt8(bitPattern: $0) }
            guard let name = String(bytes: nameBytes, encoding: .utf8),
                  safeModelName(name), names.insert(name).inserted,
                  unzOpenCurrentFile(archive) == UNZ_OK else { throw CocoaError(.fileReadCorruptFile) }
            do {
                let url = directory.appendingPathComponent(name)
                try Data().write(to: url, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                var remaining = UInt64(info.uncompressed_size)
                while true {
                    if isCancelled() { throw CancellationError() }
                    let count = bytes.withUnsafeMutableBytes {
                        unzReadCurrentFile(archive, $0.baseAddress, UInt32($0.count))
                    }
                    guard count >= 0, UInt64(count) <= remaining else { throw CocoaError(.fileReadCorruptFile) }
                    if count == 0 { break }
                    try handle.write(contentsOf: Data(bytes.prefix(Int(count))))
                    remaining -= UInt64(count)
                }
                guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
                try handle.close()
            } catch {
                unzCloseCurrentFile(archive)
                throw error
            }
            guard unzCloseCurrentFile(archive) == UNZ_OK else { throw CocoaError(.fileReadCorruptFile) }
            status = unzGoToNextFile(archive)
        }
        guard status == UNZ_END_OF_LIST_OF_FILE, names.contains("mesh.obj"), names.contains("mesh.mtl") else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    static func safeModelName(_ name: String) -> Bool {
        if ["mesh.obj", "mesh.mtl", "planes.json"].contains(name) { return true }
        return !name.hasPrefix(".") && name.hasSuffix(".jpg") && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
