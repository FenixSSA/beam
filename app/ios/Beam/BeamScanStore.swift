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

import Compression
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import simd

/// A versioned directory of independent RGB-D blocks. The index is the commit point.
final class BeamScanStore {
    static let pathExtension = "beamscan"
    static let compactColorPreference = "BeamCompactColor"
    static let liveBlockPublicationDelay: TimeInterval = 0.75
    private static let minimumCameraShift: Float = 0.08
    private static let minimumCameraTurnCosine: Float = cos(6 * .pi / 180)

    /// ARKit's float transform can round the affine row. Archive the exact XYZ
    /// coefficients and canonicalize only that row for the on-disk format.
    static func archivePose(_ transform: simd_float4x4,
                            archiveFromSession: simd_float4x4 = matrix_identity_float4x4) -> [Float]? {
        let (x, y, z, translation) = (archiveFromSession * transform).columns
        let tolerance: Float = 0.00001
        guard abs(x.w) <= tolerance, abs(y.w) <= tolerance, abs(z.w) <= tolerance,
              abs(translation.w - 1) <= tolerance else { return nil }
        return [x.x, x.y, x.z, 0, y.x, y.y, y.z, 0, z.x, z.y, z.z, 0,
                translation.x, translation.y, translation.z, 1]
    }

    enum StoreError: LocalizedError {
        case invalidConfiguration
        case unsupportedFormat(Int)
        case invalidIndex
        case recordingInUse
        case invalidCaptureHistory
        case lastIncludedPass
        case invalidFrame
        case damagedBlock(Int)

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration: return "Invalid Beam scan configuration."
            case let .unsupportedFormat(version): return "Beam scan format version \(version) is unsupported."
            case .invalidIndex: return "The Beam scan index is invalid."
            case .recordingInUse: return "This Beam scan is already being recorded."
            case .invalidCaptureHistory: return "The recording history is invalid."
            case .lastIncludedPass: return "Keep at least one pass in the scan."
            case .invalidFrame: return "The RGB-D frame is invalid."
            case let .damagedBlock(number): return "Beam scan block \(number) is incomplete or damaged."
            }
        }
    }

    struct Summary {
        let frameCount: Int
        let blockCount: Int
        let byteCount: Int64
        let coordinateFingerprint: String?
    }

    struct CapturePass: Identifiable {
        let blocks: Range<Int>
        let frameCount: Int
        let startDate: Date?
        let inferred: Bool
        let included: Bool

        var id: Int { blocks.lowerBound }
    }

    private struct CaptureHistory: Codable, Equatable {
        struct Start: Codable, Equatable {
            let block: Int
            let date: Date?
            let inferred: Bool
        }

        static let fileName = "capture-history.json"
        let version: Int
        var starts: [Start]
        var excluded: [Int]

        static func read(from archive: URL, blockCount: Int) throws -> CaptureHistory {
            let file = archive.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: file.path) else {
                return CaptureHistory(version: 1, starts: [], excluded: [])
            }
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                  (1...maximumIndexBytes).contains(attributes.fileSize ?? 0) else { throw StoreError.invalidCaptureHistory }
            let history = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            let blocks = history.starts.map(\.block)
            let exclusions = Set(history.excluded)
            guard history.version == 1, blocks == Array(Set(blocks)).sorted(),
                  blocks.allSatisfy({ (0...blockCount).contains($0) }),
                  history.starts.allSatisfy({ $0.date?.timeIntervalSince1970.isFinite != false }),
                  exclusions.count == history.excluded.count, exclusions.isSubset(of: Set(blocks)),
                  exclusions.allSatisfy({ $0 < blockCount }) else { throw StoreError.invalidCaptureHistory }
            return history
        }

        func write(to archive: URL) throws {
            let data = try JSONEncoder().encode(self)
            guard data.count <= maximumIndexBytes else { throw StoreError.invalidCaptureHistory }
            try data.write(to: archive.appendingPathComponent(Self.fileName), options: .atomic)
        }

        func excludedRanges(blockCount: Int) -> [Range<Int>] {
            let excluded = Set(excluded)
            return starts.indices.compactMap { i in
                let first = starts[i].block
                let end = i + 1 < starts.count ? starts[i + 1].block : blockCount
                return excluded.contains(first) ? first..<end : nil
            }
        }
    }

    struct Metadata: Codable {
        fileprivate(set) var timestamp: TimeInterval
        /// Matrices are column-major. Intrinsics are measured in color image pixels.
        private(set) var cameraToWorld: [Float]
        let intrinsics: [Float]
        let colorWidth: Int
        let colorHeight: Int
        let colorFormat: OSType
        let yCbCrMatrix: String?
        let colorPrimaries: String?
        let transferFunction: String?
        let depthWidth: Int
        let depthHeight: Int
        let hasConfidence: Bool

        fileprivate func layout() throws -> PixelLayout {
            let dimensions = [colorWidth, colorHeight, depthWidth, depthHeight]
            guard timestamp.isFinite, timestamp >= 0,
                  dimensions.allSatisfy({ (1...8192).contains($0) }),
                  colorWidth.isMultiple(of: 2), colorHeight.isMultiple(of: 2),
                  colorFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                    colorFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  cameraToWorld.count == 16, cameraToWorld.allSatisfy(\.isFinite),
                  cameraToWorld[3] == 0, cameraToWorld[7] == 0, cameraToWorld[11] == 0, cameraToWorld[15] == 1,
                  intrinsics.count == 9, intrinsics.allSatisfy(\.isFinite),
                  intrinsics[0] > 0, intrinsics[4] > 0 else {
                throw StoreError.invalidFrame
            }
            let layout = PixelLayout(luma: colorWidth * colorHeight, depth: depthWidth * depthHeight,
                                     hasConfidence: hasConfidence)
            guard layout.byteCount <= maximumPixelBytes else { throw StoreError.invalidFrame }
            return layout
        }

        func withCameraPose(_ pose: simd_float4x4?) -> Self {
            guard let pose, let values = BeamScanStore.archivePose(pose) else { return self }
            var metadata = self
            metadata.cameraToWorld = values
            return metadata
        }

        private func column(_ i: Int) -> SIMD4<Float> {
            SIMD4(cameraToWorld[i], cameraToWorld[i + 1], cameraToWorld[i + 2], cameraToWorld[i + 3])
        }

        var geometry: BeamLiDARGeometry {
            let pose = simd_float4x4(columns: (column(0), column(4), column(8), column(12)))
            let calibration = simd_float3x3(columns: (
                SIMD3(intrinsics[0], intrinsics[1], intrinsics[2]),
                SIMD3(intrinsics[3], intrinsics[4], intrinsics[5]),
                SIMD3(intrinsics[6], intrinsics[7], intrinsics[8])
            ))
            return BeamLiDARGeometry(intrinsics: calibration, imageSize: SIMD2(colorWidth, colorHeight),
                                     depthSize: SIMD2(depthWidth, depthHeight), cameraToWorld: pose)
        }
    }

    fileprivate struct PixelLayout {
        let luma: Int
        let depth: Int
        let hasConfidence: Bool

        var chroma: Int { luma / 2 }
        var colorBytes: Int { luma + chroma }
        var depthBytes: Int { depth * MemoryLayout<Float>.stride }
        var geometryBytes: Int { depthBytes + (hasConfidence ? depth : 0) }
        var byteCount: Int { colorBytes + geometryBytes }

        func depthPixels(at base: UnsafeRawPointer, metadata: Metadata) -> BeamDepthPixels {
            let stride = metadata.depthWidth * MemoryLayout<Float>.stride
            let samples = BeamPixelPlane(address: base, rowBytes: stride, widthBytes: stride,
                                         height: metadata.depthHeight)
            let confidence = hasConfidence
                ? BeamPixelPlane(address: base.advanced(by: depthBytes), rowBytes: metadata.depthWidth,
                                 widthBytes: metadata.depthWidth, height: metadata.depthHeight)
                : nil
            return BeamDepthPixels(samples: samples, confidence: confidence)
        }
    }

    struct Frame {
        let metadata: Metadata
        /// Packed Y, interleaved CbCr, optical-axis Float32 (LE) depth, optional UInt8 confidence.
        let packedPixels: Data
        private let layout: PixelLayout

        init(metadata: Metadata, packedPixels: Data) throws {
            let layout = try metadata.layout()
            guard packedPixels.count == layout.byteCount else { throw StoreError.invalidFrame }
            self.metadata = metadata
            self.packedPixels = packedPixels
            self.layout = layout
        }

        struct DepthSample {
            let metadata: Metadata
            fileprivate let layout: PixelLayout
            fileprivate let bytes: Data

            func withPixels<Result>(_ body: (BeamDepthPixels) -> Result) -> Result {
                bytes.withUnsafeBytes { body(layout.depthPixels(at: $0.baseAddress!, metadata: metadata)) }
            }
        }

        func copyDepth() -> DepthSample {
            let bytes = packedPixels.withUnsafeBytes {
                Data(bytes: $0.baseAddress!.advanced(by: layout.colorBytes), count: layout.geometryBytes)
            }
            return DepthSample(metadata: metadata, layout: layout, bytes: bytes)
        }

        func withPixels<Result>(_ body: (BeamCameraPixels, BeamDepthPixels) throws -> Result) rethrows -> Result {
            try packedPixels.withUnsafeBytes { bytes in
                // A validated frame always contains all three mandatory nonempty planes.
                let base = bytes.baseAddress!
                let luma = BeamPixelPlane(address: base, rowBytes: metadata.colorWidth,
                                          widthBytes: metadata.colorWidth, height: metadata.colorHeight)
                let chroma = BeamPixelPlane(address: base.advanced(by: layout.luma), rowBytes: metadata.colorWidth,
                                            widthBytes: metadata.colorWidth, height: metadata.colorHeight / 2)
                let color = BeamCameraPixels(luma: luma, chroma: chroma, width: metadata.colorWidth,
                                             height: metadata.colorHeight, format: metadata.colorFormat)
                return try body(color, layout.depthPixels(at: base.advanced(by: layout.colorBytes), metadata: metadata))
            }
        }

        func makePointCloud(filter: BeamDepthFilter = BeamDepthFilter()) -> [BeamMetalPoint] {
            withPixels { color, depth in
                depth.makePointCloud(geometry: metadata.geometry, color: color, filter: filter)
            }
        }
    }

    fileprivate struct Block: Codable {
        let frames: Int
        let bytes: Int64

        var isValid: Bool {
            (1...maximumFramesPerBlock).contains(frames) &&
                bytes > 0 && bytes <= Int64(frames * (maximumPixelBytes + maximumMetadataBytes + headerBytes))
        }
    }

    fileprivate struct Index: Codable {
        static let losslessVersion = 2
        static let compactVersion = 3
        static let supportedVersions = 1...compactVersion
        static let units = "meters"
        static let coordinateSystem = "ARKit right-handed gravity-aligned world; camera x right, y up, -z forward"
        static let timestampClock = "ARFrame.timestamp, monotonic seconds"
        static let matrixOrder = "column-major"
        static let depthEncoding = "float32-little-endian optical-axis meters"

        let version: Int
        let units: String
        let coordinateSystem: String
        let timestampClock: String
        let matrixOrder: String
        let depthEncoding: String
        let createdAtUnixSeconds: TimeInterval
        var blocks: [Block]
        /// Stable annotation identity. Older recordings acquire it on the next publication.
        var coordinateFingerprint: String?

        init(compactColor: Bool) {
            version = compactColor ? Self.compactVersion : Self.losslessVersion
            units = Self.units
            coordinateSystem = Self.coordinateSystem
            timestampClock = Self.timestampClock
            matrixOrder = Self.matrixOrder
            depthEncoding = Self.depthEncoding
            createdAtUnixSeconds = Date().timeIntervalSince1970
            blocks = []
        }

        func validate() throws {
            guard Self.supportedVersions.contains(version) else { throw StoreError.unsupportedFormat(version) }
            guard units == Self.units, coordinateSystem == Self.coordinateSystem,
                  timestampClock == Self.timestampClock, matrixOrder == Self.matrixOrder,
                  depthEncoding == Self.depthEncoding, createdAtUnixSeconds.isFinite,
                  blocks.allSatisfy(\.isValid) else { throw StoreError.invalidIndex }
            if let coordinateFingerprint {
                guard coordinateFingerprint.utf8.count == 64,
                      coordinateFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw StoreError.invalidIndex
                }
            }
        }

        var summary: Summary {
            Summary(frameCount: blocks.reduce(0) { $0 + $1.frames }, blockCount: blocks.count,
                    byteCount: blocks.reduce(0) { $0 + $1.bytes }, coordinateFingerprint: coordinateFingerprint)
        }
    }

    private enum PixelEncoding: UInt32 {
        case raw = 0
        case lzfse = 1
        case verticalLZFSE = 2
        case heif = 3

        var minimumVersion: Int {
            switch self {
            case .raw, .lzfse: return 1
            case .verticalLZFSE: return 2
            case .heif: return 3
            }
        }
    }

    // One frame is a little-endian metadata length, payload length, and encoding ID,
    // followed by UTF-8 JSON metadata and the binary pixel payload.
    private static let headerBytes = 3 * MemoryLayout<UInt32>.stride
    private static let maximumIndexBytes = 16 * 1024 * 1024
    private static let maximumMetadataBytes = 8 * 1024
    private static let maximumPixelBytes = 32 * 1024 * 1024
    private static let maximumFramesPerBlock = 64

    /// Optional photo attachments keep their own format version without changing RGB-D blocks.
    struct DetailPhoto: Codable {
        static let maximumBytes = 32 * 1024 * 1024
        private static let fileExtension = "beamphoto"

        struct Pair: Codable {
            struct Image: Codable {
                let timestamp: TimeInterval
                let width: Int
                let height: Int
                let intrinsics: [Float]?
                let heic: Data

                fileprivate var isValid: Bool {
                    timestamp.isFinite && timestamp >= 0 && (1...8192).contains(width) && (1...8192).contains(height)
                        && (intrinsics.map { $0.count == 9 && $0.allSatisfy(\.isFinite) && $0[0] > 0 && $0[4] > 0 } ?? true)
                        && !heic.isEmpty
                }
            }

            let wide: Image
            let ultraWide: Image

            fileprivate var isValid: Bool {
                wide.isValid && ultraWide.isValid && abs(wide.timestamp - ultraWide.timestamp) <= 0.04
            }
        }

        private(set) var version = 1
        let timestamp: TimeInterval
        let cameraToWorld: [Float]
        let intrinsics: [Float]
        let heic: Data

        private(set) var pair: Pair?

        func withPair(_ pair: Pair) -> Self {
            var updated = self
            updated.version = 2
            updated.pair = pair
            return updated
        }

        private var isValid: Bool {
            ((version == 1 && pair == nil) || (version == 2 && pair?.isValid == true)) && timestamp.isFinite && timestamp >= 0
                && cameraToWorld.count == 16 && cameraToWorld.allSatisfy(\.isFinite)
                && intrinsics.count == 9 && intrinsics.allSatisfy(\.isFinite)
                && intrinsics[0] > 0 && intrinsics[4] > 0
                && !heic.isEmpty && heic.count + (pair?.wide.heic.count ?? 0) + (pair?.ultraWide.heic.count ?? 0) < Self.maximumBytes
        }

        @discardableResult
        func save(in scan: URL, replacing existing: URL? = nil) throws -> URL {
            guard isValid else { throw CocoaError(.fileWriteUnknown) }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(self)
            guard data.count <= Self.maximumBytes else { throw CocoaError(.fileWriteUnknown) }
            let name = String(format: "detail-%020.0f-", Date().timeIntervalSince1970 * 1_000_000)
            if let existing, existing.deletingLastPathComponent().standardizedFileURL.path != scan.standardizedFileURL.path { throw CocoaError(.fileWriteUnknown) }
            let file = existing ?? scan.appendingPathComponent(name + UUID().uuidString).appendingPathExtension(Self.fileExtension)
            try data.write(to: file, options: .atomic)
            return file
        }

        private static let fileKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]

        private static func isAttachment(_ file: URL) -> Bool {
            guard file.pathExtension == fileExtension, file.lastPathComponent.hasPrefix("detail-"),
                  let info = try? file.resourceValues(forKeys: fileKeys),
                  info.isRegularFile == true, info.isSymbolicLink == false,
                  let size = info.fileSize else { return false }
            return (1...maximumBytes).contains(size)
        }

        static func files(in scan: URL) -> [URL] {
            let entries = try? FileManager.default.contentsOfDirectory(at: scan, includingPropertiesForKeys: Array(fileKeys),
                                                                       options: .skipsHiddenFiles)
            return (entries ?? []).filter(isAttachment).sorted { $0.lastPathComponent > $1.lastPathComponent }
        }

        static func read(_ file: URL) throws -> Self {
            guard isAttachment(file) else { throw CocoaError(.fileReadCorruptFile) }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard data.count <= maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
            let photo = try PropertyListDecoder().decode(Self.self, from: data)
            guard photo.isValid else { throw CocoaError(.fileReadCorruptFile) }
            return photo
        }
    }

    final class Reader {
        let url: URL
        fileprivate let index: Index
        private let indexBytes: Data
        private let history: CaptureHistory
        private let blocks: [Int]
        let selectionKey: String?
        let isHistoryPreview: Bool
        let summary: Summary
        var originalSummary: Summary { index.summary }
        var committedIndexBytes: Data { indexBytes }
        var archiveVersion: Int { index.version }
        var includesLastPass: Bool { blocks.last == index.blocks.indices.last }
        private static let colorCodec = BeamHEIFColorCodec()

        var captureDate: Date { Date(timeIntervalSince1970: index.createdAtUnixSeconds) }
        var coordinateFingerprint: String? { index.coordinateFingerprint }

        fileprivate var coordinateFingerprintForAppend: String {
            index.coordinateFingerprint ?? SHA256.hash(data: indexBytes).map { String(format: "%02x", $0) }.joined()
        }

        private static func readIndexBytes(at url: URL) throws -> Data {
            let manifest = BeamScanStore.indexURL(in: url)
            let attributes = try manifest.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard attributes.isSymbolicLink == false, attributes.isRegularFile == true else { throw StoreError.invalidIndex }
            let file = try FileHandle(forReadingFrom: manifest)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            guard (1...UInt64(maximumIndexBytes)).contains(size) else { throw StoreError.invalidIndex }
            try file.seek(toOffset: 0)
            guard let data = try file.read(upToCount: Int(size)), data.count == Int(size) else {
                throw StoreError.invalidIndex
            }
            return data
        }

        convenience init(url: URL) throws {
            let data = try Self.readIndexBytes(at: url)
            // Read the version first so a future index with different fields gives a version error.
            struct Version: Decodable { let version: Int }
            let decoder = JSONDecoder()
            let version = try decoder.decode(Version.self, from: data).version
            guard Index.supportedVersions.contains(version) else { throw StoreError.unsupportedFormat(version) }
            let index = try decoder.decode(Index.self, from: data)
            try index.validate()
            let history = try CaptureHistory.read(from: url, blockCount: index.blocks.count)
            try self.init(url: url, index: index, indexBytes: data, history: history)
        }

        private init(url: URL, index: Index, indexBytes: Data, history: CaptureHistory,
                     preview: Range<Int>? = nil) throws {
            self.url = url
            self.index = index
            self.indexBytes = indexBytes
            self.history = history
            isHistoryPreview = preview != nil
            let excluded = history.excludedRanges(blockCount: index.blocks.count)
            if let preview {
                guard preview.lowerBound >= 0, preview.upperBound <= index.blocks.count, !preview.isEmpty else {
                    throw StoreError.invalidCaptureHistory
                }
                blocks = Array(preview)
                selectionKey = "preview-\(preview.lowerBound)-\(preview.upperBound)"
            } else if excluded.isEmpty {
                blocks = Array(index.blocks.indices)
                selectionKey = nil
            } else {
                var included: [Int] = []
                var next = 0
                for range in excluded {
                    included.append(contentsOf: next..<range.lowerBound)
                    next = range.upperBound
                }
                included.append(contentsOf: next..<index.blocks.count)
                guard !included.isEmpty else { throw StoreError.lastIncludedPass }
                blocks = included
                let identity = excluded.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ",")
                selectionKey = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            summary = Summary(frameCount: blocks.reduce(0) { $0 + index.blocks[$1].frames },
                              blockCount: blocks.count, byteCount: blocks.reduce(0) { $0 + index.blocks[$1].bytes },
                              coordinateFingerprint: index.coordinateFingerprint)
        }

        func previewing(_ range: Range<Int>? = nil) throws -> Reader {
            try Reader(url: url, index: index, indexBytes: indexBytes, history: history,
                       preview: range ?? index.blocks.indices)
        }

        func capturePasses(while shouldContinue: () -> Bool = { true }) throws -> [CapturePass] {
            guard !index.blocks.isEmpty else { return [] }
            let end = index.blocks.count
            let legacyEnd = history.starts.first?.block ?? end
            var starts: [CaptureHistory.Start] = []
            if legacyEnd > 0 {
                starts = [.init(block: 0, date: captureDate, inferred: true)]
                var firstTime: TimeInterval?
                var previousTime: TimeInterval?
                var previousBlock: Int?
                // Old archives have no recording boundary. Long pauses at block joins are only estimates.
                try forEachPayload(in: 0..<legacyEnd, while: shouldContinue) { header, _, block in
                    let time = header.metadata.timestamp
                    if firstTime == nil { firstTime = time }
                    if let firstTime, let previousTime, previousBlock != block, time - previousTime >= 15 {
                        starts.append(.init(block: block, date: captureDate.addingTimeInterval(time - firstTime),
                                            inferred: true))
                    }
                    previousTime = time
                    previousBlock = block
                }
            }
            starts += history.starts.filter { $0.block < end }
            let excluded = Set(history.excluded)
            return starts.enumerated().map { i, start in
                let range = start.block..<(i + 1 < starts.count ? starts[i + 1].block : end)
                return CapturePass(blocks: range, frameCount: index.blocks[range].reduce(0) { $0 + $1.frames },
                                   startDate: start.date, inferred: start.inferred, included: !excluded.contains(start.block))
            }
        }

        static func setPass(_ id: Int, included: Bool, at url: URL) throws -> Reader {
            guard let lock = try BeamScanStore.lockDirectory(at: url) else { throw StoreError.recordingInUse }
            defer { try? lock.close() }
            let reader = try Reader(url: url)
            let passes = try reader.capturePasses()
            guard let pass = passes.first(where: { $0.id == id }) else { throw StoreError.invalidCaptureHistory }
            guard pass.included != included else { return reader }
            guard included || passes.filter(\.included).count > 1 else { throw StoreError.lastIncludedPass }
            var history = reader.history
            history.starts = passes.map { .init(block: $0.id, date: $0.startDate, inferred: $0.inferred) }
                + history.starts.filter { $0.block == reader.index.blocks.count }
            var exclusions = Set(history.excluded)
            if included { exclusions.remove(id) } else { exclusions.insert(id) }
            history.excluded = exclusions.sorted()
            let updated = try Reader(url: url, index: reader.index, indexBytes: reader.indexBytes, history: history)
            try history.write(to: url)
            return updated
        }

        fileprivate func beginCapturePass() throws {
            var updated = history
            let first = index.blocks.count
            // Persist before publishing frames so interrupted recordings still have their boundary.
            updated.starts.removeAll { $0.block == first }
            updated.starts.append(.init(block: first, date: Date(), inferred: false))
            try updated.write(to: url)
        }

        /// Identify the committed frames without reading or decoding their payloads.
        func overviewFingerprint(while shouldContinue: () -> Bool) -> SHA256.Digest? {
            var digest = SHA256()
            digest.update(data: indexBytes)
            // Pass boundaries can change without a change to the RGB-D index.
            for start in history.starts {
                digest.update(data: Data("/pass/\(start.block)/\(start.inferred)".utf8))
            }
            if let selectionKey { digest.update(data: Data(selectionKey.utf8)) }
            for number in blocks {
                guard shouldContinue() else { return nil }
                let block = index.blocks[number]
                var attributes = stat()
                let path = BeamScanStore.blockURL(number, in: url).path
                guard lstat(path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
                      attributes.st_size == block.bytes else { return nil }
                // Change time also detects in-place edits that restore the modification date.
                let values = [UInt64(UInt32(bitPattern: attributes.st_dev)), attributes.st_ino,
                              UInt64(bitPattern: Int64(attributes.st_ctimespec.tv_sec)),
                              UInt64(attributes.st_ctimespec.tv_nsec)].map(\.littleEndian)
                values.withUnsafeBytes { digest.update(bufferPointer: $0) }
            }
            // A Reader keeps the pass selection it opened with. Reject an in-flight
            // result after a pass is changed or appended, including on cache hits.
            // Checking the manifest and history preserves a preview's exact range.
            guard shouldContinue(), (try? Self.readIndexBytes(at: url)) == indexBytes,
                  (try? CaptureHistory.read(from: url, blockCount: index.blocks.count)) == history else { return nil }
            return digest.finalize()
        }

        /// Called only for recordings in Beam's own library. Ordinary readers and imports are read-only.
        static func recoveringLocalRecording(at url: URL, beforeReplacingIndex: (() throws -> Void)? = nil) throws -> Reader {
            let snapshot = try Reader(url: url)
            guard snapshot.interruptedBlock != nil else { return snapshot }
            guard let lock = try BeamScanStore.lockDirectory(at: url) else { return snapshot }
            defer { try? lock.close() }
            // A writer or another recovery may have published the block before we acquired the lock.
            return try Reader(url: url).recoverInterruptedTail(beforeReplacingIndex: beforeReplacingIndex)
        }

        private var unpublishedFiles: [URL] {
            // A crash after moving pending into place leaves the next numbered block.
            [BeamScanStore.blockURL(index.blocks.count, in: url), BeamScanStore.partialURL(in: url)].filter {
                FileManager.default.fileExists(atPath: $0.path)
            }
        }

        private var interruptedBlock: URL? { unpublishedFiles.first }

        /// Its caller owns the recording directory lock.
        fileprivate func recoverInterruptedTail(beforeReplacingIndex: (() throws -> Void)? = nil) throws -> Reader {
            let files = unpublishedFiles
            guard !files.isEmpty else { return self }
            let marker = TailIdentity.url(in: url)
            // Existing recordings predate the local marker. Preserve their recovery path.
            guard FileManager.default.fileExists(atPath: marker.path) else {
                return try publishValidPrefix(of: files[0], beforeReplacingIndex: beforeReplacingIndex)
            }
            let data = try Data(contentsOf: marker)
            let identity = try? JSONDecoder().decode(TailIdentity.self, from: data)
            var owned: URL?
            for candidate in files {
                let attributes = try FileManager.default.attributesOfItem(atPath: candidate.path)
                if let identity, identity.version == 1, identity.ordinal == index.blocks.count,
                   identity.archive == coordinateFingerprintForAppend,
                   attributes[.type] as? FileAttributeType == .typeRegular,
                   (attributes[.systemFileNumber] as? NSNumber)?.uint64Value == identity.fileNumber {
                    owned = candidate
                } else {
                    try setAside(candidate)
                }
            }
            guard let owned else { return self }
            return try publishValidPrefix(of: owned, beforeReplacingIndex: beforeReplacingIndex)
        }

        private func setAside(_ source: URL) throws {
            let destination = url.appendingPathComponent(".interrupted-\(UUID().uuidString).rgbd")
            try FileManager.default.moveItem(at: source, to: destination)
        }

        /// Reserve the next block path without destroying unreadable or redundant unpublished bytes.
        fileprivate func setAsideUnpublishedFiles() throws {
            for source in unpublishedFiles { try setAside(source) }
        }

        fileprivate func lastTimestamp() throws -> TimeInterval? {
            guard let last = index.blocks.indices.last else { return nil }
            var timestamp: TimeInterval?
            try forEachPayload(in: last..<(last + 1), while: { true }) { header, _, _ in
                timestamp = header.metadata.timestamp
            }
            return timestamp
        }

        private func publishValidPrefix(of source: URL, beforeReplacingIndex: (() throws -> Void)?) throws -> Reader {
            let number = index.blocks.count
            let fd = open(source.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw StoreError.damagedBlock(number)
            }
            var previousTimestamp: TimeInterval?
            if number > 0 {
                try readPhysicalBlock(number - 1) { previousTimestamp = $0.metadata.timestamp }
            }

            let decoder = JSONDecoder()
            var frames = 0
            var bytes: UInt64 = 0
            while frames < maximumFramesPerBlock, bytes < UInt64(info.st_size) {
                let timestamp: TimeInterval
                do {
                    timestamp = try autoreleasepool {
                        try Self.readFrame(from: handle, block: number, version: index.version, decoder: decoder).metadata.timestamp
                    }
                } catch is StoreError { break }
                catch is DecodingError { break }
                guard previousTimestamp.map({ timestamp > $0 }) ?? true else { break }
                previousTimestamp = timestamp
                bytes = try handle.offset()
                frames += 1
            }
            guard frames > 0 else { return self }
            try beforeReplacingIndex?()

            let destination = BeamScanStore.blockURL(number, in: url)
            if source != destination { try FileManager.default.moveItem(at: source, to: destination) }
            // Only the unpublished file changes. If recovery stops here, the next attempt finds it by number.
            if bytes < UInt64(info.st_size) { try handle.truncate(atOffset: bytes) }
            try handle.synchronize()
            var next = index
            next.coordinateFingerprint = coordinateFingerprintForAppend
            next.blocks.append(Block(frames: frames, bytes: Int64(bytes)))
            try BeamScanStore.writeIndex(next, in: url)
            return try Reader(url: url)
        }

        /// Streams only the blocks published at open time, with at most one decoded frame per iteration.
        func forEachFrame(while shouldContinue: () -> Bool = { true }, _ body: (Frame) throws -> Void) throws {
            var previousTimestamp: TimeInterval?
            for number in blocks {
                guard shouldContinue() else { return }
                try readPhysicalBlock(number, while: shouldContinue) { frame in
                    guard previousTimestamp.map({ frame.metadata.timestamp > $0 }) ?? true else {
                        throw StoreError.damagedBlock(number)
                    }
                    previousTimestamp = frame.metadata.timestamp
                    try body(frame)
                }
            }
        }

        /// Select from metadata before decoding a complete RGB-D frame.
        func forEachSelectedFrame(while shouldContinue: () -> Bool, selecting: (Metadata) -> Bool,
                                  _ body: (Frame) throws -> Void) throws {
            try forEachPayload(while: shouldContinue) { header, handle, block in
                guard selecting(header.metadata) else { return }
                try autoreleasepool { try body(Self.readFrame(header, from: handle, block: block)) }
            }
        }

        func fileURL(forBlock number: Int) -> URL? {
            guard blocks.indices.contains(number) else { return nil }
            return BeamScanStore.blockURL(blocks[number], in: url)
        }

        /// Offset in the selected trajectory, including every frame before depth or photo filtering.
        func firstFrameIndex(inSelectedBlock number: Int) throws -> Int {
            guard blocks.indices.contains(number) else { throw StoreError.damagedBlock(number) }
            return blocks.prefix(number).reduce(0) { $0 + index.blocks[$1].frames }
        }

        /// Accesses the requested indexed block directly. Earlier blocks do not need to be loaded.
        func readBlock(_ number: Int, while shouldContinue: () -> Bool = { true },
                       _ body: (Frame) throws -> Void) throws {
            guard blocks.indices.contains(number) else { throw StoreError.damagedBlock(number) }
            try readPhysicalBlock(blocks[number], while: shouldContinue, body)
        }

        /// The photo history follows all committed frames in capture order, regardless of the geometry selection.
        func readPhotoFrame(at position: Int) throws -> Frame {
            var frame = position
            for (number, block) in index.blocks.enumerated() {
                if frame < block.frames { return try readPhysicalFrame(number, at: frame, while: { true }) }
                frame -= block.frames
            }
            throw StoreError.invalidFrame
        }

        /// Decode a single RGB-D payload for a visible detail tile. Other
        /// frames in this block are bypassed using the validated byte lengths.
        func readFrame(inSelectedBlock selected: Int, at frame: Int, while shouldContinue: () -> Bool) throws -> Frame {
            guard blocks.indices.contains(selected) else { throw StoreError.damagedBlock(selected) }
            return try readPhysicalFrame(blocks[selected], at: frame, while: shouldContinue)
        }

        private func readPhysicalFrame(_ number: Int, at frame: Int, while shouldContinue: () -> Bool) throws -> Frame {
            let block = index.blocks[number]
            guard (0..<block.frames).contains(frame) else { throw StoreError.invalidFrame }
            guard shouldContinue() else { throw CancellationError() }
            let handle = try FileHandle(forReadingFrom: BeamScanStore.blockURL(number, in: url))
            defer { try? handle.close() }
            guard try handle.seekToEnd() == UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
            try handle.seek(toOffset: 0)
            let decoder = JSONDecoder()
            for indexInBlock in 0...frame {
                guard shouldContinue() else { throw CancellationError() }
                let header = try Self.readFrameHeader(from: handle, block: number, version: index.version, decoder: decoder)
                let next = try handle.offset() + UInt64(header.payloadCount)
                guard next <= UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
                if indexInBlock == frame {
                    let result = try Self.readFrame(header, from: handle, block: number)
                    guard shouldContinue() else { throw CancellationError() }
                    return result
                }
                try handle.seek(toOffset: next)
            }
            throw StoreError.invalidFrame
        }

        private func readPhysicalBlock(_ number: Int, while shouldContinue: () -> Bool = { true },
                                       _ body: (Frame) throws -> Void) throws {
            guard index.blocks.indices.contains(number) else { throw StoreError.damagedBlock(number) }
            guard shouldContinue() else { return }
            let block = index.blocks[number]
            let handle = try FileHandle(forReadingFrom: BeamScanStore.blockURL(number, in: url))
            defer { try? handle.close() }
            guard try handle.seekToEnd() == UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
            try handle.seek(toOffset: 0)
            let decoder = JSONDecoder()
            var previousTimestamp: TimeInterval?
            for _ in 0..<block.frames {
                guard shouldContinue() else { return }
                let frame = try autoreleasepool {
                    try Self.readFrame(from: handle, block: number, version: index.version, decoder: decoder)
                }
                guard previousTimestamp.map({ frame.metadata.timestamp > $0 }) ?? true else {
                    throw StoreError.damagedBlock(number)
                }
                previousTimestamp = frame.metadata.timestamp
                try body(frame)
            }
            guard try handle.offset() == UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
        }

        /// Streams archived camera positions without decoding RGB or depth.
        func forEachPose(while shouldContinue: () -> Bool, _ visit: (TimeInterval, SIMD3<Float>) -> Void) throws {
            try forEachMetadata(while: shouldContinue) { metadata in
                let translation = metadata.cameraToWorld
                visit(metadata.timestamp, SIMD3(translation[12], translation[13], translation[14]))
            }
        }

        /// Traverses the active passes and validates frame headers without decoding pixel payloads.
        func forEachMetadata(while shouldContinue: () -> Bool, _ visit: (Metadata) throws -> Void) throws {
            try forEachPayload(while: shouldContinue) { header, _, _ in
                try visit(header.metadata)
            }
        }

        /// A selected block's offset can change with the pass filter. Keep the
        /// original block and within-block frame number for durable references.
        func forEachLocatedMetadata(while shouldContinue: () -> Bool,
                                    _ visit: (Int, Int, Int, Metadata) throws -> Void) throws {
            var selected = -1, previous = -1, ordinal = 0
            try forEachPayload(while: shouldContinue) { header, _, physical in
                if previous != physical {
                    selected += 1
                    previous = physical
                    ordinal = 0
                }
                try visit(selected, physical, ordinal, header.metadata)
                ordinal += 1
            }
        }

        /// Seek straight to a selected block, reading only requested depth payloads.
        func readDepthBlock(_ selected: Int, while shouldContinue: () -> Bool,
                            selecting: (Int) -> Bool,
                            _ visit: (Int, Metadata, BeamDepthPixels) throws -> Void) throws {
            guard blocks.indices.contains(selected) else { throw StoreError.damagedBlock(selected) }
            let physical = blocks[selected]
            var ordinal = 0
            try forEachDepthFrame(in: physical..<(physical + 1), while: shouldContinue, selecting: { metadata in
                defer { ordinal += 1 }
                return selecting(ordinal) ? (ordinal, metadata) : nil
            }) { entry, pixels in
                try visit(entry.0, entry.1, pixels)
            }
        }

        /// The selector can discard a frame from its metadata before any pixel read.
        /// BeamDepthPixels is borrowed for the duration of visit.
        func forEachDepthFrame<Selection>(while shouldContinue: () -> Bool, selecting: (Metadata) -> Selection?,
                                         _ visit: (Selection, BeamDepthPixels) throws -> Void) throws {
            try forEachDepthFrame(in: nil, while: shouldContinue, selecting: selecting, visit)
        }

        private func forEachDepthFrame<Selection>(in range: Range<Int>?, while shouldContinue: () -> Bool,
                                                 selecting: (Metadata) -> Selection?,
                                                 _ visit: (Selection, BeamDepthPixels) throws -> Void) throws {
            try forEachPayload(in: range, while: shouldContinue) { header, handle, block in
                guard let selection = selecting(header.metadata) else { return }
                try autoreleasepool {
                    let layout = header.layout
                    let geometry: Data
                    switch header.encoding {
                    case .heif:
                        let prefixLength = MemoryLayout<UInt32>.size
                        guard header.payloadCount > prefixLength else { throw StoreError.damagedBlock(block) }
                        let prefix = try Self.read(prefixLength, from: handle, block: block)
                        let colorEnd = try Self.compactColorEnd(prefix, payloadCount: header.payloadCount,
                                                               layout: layout, block: block)
                        try handle.seek(toOffset: handle.offset() + UInt64(colorEnd - prefix.count))
                        let stored = try Self.read(header.payloadCount - colorEnd, from: handle, block: block)
                        geometry = try Self.decodeGeometry(stored, layout: layout, block: block)
                    case .raw:
                        try handle.seek(toOffset: handle.offset() + UInt64(layout.colorBytes))
                        geometry = try Self.read(layout.geometryBytes, from: handle, block: block)
                    case .lzfse, .verticalLZFSE:
                        let stored = try Self.read(header.payloadCount, from: handle, block: block)
                        let pixels = try Self.decompress(stored, count: layout.byteCount, block: block)
                        geometry = pixels.suffix(from: layout.colorBytes)
                    }
                    try geometry.withUnsafeBytes { bytes in
                        try visit(selection, layout.depthPixels(at: bytes.baseAddress!, metadata: header.metadata))
                    }
                }
            }
        }

        private func forEachPayload(in physicalRange: Range<Int>? = nil, while shouldContinue: () -> Bool,
                                    _ visit: (FrameHeader, FileHandle, Int) throws -> Void) throws {
            let decoder = JSONDecoder()
            var timestamp: TimeInterval?
            for number in physicalRange.map(Array.init) ?? blocks {
                guard shouldContinue() else { throw CancellationError() }
                let block = index.blocks[number]
                let handle = try FileHandle(forReadingFrom: BeamScanStore.blockURL(number, in: url))
                defer { try? handle.close() }
                guard try handle.seekToEnd() == UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
                try handle.seek(toOffset: 0)
                for _ in 0..<block.frames {
                    guard shouldContinue() else { throw CancellationError() }
                    let header = try Self.readFrameHeader(from: handle, block: number, version: index.version, decoder: decoder)
                    let next = try handle.offset() + UInt64(header.payloadCount)
                    let time = header.metadata.timestamp
                    guard next <= UInt64(block.bytes), timestamp.map({ $0 < time }) ?? true else {
                        throw StoreError.damagedBlock(number)
                    }
                    timestamp = time
                    try visit(header, handle, number)
                    try handle.seek(toOffset: next)
                }
                guard try handle.offset() == UInt64(block.bytes) else { throw StoreError.damagedBlock(number) }
            }
        }

        enum CopyProgress {
            case copying(blocks: Int, total: Int)
            case validating
        }

        /// Copies and validates the committed snapshot. Staged or unindexed data never enters the copy.
        func copyCommittedScan(to destination: URL, while shouldContinue: () -> Bool = { true },
                               report: (CopyProgress) -> Void = { _ in }) throws {
            try BeamScanStore.createDirectory(destination)
            let fileManager = FileManager.default
            do {
                for number in index.blocks.indices {
                    guard shouldContinue() else { throw CancellationError() }
                    let source = BeamScanStore.blockURL(number, in: url)
                    let attributes = try source.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    guard attributes.isSymbolicLink == false, attributes.isRegularFile == true else {
                        throw StoreError.damagedBlock(number)
                    }
                    try fileManager.copyItem(at: source, to: BeamScanStore.blockURL(number, in: destination))
                    report(.copying(blocks: number + 1, total: index.blocks.count))
                }
                for photo in DetailPhoto.files(in: url) {
                    guard shouldContinue() else { throw CancellationError() }
                    try fileManager.copyItem(at: photo, to: destination.appendingPathComponent(photo.lastPathComponent))
                }
                report(.validating)
                // Annotation keys refer to the exact bytes of the index opened by this reader.
                try indexBytes.write(to: BeamScanStore.indexURL(in: destination), options: .atomic)
                if !history.starts.isEmpty { try history.write(to: destination) }
                if !index.blocks.isEmpty {
                    try Reader(url: destination).previewing().forEachFrame(while: shouldContinue) { _ in }
                }
                guard shouldContinue() else { throw CancellationError() }
            } catch {
                try? fileManager.removeItem(at: destination)
                throw error
            }
        }

        private struct FrameHeader {
            let metadata: Metadata
            let layout: PixelLayout
            let payloadCount: Int
            let encoding: PixelEncoding
        }

        private static func readFrameHeader(from handle: FileHandle, block: Int, version: Int,
                                            decoder: JSONDecoder) throws -> FrameHeader {
            let header = try read(headerBytes, from: handle, block: block)
            let (metadataCount, payloadCount, encodingID) = header.withUnsafeBytes { bytes in
                (Int(UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self))),
                 Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            }
            guard (1...maximumMetadataBytes).contains(metadataCount),
                  (1...maximumPixelBytes).contains(payloadCount),
                  let encoding = PixelEncoding(rawValue: encodingID),
                  version >= encoding.minimumVersion else {
                throw StoreError.damagedBlock(block)
            }
            let metadata = try decoder.decode(Metadata.self, from: read(metadataCount, from: handle, block: block))
            let layout = try metadata.layout()
            guard payloadCount <= layout.byteCount,
                  encoding != .raw || payloadCount == layout.byteCount else { throw StoreError.damagedBlock(block) }
            return FrameHeader(metadata: metadata, layout: layout, payloadCount: payloadCount, encoding: encoding)
        }


        private static func read(_ count: Int, from handle: FileHandle, block: Int) throws -> Data {
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw StoreError.damagedBlock(block)
            }
            return data
        }

        private static func readFrame(from handle: FileHandle, block: Int, version: Int, decoder: JSONDecoder) throws -> Frame {
            let header = try readFrameHeader(from: handle, block: block, version: version, decoder: decoder)
            return try readFrame(header, from: handle, block: block)
        }

        private static func readFrame(_ header: FrameHeader, from handle: FileHandle, block: Int) throws -> Frame {
            let metadata = header.metadata, layout = header.layout, encoding = header.encoding
            let payload = try read(header.payloadCount, from: handle, block: block)
            if encoding == .raw { return try Frame(metadata: metadata, packedPixels: payload) }

            var pixels: Data
            if encoding == .heif {
                pixels = try decodeCompact(payload, metadata: metadata, layout: layout, block: block)
            } else {
                pixels = try decompress(payload, count: layout.byteCount, block: block)
                if encoding == .verticalLZFSE { applyVerticalPredictor(to: &pixels, metadata: metadata, inverse: true) }
            }
            return try Frame(metadata: metadata, packedPixels: pixels)
        }

        private static func decodeCompact(_ payload: Data, metadata: Metadata, layout: PixelLayout,
                                          block: Int) throws -> Data {
            let prefix = MemoryLayout<UInt32>.size
            let colorEnd = try compactColorEnd(payload, payloadCount: payload.count, layout: layout, block: block)
            let geometry = try decodeGeometry(payload.suffix(from: colorEnd), layout: layout, block: block)

            var pixels = Data(count: layout.byteCount)
            pixels.withUnsafeMutableBytes { destination in
                geometry.withUnsafeBytes { source in
                    destination.baseAddress!.advanced(by: layout.colorBytes)
                        .copyMemory(from: source.baseAddress!, byteCount: geometry.count)
                }
            }
            do {
                try colorCodec.decode(payload[prefix..<colorEnd], metadata: metadata, into: &pixels)
            } catch {
                throw StoreError.damagedBlock(block)
            }
            return pixels
        }

        private static func compactColorEnd(_ bytes: Data, payloadCount: Int, layout: PixelLayout,
                                            block: Int) throws -> Int {
            let prefix = MemoryLayout<UInt32>.size
            guard bytes.count >= prefix else { throw StoreError.damagedBlock(block) }
            let colorCount = bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            let end = prefix + colorCount
            guard colorCount > 0, colorCount <= layout.colorBytes, end < payloadCount,
                  payloadCount - end <= layout.geometryBytes else { throw StoreError.damagedBlock(block) }
            return end
        }

        private static func decodeGeometry(_ stored: Data, layout: PixelLayout, block: Int) throws -> Data {
            if stored.count == layout.geometryBytes { return stored }
            return try decompress(stored, count: layout.geometryBytes, block: block)
        }

        private static func decompress(_ payload: Data, count: Int, block: Int) throws -> Data {
            // A spare byte distinguishes exact output from a decoder that fills its buffer.
            var pixels = Data(count: count + 1)
            let result = pixels.withUnsafeMutableBytes { destination in
                payload.withUnsafeBytes { source in
                    compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                                              source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                              nil, COMPRESSION_LZFSE)
                }
            }
            guard result == count else { throw StoreError.damagedBlock(block) }
            pixels.count = result
            return pixels
        }
    }

    let url: URL
    private let writerQueue: DispatchQueue
    private let framesPerBlock: Int
    private let publishFirstFrame: Bool
    private let maximumBlockDelay: TimeInterval?
    private let maximumPendingFrames: Int
    private let minimumFrameInterval: TimeInterval
    enum WriteEvent {
        case appended(Frame)
        case published(Summary)
    }

    typealias Diagnostics = (String, [String: Any]) -> Void
    private let diagnostics: Diagnostics?
    private var traceTime: TimeInterval { diagnostics == nil ? 0 : ProcessInfo.processInfo.systemUptime }
    var queuedFrames: Int { admissionLock.withLock { pendingFrames } }

    private let onWriteEvent: ((WriteEvent) -> Void)?
    private let onWriteFailure: ((Error) -> Void)?
    private let admissionLock = NSLock()
    // The admission lock serializes frame copies and ordering of offer/finish. I/O runs on writerQueue.
    private var pendingFrames = 0
    private var lastAcceptedTimestamp: TimeInterval?
    private var lastAcceptedPose: simd_float4x4?
    private var lastArchivedTimestamp: TimeInterval?
    private var resumeTimeOrigin: (capture: TimeInterval, archive: TimeInterval)?
    private var stopped = false
    private var finalizing = false

    // All mutable disk state belongs to writerQueue.
    private var index: Index
    private let startingBlockCount: Int
    private let excluded: Summary?
    private let coordinateFingerprintForAppend: String
    private let colorCodec: BeamHEIFColorCodec?
    var usesCompactColor: Bool { colorCodec != nil }
    private let encoder = JSONEncoder()
    private var directoryLock: FileHandle?
    private let writeBytes: (FileHandle, Data) throws -> Void
    private var currentBlock: FileHandle?
    private var currentFrameCount = 0
    private var finalResult: Result<Summary, Error>?
    private var writeError: Error?

    init(url: URL, resuming: Bool = false, framesPerBlock: Int = 8, maximumPendingFrames: Int = 3,
         minimumFrameInterval: TimeInterval = 0.5,
         compactColor: Bool = false, publishFirstFrame: Bool = false, maximumBlockDelay: TimeInterval? = nil,
         writingOn targetQueue: DispatchQueue? = nil,
         writeBytes: @escaping (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
         diagnostics: Diagnostics? = nil,
         beforeResuming: (() throws -> Void)? = nil, onWriteEvent: ((WriteEvent) -> Void)? = nil,
         onWriteFailure: ((Error) -> Void)? = nil) throws {
        guard url.isFileURL, (1...Self.maximumFramesPerBlock).contains(framesPerBlock), maximumPendingFrames > 0,
              minimumFrameInterval.isFinite, minimumFrameInterval >= 0,
              maximumBlockDelay.map({ $0.isFinite && $0 > 0 }) ?? true else { throw StoreError.invalidConfiguration }
        let archive = try Self.openWriter(at: url, resuming: resuming, compactColor: compactColor,
                                          beforeResuming: beforeResuming)
        self.url = url
        self.writeBytes = writeBytes
        index = archive.index
        startingBlockCount = index.blocks.count
        excluded = archive.excluded
        colorCodec = index.version >= Index.compactVersion ? BeamHEIFColorCodec() : nil
        directoryLock = archive.lock
        lastArchivedTimestamp = archive.lastTimestamp
        coordinateFingerprintForAppend = archive.coordinateFingerprint
        self.framesPerBlock = framesPerBlock
        self.publishFirstFrame = publishFirstFrame
        self.maximumBlockDelay = maximumBlockDelay
        self.maximumPendingFrames = maximumPendingFrames
        self.minimumFrameInterval = minimumFrameInterval
        self.diagnostics = diagnostics
        self.onWriteEvent = onWriteEvent
        self.onWriteFailure = onWriteFailure
        writerQueue = DispatchQueue(label: "BeamScanStore.writer", qos: .utility, target: targetQueue)
    }

    private static func openWriter(at url: URL, resuming: Bool, compactColor: Bool,
                                   beforeResuming: (() throws -> Void)?) throws
        -> (index: Index, lock: FileHandle, lastTimestamp: TimeInterval?, coordinateFingerprint: String, excluded: Summary?) {
        if !resuming { try createDirectory(url) }
        do {
            guard let lock = try lockDirectory(at: url) else { throw StoreError.recordingInUse }
            do {
                if resuming {
                    let snapshot = try Reader(url: url)
                    try beforeResuming?()
                    let reader = try snapshot.recoverInterruptedTail()
                    let timestamp = try reader.lastTimestamp()
                    try reader.setAsideUnpublishedFiles()
                    let original = reader.originalSummary, active = reader.summary
                    let excluded = reader.selectionKey.map { _ in
                        Summary(frameCount: original.frameCount - active.frameCount,
                                blockCount: original.blockCount - active.blockCount,
                                byteCount: original.byteCount - active.byteCount, coordinateFingerprint: nil)
                    }
                    try reader.beginCapturePass()
                    return (reader.index, lock, timestamp, reader.coordinateFingerprintForAppend, excluded)
                }
                var index = Index(compactColor: compactColor)
                let fingerprint = SHA256.hash(data: Data(UUID().uuidString.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                index.coordinateFingerprint = fingerprint
                try writeIndex(index, in: url)
                try Reader(url: url).beginCapturePass()
                return (index, lock, nil, fingerprint, nil)
            } catch {
                try? lock.close()
                throw error
            }
        } catch {
            if !resuming { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    enum Admission {
        case accepted, skipped, backpressure, unavailable, stopped
    }

    /// Returns false before copying when cadence is unsuitable, the queue is full, or writing has stopped.
    @discardableResult
    func offer(at timestamp: TimeInterval, copying makeFrame: () -> Frame?) -> Bool {
        offerStatus(at: timestamp, copying: makeFrame) == .accepted
    }

    func offerStatus(at timestamp: TimeInterval, cameraPose: simd_float4x4? = nil,
                     copying makeFrame: () -> Frame?) -> Admission {
        admissionLock.lock()
        defer { admissionLock.unlock() }
        guard !stopped else { return .stopped }
        guard timestamp.isFinite, timestamp >= 0,
              lastAcceptedTimestamp.map({ timestamp > $0 && timestamp - $0 >= minimumFrameInterval }) ?? true else { return .skipped }
        if let previous = lastAcceptedPose, let cameraPose {
            let motion = BeamCameraMotion(from: previous, to: cameraPose)
            guard motion.isFinite else { return .unavailable }
            guard motion.distanceSquared >= Self.minimumCameraShift * Self.minimumCameraShift
                || motion.rotationCosine <= Self.minimumCameraTurnCosine else { return .skipped }
        }
        guard pendingFrames < maximumPendingFrames else { return .backpressure }
        let start = traceTime
        guard let captured = makeFrame(), captured.metadata.timestamp == timestamp else { return .unavailable }
        let copied = traceTime
        // ARKit's boot-relative clock can restart below the end of the archive.
        // Keep time differences in the new segment and retain unshifted timestamps when the clock still leads.
        var origin = resumeTimeOrigin
        if lastAcceptedTimestamp == nil, let lastArchivedTimestamp, timestamp <= lastArchivedTimestamp {
            origin = (timestamp, max(lastArchivedTimestamp + minimumFrameInterval, lastArchivedTimestamp.nextUp))
        }
        let translated = origin.map { $0.archive + (timestamp - $0.capture) } ?? timestamp
        let archiveTime = max(translated, lastArchivedTimestamp?.nextUp ?? 0)
        guard archiveTime.isFinite else { return .unavailable }
        let frame: Frame
        if archiveTime == timestamp {
            frame = captured
        } else {
            var metadata = captured.metadata
            metadata.timestamp = archiveTime
            guard let retimed = try? Frame(metadata: metadata, packedPixels: captured.packedPixels) else { return .unavailable }
            frame = retimed
        }
        resumeTimeOrigin = origin
        lastAcceptedTimestamp = timestamp
        lastAcceptedPose = cameraPose
        lastArchivedTimestamp = archiveTime
        pendingFrames += 1
        writerQueue.async {
            autoreleasepool {
                if self.writeError == nil {
                    do {
                        try self.append(frame, capturedAt: timestamp, copying: copied - start)
                    } catch {
                        self.fail(error)
                    }
                }
            }
            self.admissionLock.lock()
            self.pendingFrames -= 1
            self.admissionLock.unlock()
        }
        return .accepted
    }

    /// Wait for previously admitted writes, without waiting for a delayed publication.
    func waitForPendingWrites() {
        writerQueue.sync {}
    }

    /// Stop admitting frames, finish accepted writes, and publish the last short block.
    /// The completion runs on the writer queue, after publication or the first write failure.
    func finish(_ completion: @escaping (Result<Summary, Error>) -> Void) {
        end(publishShortBlock: true, completion: completion)
    }

    /// Drain accepted frames and discard an unfinished short block. Published blocks remain readable.
    /// The completion runs on the writer queue.
    func cancel(_ completion: @escaping (Result<Summary, Error>) -> Void) {
        end(publishShortBlock: false, completion: completion)
    }

    private func end(publishShortBlock: Bool, completion: @escaping (Result<Summary, Error>) -> Void) {
        admissionLock.lock()
        defer { admissionLock.unlock() }
        stopped = true
        if finalizing {
            writerQueue.async { completion(self.finalResult!) }
            return
        }
        finalizing = true
        writerQueue.async {
            if publishShortBlock, self.writeError == nil {
                do {
                    try self.publishBlock()
                } catch {
                    self.fail(error)
                }
            } else if !publishShortBlock, self.writeError == nil {
                self.discardPartialBlock()
            }
            let result = self.writeError.map { Result<Summary, Error>.failure($0) } ?? .success(self.workingSummary)
            try? self.directoryLock?.close()
            self.directoryLock = nil
            self.finalResult = result
            completion(result)
        }
    }

    /// Local only. The file number survives the move to block-N.rgbd. Keeping
    /// the previous ordinal after a successful commit rules out stray files.
    private struct TailIdentity: Codable {
        let version: Int
        let archive: String
        let ordinal: Int
        let fileNumber: UInt64

        static func url(in scan: URL) -> URL { scan.appendingPathComponent(".recording-tail.json") }
    }

    private func append(_ frame: Frame, capturedAt: TimeInterval, copying: TimeInterval) throws {
        let handle: FileHandle
        if let currentBlock {
            handle = currentBlock
        } else {
            try Data().write(to: partialURL, options: .withoutOverwriting)
            handle = try FileHandle(forWritingTo: partialURL)
            currentBlock = handle
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { throw POSIXError(.EIO) }
            let identity = TailIdentity(version: 1, archive: coordinateFingerprintForAppend,
                                        ordinal: index.blocks.count, fileNumber: UInt64(info.st_ino))
            try encoder.encode(identity).write(to: TailIdentity.url(in: url), options: .atomic)
        }
        let packing = traceTime
        let metadata = try encoder.encode(frame.metadata)
        guard metadata.count <= Self.maximumMetadataBytes else { throw StoreError.invalidFrame }
        let payload: Data
        let encoding: PixelEncoding
        let coding = traceTime
        let supportsPrediction = index.version >= PixelEncoding.verticalLZFSE.minimumVersion
        if let compact = compressedColorPayload(for: frame) {
            payload = compact
            encoding = .heif
        } else if let compressed = supportsPrediction ? Self.compress(frame) : Self.compressLosslessly(frame.packedPixels) {
            payload = compressed
            encoding = supportsPrediction ? .verticalLZFSE : .lzfse
        } else {
            payload = frame.packedPixels
            encoding = .raw
        }
        let header = [UInt32(metadata.count), UInt32(payload.count), encoding.rawValue].map(\.littleEndian)
        let writing = traceTime
        try writeBytes(handle, header.withUnsafeBytes { Data($0) })
        try writeBytes(handle, metadata)
        try writeBytes(handle, payload)
        currentFrameCount += 1
        diagnostics?("frame_written", ["capture_s": capturedAt, "block": index.blocks.count + 1,
                                        "copy_ms": copying * 1000, "pack_ms": (coding - packing) * 1000,
                                        "codec_ms": (writing - coding) * 1000, "write_ms": (traceTime - writing) * 1000])
        onWriteEvent?(.appended(frame))
        if currentFrameCount == framesPerBlock || (publishFirstFrame && index.blocks.count == startingBlockCount) {
            try publishBlock()
        } else if currentFrameCount == 1, let maximumBlockDelay {
            schedulePublication(after: maximumBlockDelay, forBlock: index.blocks.count)
        }
    }

    private func schedulePublication(after delay: TimeInterval, forBlock block: Int) {
        writerQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.index.blocks.count == block, self.currentFrameCount > 0 else { return }
            self.admissionLock.lock()
            let isStopped = self.stopped
            self.admissionLock.unlock()
            guard !isStopped else { return }
            do {
                try self.publishBlock()
            } catch {
                self.fail(error)
            }
        }
    }

    // Archive v3 leaves the metadata and geometry exact. Only the color image is lossy.
    // The geometry section is raw at its exact size and LZFSE when smaller.
    private func compressedColorPayload(for frame: Frame) -> Data? {
        guard let colorCodec, let color = try? colorCodec.encode(frame), !color.isEmpty,
              color.count < frame.packedPixels.count else { return nil }
        let metadata = frame.metadata
        let rawGeometry = frame.packedPixels.suffix(from: metadata.colorWidth * metadata.colorHeight * 3 / 2)
        let geometry = Self.compressLosslessly(rawGeometry) ?? rawGeometry
        var colorCount = UInt32(color.count).littleEndian
        let size = MemoryLayout<UInt32>.size + color.count + geometry.count
        guard size < frame.packedPixels.count else { return nil }

        var payload = Data(capacity: size)
        withUnsafeBytes(of: &colorCount) { payload.append(contentsOf: $0) }
        payload.append(color)
        payload.append(geometry)
        return payload
    }

    private static func compress(_ frame: Frame) -> Data? {
        // Keep the original available for raw fallback. Mutation makes one writer-local copy.
        var pixels = frame.packedPixels
        applyVerticalPredictor(to: &pixels, metadata: frame.metadata, inverse: false)
        return compressLosslessly(pixels)
    }

    private static func compressLosslessly(_ pixels: Data) -> Data? {
        var compressed = Data(count: pixels.count)
        let written = compressed.withUnsafeMutableBytes { destination in
            pixels.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                                          source.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0, written < pixels.count else { return nil }
        compressed.count = written
        return compressed
    }

    /// Subtract corresponding bytes of the previous row, modulo 256, within Y and CbCr.
    /// Encode bottom-up to read original bytes, and decode top-down to read restored bytes.
    private static func applyVerticalPredictor(to pixels: inout Data, metadata: Metadata, inverse: Bool) {
        let width = metadata.colorWidth
        let height = metadata.colorHeight
        pixels.withUnsafeMutableBytes { bytes in
            let base = bytes.baseAddress!
            applyVerticalPredictor(to: base, width: width, height: height, inverse: inverse)
            applyVerticalPredictor(to: base.advanced(by: width * height), width: width, height: height / 2, inverse: inverse)
        }
    }

    private static func applyVerticalPredictor(to plane: UnsafeMutableRawPointer, width: Int, height: Int, inverse: Bool) {
        typealias ByteVector = SIMD16<UInt8>
        let vectorSize = MemoryLayout<ByteVector>.size
        let vectorEnd = width - width % vectorSize
        for index in 1..<height {
            let row = inverse ? index : height - index
            let destination = plane.advanced(by: row * width)
            let previous = destination.advanced(by: -width)
            for column in stride(from: 0, to: vectorEnd, by: vectorSize) {
                let current = destination.loadUnaligned(fromByteOffset: column, as: ByteVector.self)
                let neighbor = previous.loadUnaligned(fromByteOffset: column, as: ByteVector.self)
                let transformed = inverse ? current &+ neighbor : current &- neighbor
                withUnsafeBytes(of: transformed) {
                    destination.advanced(by: column).copyMemory(from: $0.baseAddress!, byteCount: vectorSize)
                }
            }
            let destinationBytes = destination.assumingMemoryBound(to: UInt8.self)
            let previousBytes = previous.assumingMemoryBound(to: UInt8.self)
            for column in vectorEnd..<width {
                let neighbor = previousBytes[column]
                destinationBytes[column] = inverse ? destinationBytes[column] &+ neighbor : destinationBytes[column] &- neighbor
            }
        }
    }

    private func publishBlock() throws {
        guard let handle = currentBlock else { return }
        let block = Block(frames: currentFrameCount, bytes: Int64(try handle.offset()))
        let syncing = traceTime
        try handle.synchronize()
        try handle.close()
        let replacing = traceTime
        currentBlock = nil
        // A crash between the move and the index update leaves an unreferenced block.
        // Readers use the index exclusively and never consume this block.
        try FileManager.default.moveItem(at: partialURL, to: Self.blockURL(index.blocks.count, in: url))
        var nextIndex = index
        nextIndex.coordinateFingerprint = coordinateFingerprintForAppend
        nextIndex.blocks.append(block)
        try Self.writeIndex(nextIndex, in: url)
        index = nextIndex
        currentFrameCount = 0
        let committed = workingSummary
        diagnostics?("block_published", ["frames": committed.frameCount, "blocks": committed.blockCount, "physical_block": index.blocks.count,
                                         "bytes": committed.byteCount, "sync_ms": (replacing - syncing) * 1000,
                                         "index_ms": (traceTime - replacing) * 1000])
        onWriteEvent?(.published(committed))
    }

    private var workingSummary: Summary {
        let original = index.summary
        guard let excluded else { return original }
        // The live pipe snapshot uses full-archive frame ordinals. Keep it intact during filtered capture.
        return Summary(frameCount: original.frameCount - excluded.frameCount,
                       blockCount: original.blockCount - excluded.blockCount,
                       byteCount: original.byteCount - excluded.byteCount, coordinateFingerprint: nil)
    }

    private func fail(_ error: Error) {
        writeError = error
        admissionLock.lock()
        stopped = true
        admissionLock.unlock()
        // Unlike a deliberate cancel, an I/O error can leave complete frames
        // before a torn write. A later recovery validates and publishes them.
        try? currentBlock?.close()
        currentBlock = nil
        onWriteFailure?(error)
    }

    private func discardPartialBlock() {
        try? currentBlock?.close()
        currentBlock = nil
        try? FileManager.default.removeItem(at: partialURL)
        currentFrameCount = 0
    }

    private static func writeIndex(_ index: Index, in url: URL) throws {
        let data = try JSONEncoder().encode(index)
        guard data.count <= Self.maximumIndexBytes else { throw StoreError.invalidIndex }
        try data.write(to: Self.indexURL(in: url), options: .atomic)
    }

    // The kernel releases this advisory lock even if the recording process is killed.
    private static func lockDirectory(at url: URL) throws -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return handle }
        let failure = errno
        try handle.close()
        if failure == EWOULDBLOCK { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
    }

    private static func createDirectory(_ url: URL) throws {
        guard url.isFileURL else { throw StoreError.invalidConfiguration }
        // mkdir fails on any existing destination, so a failed retry can never replace a previous scan.
        let created = try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw StoreError.invalidConfiguration }
            return mkdir(path, 0o700)
        }
        guard created == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func blockURL(_ number: Int, in url: URL) -> URL {
        url.appendingPathComponent("block-\(number).rgbd")
    }

    private static func indexURL(in url: URL) -> URL { url.appendingPathComponent("index.json") }
    private static func partialURL(in url: URL) -> URL { url.appendingPathComponent("pending.rgbd") }
    private var partialURL: URL { Self.partialURL(in: url) }
}

#if os(iOS)
extension BeamScanStore {
    @discardableResult
    func offer(_ capture: BeamCaptureFrame) -> Bool {
        offerStatus(capture) == .accepted
    }

    func offerStatus(_ capture: BeamCaptureFrame, archiveFromSession: simd_float4x4 = matrix_identity_float4x4,
                     onUnavailable: ((String) -> Void)? = nil) -> Admission {
        guard capture.isTrackingNormally, capture.depthMap != nil else { return .skipped }
        return offerStatus(at: capture.timestamp, cameraPose: capture.cameraToWorld) {
            Self.copy(capture, archiveFromSession: archiveFromSession, onUnavailable: onUnavailable)
        }
    }

    private static func copy(_ capture: BeamCaptureFrame, archiveFromSession: simd_float4x4,
                             onUnavailable: ((String) -> Void)?) -> Frame? {
        guard let pose = archivePose(capture.cameraToWorld, archiveFromSession: archiveFromSession) else {
            onUnavailable?("camera_transform")
            return nil
        }
        let image = capture.capturedImage
        func attachment(_ key: CFString) -> String? {
            CVBufferCopyAttachment(image, key, nil) as? String
        }
        let frame = capture.withPixels { color, depth -> Frame? in
            guard let depth else { onUnavailable?("depth_pixels"); return nil }
            guard capture.imageSize == SIMD2(color.width, color.height) else {
                onUnavailable?("color_calibration_size")
                return nil
            }
            let calibration = capture.intrinsics.columns
            let metadata = Metadata(
                timestamp: capture.timestamp, cameraToWorld: pose,
                intrinsics: [calibration.0, calibration.1, calibration.2].flatMap { [$0.x, $0.y, $0.z] },
                colorWidth: color.width, colorHeight: color.height, colorFormat: color.format,
                yCbCrMatrix: attachment(kCVImageBufferYCbCrMatrixKey), colorPrimaries: attachment(kCVImageBufferColorPrimariesKey),
                transferFunction: attachment(kCVImageBufferTransferFunctionKey),
                depthWidth: depth.width, depthHeight: depth.height, hasConfidence: depth.confidence != nil
            )
            guard let layout = try? metadata.layout() else {
                onUnavailable?("frame_metadata")
                return nil
            }
            var pixels = Data(count: layout.byteCount)
            pixels.withUnsafeMutableBytes { bytes in
                var offset = 0
                func copyPlane(_ plane: BeamPixelPlane) {
                    for row in 0..<plane.height {
                        bytes.baseAddress!.advanced(by: offset).copyMemory(from: plane.row(row), byteCount: plane.widthBytes)
                        offset += plane.widthBytes
                    }
                }
                copyPlane(color.luma)
                copyPlane(color.chroma)
                copyPlane(depth.samples)
                if let confidence = depth.confidence { copyPlane(confidence) }
            }
            return try? Frame(metadata: metadata, packedPixels: pixels)
        }
        if frame == nil { onUnavailable?("color_pixels") }
        return frame ?? nil
    }
}
#endif
