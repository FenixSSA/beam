// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Stores the camera planes as a single HEIC image while retaining the archive's NV12 layout.
final class BeamHEIFColorCodec {
    enum CodecError: Error {
        case unsupportedColorFormat
        case invalidImage
        case pixelBuffer
        case encodeFailed
    }

    private let context = CIContext(options: [.cacheIntermediates: false])
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let qualityKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)

    func encode(_ frame: BeamScanStore.Frame) throws -> Data {
        let metadata = frame.metadata
        let lumaCount = try Self.lumaCount(metadata)
        let colorCount = lumaCount + lumaCount / 2
        guard frame.packedPixels.count >= colorCount else { throw CodecError.invalidImage }
        let image = try frame.cameraImage()
        guard let data = context.heifRepresentation(of: image, format: .RGBA8,
                                                    colorSpace: image.colorSpace ?? Self.sRGB,
                                                    options: [Self.qualityKey: 0.80]),
              data.count <= colorCount, Self.hasCompleteContainer(data) else { throw CodecError.encodeFailed }
        return data
    }

    func encodeDetail(_ pixels: CVPixelBuffer) throws -> Data {
        let image = CIImage(cvPixelBuffer: pixels)
        guard let data = context.heifRepresentation(of: image, format: .RGBA8,
                                                     colorSpace: image.colorSpace ?? Self.sRGB,
                                                     options: [Self.qualityKey: 0.92]),
              Self.hasCompleteContainer(data) else { throw CodecError.encodeFailed }
        return data
    }

    func decode(_ data: Data, metadata: BeamScanStore.Metadata, into pixels: inout Data) throws {
        let lumaCount = try Self.lumaCount(metadata)
        let colorCount = lumaCount + lumaCount / 2
        guard pixels.count >= colorCount, data.count <= colorCount, Self.hasCompleteContainer(data) else {
            throw CodecError.invalidImage
        }
        let bounds = CGRect(x: 0, y: 0, width: metadata.colorWidth, height: metadata.colorHeight)
        let properties = [kCGImageSourceShouldCache: false] as CFDictionary
        // Inspect the actual type and container properties before requesting image pixels.
        guard let source = CGImageSourceCreateWithData(data as CFData, properties),
              CGImageSourceGetType(source) as String? == UTType.heic.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let imageInfo = CGImageSourceCopyPropertiesAtIndex(source, 0, properties) as? [CFString: Any],
              Self.hasValue(metadata.colorWidth, in: imageInfo[kCGImagePropertyPixelWidth]),
              Self.hasValue(metadata.colorHeight, in: imageInfo[kCGImagePropertyPixelHeight]),
              imageInfo[kCGImagePropertyOrientation] == nil
                || Self.hasValue(Int(CGImagePropertyOrientation.up.rawValue), in: imageInfo[kCGImagePropertyOrientation])
              else { throw CodecError.invalidImage }
        let image = CIImage(cgImageSource: source, index: 0, options: [.applyOrientationProperty: false])
        guard image.extent == bounds else { throw CodecError.invalidImage }
        let buffer = try Self.pixelBuffer(metadata)
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = CIImage(cvPixelBuffer: buffer).colorSpace ?? Self.sRGB
        try context.startTask(toRender: image, from: bounds, to: destination, at: .zero).waitUntilCompleted()
        try Self.transfer(buffer, locking: .readOnly) { base, offset, rowBytes, rows, stride in
            pixels.withUnsafeMutableBytes { output in
                let start = output.baseAddress!.advanced(by: offset)
                if rowBytes == stride {
                    start.copyMemory(from: base, byteCount: rowBytes * rows)
                } else {
                    for row in 0..<rows {
                        start.advanced(by: row * rowBytes).copyMemory(from: base.advanced(by: row * stride),
                                                                      byteCount: rowBytes)
                    }
                }
            }
        }
    }

    fileprivate static func cameraImage(_ frame: BeamScanStore.Frame) throws -> CIImage {
        let metadata = frame.metadata
        let buffer = try Self.pixelBuffer(metadata)
        try Self.transfer(buffer, locking: []) { base, offset, rowBytes, rows, stride in
            frame.packedPixels.withUnsafeBytes { source in
                let start = source.baseAddress!.advanced(by: offset)
                for row in 0..<rows {
                    base.advanced(by: row * stride).copyMemory(from: start.advanced(by: row * rowBytes),
                                                               byteCount: rowBytes)
                }
            }
        }
        return CIImage(cvPixelBuffer: buffer)
    }

    /// ImageIO can expose the image properties of a partially downloaded file.
    /// Check the declared box lengths before giving the payload to the lazy pixel decoder.
    private static func hasCompleteContainer(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            var hasFileType = false
            var hasMetadata = false
            var hasMedia = false
            while offset < bytes.count {
                let remaining = bytes.count - offset
                guard remaining >= 8 else { return false }
                let shortSize = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let type = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                let size: UInt64
                if shortSize == 1 {
                    guard remaining >= 16 else { return false }
                    size = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self))
                    guard size >= 16 else { return false }
                } else {
                    // The encoder writes bounded boxes, including its last media box.
                    guard shortSize >= 8 else { return false }
                    size = UInt64(shortSize)
                }
                guard size <= UInt64(remaining) else { return false }
                switch type {
                case 0x66747970: hasFileType = true  // ftyp
                case 0x6D657461: hasMetadata = true  // meta
                case 0x6D646174: hasMedia = true     // mdat
                default: break
                }
                offset += Int(size)
            }
            return hasFileType && hasMetadata && hasMedia
        }
    }

    private static func hasValue(_ expected: Int, in property: Any?) -> Bool {
        guard let number = property as? NSNumber else { return false }
        return number.doubleValue == Double(expected)
    }

    private static func lumaCount(_ metadata: BeamScanStore.Metadata) throws -> Int {
        let width = metadata.colorWidth, height = metadata.colorHeight
        guard (2...8192).contains(width), (2...8192).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              metadata.colorFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || metadata.colorFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            throw CodecError.unsupportedColorFormat
        }
        return width * height
    }

    private static func pixelBuffer(_ metadata: BeamScanStore.Metadata) throws -> CVPixelBuffer {
        let options = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        var result: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, metadata.colorWidth, metadata.colorHeight, metadata.colorFormat,
                                  options, &result) == kCVReturnSuccess, let result else {
            throw CodecError.pixelBuffer
        }
        for (key, value) in [(kCVImageBufferYCbCrMatrixKey, metadata.yCbCrMatrix),
                             (kCVImageBufferColorPrimariesKey, metadata.colorPrimaries),
                             (kCVImageBufferTransferFunctionKey, metadata.transferFunction)] {
            if let value { CVBufferSetAttachment(result, key, value as CFString, .shouldPropagate) }
        }
        return result
    }

    private static func transfer(_ buffer: CVPixelBuffer, locking flags: CVPixelBufferLockFlags,
                                 _ body: (UnsafeMutableRawPointer, Int, Int, Int, Int) -> Void) throws {
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, flags) == kCVReturnSuccess else { throw CodecError.pixelBuffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, flags) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        guard lumaStride >= width, chromaStride >= width,
              let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { throw CodecError.pixelBuffer }
        body(luma, 0, width, height, lumaStride)
        body(chroma, width * height, width, height / 2, chromaStride)
    }
}

extension BeamScanStore.Frame {
    /// Retains an owned YCbCr buffer with the color metadata recorded by ARKit.
    func cameraImage() throws -> CIImage {
        try BeamHEIFColorCodec.cameraImage(self)
    }
}
