// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
enum BeamDetailPhotoExportTests {
    private typealias Photo = BeamScanStore.DetailPhoto

    // Read the public interchange format independently of Beam's attachment format.
    private struct Metadata: Decodable {
        struct Detail: Decodable {
            let file: String
            let arkitTimestampSeconds: Double
            let cameraToWorldColumnMajor: [Float]
            let intrinsicsColumnMajor: [Float]
        }
        struct Camera: Decodable {
            let file: String
            let presentationTimestampSeconds: Double
            let width: Int
            let height: Int
            let intrinsicsColumnMajor: [Float]?
        }
        let version: Int
        let detail: Detail
        let synchronizedPair: [String: Camera]?
    }

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scan = root.appendingPathComponent("photos.beamscan")
        let output = root.appendingPathComponent("share")
        try files.createDirectory(at: scan, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: output, withIntermediateDirectories: false)
        let context = CIContext()
        func encode(_ color: CIColor, width: Int, height: Int) throws -> Data {
            let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
            guard let bytes = context.heifRepresentation(of: image, format: .RGBA8,
                                                         colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return bytes
        }
        let pose: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2.5, -1, 4, 1]
        let single = Photo(timestamp: 12.25, cameraToWorld: pose, intrinsics: [90, 0, 0, 0, 90, 0, 64, 48, 1],
                           heic: try encode(.red, width: 128, height: 96))
        let wide = Photo.Pair.Image(timestamp: 13.0, width: 160, height: 96,
                                    intrinsics: [105, 0, 0, 0, 104, 0, 80, 48, 1],
                                    heic: try encode(.blue, width: 160, height: 96))
        let ultra = Photo.Pair.Image(timestamp: 13.001, width: 128, height: 96, intrinsics: nil,
                                     heic: try encode(.green, width: 128, height: 96))
        let paired = Photo(timestamp: 12.75, cameraToWorld: pose, intrinsics: [99, 0, 0, 0, 99, 0, 48, 64, 1],
                           heic: try encode(.yellow, width: 96, height: 128))
            .withPair(.init(wide: wide, ultraWide: ultra))
        let first = try single.save(in: scan)
        let second = try paired.save(in: scan)
        let originals = try [first, second].map { try Data(contentsOf: $0) }

        // A superseded request can arrive after writing any subset of the paired export.
        for count in 0...4 {
            do {
                _ = try BeamDetailPhotoExport.write(attachment: second, in: output) {
                    let folders = try! files.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                    guard let folder = folders.first else { return count > 0 }
                    return (try! files.contentsOfDirectory(atPath: folder.path)).count < count
                }
                preconditionFailure("A cancelled photo export was published")
            } catch is CancellationError {}
            let leftovers = try files.contentsOfDirectory(atPath: output.path)
            precondition(leftovers.isEmpty)
        }
        let portrait = try BeamDetailPhotoExport.write(attachment: second, in: output)
        let landscape = try BeamDetailPhotoExport.write(attachment: first, in: output)
        precondition(portrait[0].deletingLastPathComponent() != landscape[0].deletingLastPathComponent())
        try verify(landscape, matches: single, width: 128, height: 96)
        try verify(portrait, matches: paired, width: 96, height: 128)
        let after = try [first, second].map { try Data(contentsOf: $0) }
        precondition(after == originals)
        print("B10 detail HEIC exports passed (single, synchronized pair, metadata, cancellation, retry)")
    }

    private static func verify(_ urls: [URL], matches source: Photo, width: Int, height: Int) throws {
        let names = ["detail-1x.heic"] + (source.pair == nil ? [] : ["pair-1x.heic", "pair-0.5x.heic"])
            + ["photo-metadata.json"]
        precondition(urls.map(\.lastPathComponent) == names)
        let metadata = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: urls.last!))
        precondition(metadata.version == source.version)
        precondition(metadata.detail.arkitTimestampSeconds == source.timestamp)
        precondition(metadata.detail.cameraToWorldColumnMajor == source.cameraToWorld)
        precondition(metadata.detail.intrinsicsColumnMajor == source.intrinsics)
        func verifyImage(_ name: String, at index: Int, bytes: Data, size: (Int, Int)) throws {
            precondition(name == names[index])
            let data = try Data(contentsOf: urls[index])
            precondition(data == bytes)
            let media = CGImageSourceCreateWithData(data as CFData, nil)!
            precondition(CGImageSourceGetType(media) as String? == UTType.heic.identifier)
            let image = CGImageSourceCreateImageAtIndex(media, 0, nil)!
            precondition(image.width == size.0 && image.height == size.1)
        }
        try verifyImage(metadata.detail.file, at: 0, bytes: source.heic, size: (width, height))
        guard let pair = source.pair else {
            precondition(metadata.synchronizedPair == nil)
            return
        }
        precondition(metadata.synchronizedPair?.count == 2)
        for (index, key, camera) in [(1, "wide", pair.wide), (2, "ultraWide", pair.ultraWide)] {
            let exported = metadata.synchronizedPair![key]!
            precondition(exported.presentationTimestampSeconds == camera.timestamp)
            precondition(exported.intrinsicsColumnMajor == camera.intrinsics)
            precondition(exported.width == camera.width && exported.height == camera.height)
            try verifyImage(exported.file, at: index, bytes: camera.heic, size: (camera.width, camera.height))
        }
    }
}
