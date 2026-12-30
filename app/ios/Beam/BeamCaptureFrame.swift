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

import CoreVideo
import Foundation
import simd

struct BeamCameraMotion {
    let distanceSquared: Float
    let rotationCosine: Float

    init(from previous: simd_float4x4, to current: simd_float4x4) {
        let (x, y, z, translation) = current.columns
        let (oldX, oldY, oldZ, oldTranslation) = previous.columns
        let delta = translation - oldTranslation
        distanceSquared = simd_length_squared(SIMD3(delta.x, delta.y, delta.z))
        rotationCosine = 0.5 * (simd_dot(x, oldX) + simd_dot(y, oldY) + simd_dot(z, oldZ) - 1)
    }

    var isFinite: Bool { distanceSquared.isFinite && rotationCosine.isFinite }
}

/// Observes the live pose stream even when the recorder does not save a frame.
struct BeamCapturePace {
    private static let maximumSpeed: Float = 0.85
    private static let maximumTurnRate: Float = 35 * .pi / 180
    private static let smoothingTime: TimeInterval = 0.13
    private static let maximumSampleGap: TimeInterval = 0.25
    private static let warningHold: TimeInterval = 1.25

    private var previous: (time: TimeInterval, pose: simd_float4x4?)?
    private var speed: Float = 0
    private var turnRate: Float = 0
    private var warnUntil: TimeInterval = 0

    mutating func observe(at time: TimeInterval, pose: simd_float4x4?, excessiveMotion: Bool = false) -> Bool {
        guard time.isFinite, time >= 0 else { return false }
        if let previous {
            let elapsed = time - previous.time
            guard elapsed > 0 else { return previous.time < warnUntil }
            if elapsed <= Self.maximumSampleGap, let oldPose = previous.pose, let pose {
                let motion = BeamCameraMotion(from: oldPose, to: pose)
                if motion.isFinite {
                    let weight = Float(1 - exp(-elapsed / Self.smoothingTime))
                    let instantSpeed = sqrt(motion.distanceSquared) / Float(elapsed)
                    let rotation = acos(max(-1, min(1, motion.rotationCosine)))
                    speed += weight * (instantSpeed - speed)
                    turnRate += weight * (rotation / Float(elapsed) - turnRate)
                }
            } else {
                speed = 0
                turnRate = 0
            }
        }
        previous = (time, pose)
        if excessiveMotion || speed > Self.maximumSpeed || turnRate > Self.maximumTurnRate {
            warnUntil = time + Self.warningHold
        }
        return time < warnUntil
    }
}

/// Camera calibration is defined in color image pixels. Depth values are in meters along the optical axis.
struct BeamLiDARGeometry {
    let intrinsics: simd_float3x3
    let imageSize: SIMD2<Int>
    let depthSize: SIMD2<Int>
    let cameraToWorld: simd_float4x4

    /// Maps (image U × depth, image V × depth, depth, 1) to ARKit camera coordinates.
    static func cameraFromImageDepth(intrinsics: simd_float3x3, imageSize: SIMD2<Int>) -> simd_float4x4 {
        let (x, y, center) = intrinsics.columns
        return simd_float4x4(columns: (
            SIMD4(Float(imageSize.x) / x.x, 0, 0, 0),
            SIMD4(0, -Float(imageSize.y) / y.y, 0, 0),
            SIMD4(-center.x / x.x, center.y / y.y, -1, 0),
            SIMD4(0, 0, 0, 1)
        ))
    }

    func imageUV(x: Int, y: Int) -> SIMD2<Float> {
        SIMD2((Float(x) + 0.5) / Float(depthSize.x), (Float(y) + 0.5) / Float(depthSize.y))
    }

    func worldPoint(x: Int, y: Int, depth: Float) -> SIMD3<Float>? {
        worldPoint(uv: imageUV(x: x, y: y), depth: depth)
    }

    func worldPoint(uv: SIMD2<Float>, depth: Float) -> SIMD3<Float>? {
        guard depth.isFinite, depth > 0, intrinsics.columns.0.x > 0, intrinsics.columns.1.y > 0 else {
            return nil
        }
        let pixel = uv * SIMD2(Float(imageSize.x), Float(imageSize.y))
        // The image origin is at the top left. In ARKit camera space, up is +Y and forward is -Z.
        let camera = SIMD4((pixel.x - intrinsics.columns.2.x) * depth / intrinsics.columns.0.x,
                          (intrinsics.columns.2.y - pixel.y) * depth / intrinsics.columns.1.y, -depth, 1)
        let world = cameraToWorld * camera
        return SIMD3(world.x, world.y, world.z)
    }
}

/// The memory is borrowed only while the owner holds the corresponding CVPixelBuffer read lock.
struct BeamPixelPlane {
    let address: UnsafeRawPointer
    let rowBytes: Int
    let widthBytes: Int
    let height: Int

    fileprivate static func borrowed(_ base: UnsafeMutableRawPointer?, rowBytes: Int, widthBytes: Int, height: Int) -> BeamPixelPlane? {
        guard let base, widthBytes > 0, height > 0, rowBytes >= widthBytes else { return nil }
        return BeamPixelPlane(address: UnsafeRawPointer(base), rowBytes: rowBytes, widthBytes: widthBytes, height: height)
    }

    func row(_ y: Int) -> UnsafeRawPointer {
        address.advanced(by: y * rowBytes)
    }

    /// The temporary C++ mapping adapter accepts packed rows.
    static func withPackedBytes<Result>(_ plane: Self?, _ body: (UnsafeRawPointer?, Int) -> Result) -> Result {
        guard let plane else { return body(nil, 0) }
        let count = plane.widthBytes * plane.height
        if plane.rowBytes == plane.widthBytes { return body(plane.address, count) }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { packed in
            guard let destination = packed.baseAddress else { return body(nil, 0) }
            for y in 0..<plane.height {
                UnsafeMutableRawPointer(destination + y * plane.widthBytes)
                    .copyMemory(from: plane.row(y), byteCount: plane.widthBytes)
            }
            return body(destination, count)
        }
    }
}

struct BeamDepthFilter {
    var minimum: Float = 0
    var maximum: Float = 0
    var confidence: UInt8 = 1

    func accepts(_ depth: Float, confidence level: UInt8?) -> Bool {
        depth.isFinite && depth > 0 && depth >= minimum && (maximum == 0 || depth <= maximum)
            && (level.map { $0 >= confidence } ?? true)
    }
}

struct BeamDepthPixels {
    static func withLockedBuffers<Result>(_ depthMap: CVPixelBuffer?, confidence confidenceMap: CVPixelBuffer?,
                                          _ body: (BeamDepthPixels?) -> Result) -> Result {
        let flags = CVPixelBufferLockFlags.readOnly
        guard let depthMap, CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferLockBaseAddress(depthMap, flags) == kCVReturnSuccess else { return body(nil) }
        defer { CVPixelBufferUnlockBaseAddress(depthMap, flags) }
        let depthWidth = CVPixelBufferGetWidth(depthMap)
        let depthHeight = CVPixelBufferGetHeight(depthMap)
        guard let samples = BeamPixelPlane.borrowed(CVPixelBufferGetBaseAddress(depthMap),
                                                   rowBytes: CVPixelBufferGetBytesPerRow(depthMap),
                                                   widthBytes: depthWidth * MemoryLayout<Float>.stride,
                                                   height: depthHeight) else {
            return body(nil)
        }

        guard let confidenceMap, CVPixelBufferGetPixelFormatType(confidenceMap) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferGetWidth(confidenceMap) == depthWidth, CVPixelBufferGetHeight(confidenceMap) == depthHeight,
              CVPixelBufferLockBaseAddress(confidenceMap, flags) == kCVReturnSuccess else {
            return body(BeamDepthPixels(samples: samples, confidence: nil))
        }
        defer { CVPixelBufferUnlockBaseAddress(confidenceMap, flags) }
        let confidence = BeamPixelPlane.borrowed(CVPixelBufferGetBaseAddress(confidenceMap),
                                                 rowBytes: CVPixelBufferGetBytesPerRow(confidenceMap),
                                                 widthBytes: depthWidth, height: depthHeight)
        return body(BeamDepthPixels(samples: samples, confidence: confidence))
    }

    let samples: BeamPixelPlane
    let confidence: BeamPixelPlane?
    var width: Int { samples.widthBytes / MemoryLayout<Float>.stride }
    var height: Int { samples.height }

    func hasNearbyDepth(x: Int, y: Int, meters: Float, step: Int, filter: BeamDepthFilter = BeamDepthFilter()) -> Bool {
        // Compare the neighbors shown at the preview sampling step.
        let tolerance = max(0.04, meters * 0.03)
        return matches(x - step, y, meters, tolerance, filter) ||
            matches(x + step, y, meters, tolerance, filter) ||
            matches(x, y - step, meters, tolerance, filter) ||
            matches(x, y + step, meters, tolerance, filter)
    }

    private func matches(_ x: Int, _ y: Int, _ meters: Float, _ tolerance: Float, _ filter: BeamDepthFilter) -> Bool {
        guard x >= 0, x < width, y >= 0, y < height else { return false }
        let neighbor = samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
        return filter.accepts(neighbor, confidence: confidence?.row(y).load(fromByteOffset: x, as: UInt8.self))
            && abs(neighbor - meters) <= tolerance
    }
}

struct BeamCameraPixels {
    let luma: BeamPixelPlane
    let chroma: BeamPixelPlane
    let width: Int
    let height: Int
    let format: OSType

    func color(uv: SIMD2<Float>) -> SIMD3<Float> {
        let x = min(width - 1, Int(uv.x * Float(width)))
        let y = min(height - 1, Int(uv.y * Float(height)))
        let luma = Float(self.luma.row(y).load(fromByteOffset: x, as: UInt8.self))
        let cbcr = self.chroma.row(y / 2)
        let xChroma = (x / 2) * 2
        let cb = Float(cbcr.load(fromByteOffset: xChroma, as: UInt8.self)) - 128
        let cr = Float(cbcr.load(fromByteOffset: xChroma + 1, as: UInt8.self)) - 128
        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let yValue = fullRange ? luma / 255 : (luma - 16) / 219
        let chromaScale: Float = fullRange ? 255 : 224
        return simd_clamp(SIMD3(yValue + 1.402 * cr / chromaScale,
                                yValue - (0.344136 * cb + 0.714136 * cr) / chromaScale,
                                yValue + 1.772 * cb / chromaScale), .zero, SIMD3(repeating: 1))
    }
}

extension BeamCameraPixels {
    func strongColorEdge(from origin: SIMD2<Float>, across direction: SIMD2<Float>) -> Float? {
        let end = origin + direction
        guard all(origin .>= .zero) && all(origin .< SIMD2(repeating: 1)),
              all(end .>= .zero) && all(end .< SIMD2(repeating: 1)) else { return nil }
        let bins = 8
        let first = color(uv: origin)
        let last = color(uv: origin + direction)
        let contrast = last - first
        let length = simd_length(contrast)
        guard length >= 0.26 else { return nil }
        let signedDirection = contrast / length
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: bins) { gradient in
            var previous = first
            var strongest = 0
            for i in 0..<bins {
                let next = i + 1 == bins ? last : color(uv: origin + direction * (Float(i + 1) / Float(bins)))
                gradient[i] = simd_dot(next - previous, signedDirection)
                if gradient[i] > gradient[strongest] { strongest = i }
                previous = next
            }
            let peak = gradient[strongest]
            guard (1..<bins - 1).contains(strongest), peak >= max(0.13, length * 0.36),
                  !(0..<bins).contains(where: { abs($0 - strongest) > 1 && gradient[$0] > peak * 0.53 }) else { return nil }
            let left = max(0, gradient[strongest - 1])
            let right = max(0, gradient[strongest + 1])
            return (Float(strongest) + 0.5 + (right - left) / (left + peak + right)) / Float(bins)
        }
    }
}

struct BeamLiDARPointCloudPair {
    var map: [BeamMetalPoint] = []
    var preview: [BeamMetalPoint] = []
}

struct BeamPointObservation {
    let point: BeamMetalPoint
    /// XYZ is the unit vector toward the camera. W is an integer-valued quality rank, with zero for old callers.
    let evidence: SIMD4<Float>
    let requiresConfirmation: Bool

    init(point: BeamMetalPoint, evidence: SIMD4<Float> = .zero, requiresConfirmation: Bool = false) {
        self.point = point
        self.evidence = evidence
        self.requiresConfirmation = requiresConfirmation
    }
}

struct BeamWeightedPointCloudPair {
    var observations: [BeamPointObservation] = []
    var preview: [BeamMetalPoint] = []
}

/// Offline experiments only. Live capture, pipe fitting and preview retain their own sampling rules.
enum ArchiveSampling {
    case stride2, full, adaptive

    // Adaptive starts with the production grid. A second, verification-only pass can add odd pixels.
    var step: Int { self == .full ? 1 : 2 }
}

extension BeamDepthPixels {
    private var sampledPointCount: Int { (width + 1) / 2 * ((height + 1) / 2) }

    func makePointCloud(geometry: BeamLiDARGeometry, color: BeamCameraPixels, filter: BeamDepthFilter,
                        hidingIsolatedPoints: Bool = false) -> [BeamMetalPoint] {
        makeArchivePointCloud(geometry: geometry, color: color, filter: filter, sampling: .stride2,
                              hidingIsolatedPoints: hidingIsolatedPoints)
    }

    func makeArchivePointCloud(geometry: BeamLiDARGeometry, color: BeamCameraPixels, filter: BeamDepthFilter,
                               sampling: ArchiveSampling, hidingIsolatedPoints: Bool = false) -> [BeamMetalPoint] {
        var points: [BeamMetalPoint] = []
        points.reserveCapacity(sampling == .full ? width * height : sampledPointCount)
        samplePoints(geometry: geometry, filter: filter, step: sampling.step, includeUnfilteredMap: !hidingIsolatedPoints,
                     includePreview: hidingIsolatedPoints, includeWeightedMap: false) { position, uv, _, _, _, _ in
            points.append(BeamMetalPoint(position: position, color: color.color(uv: uv)))
            return true
        }
        return points
    }

    func makeMapAndPreviewPointClouds(geometry: BeamLiDARGeometry, color: BeamCameraPixels,
                                      filter: BeamDepthFilter) -> BeamLiDARPointCloudPair {
        var pair = BeamLiDARPointCloudPair()
        pair.map.reserveCapacity(sampledPointCount)
        pair.preview.reserveCapacity(sampledPointCount)
        samplePoints(geometry: geometry, filter: filter, includeUnfilteredMap: true,
                     includePreview: true, includeWeightedMap: false) { position, uv, showInPreview, _, _, _ in
            let point = BeamMetalPoint(position: position, color: color.color(uv: uv))
            pair.map.append(point)
            if showInPreview { pair.preview.append(point) }
            return true
        }
        return pair
    }

    func makeWeightedMapAndPreviewPointClouds(geometry: BeamLiDARGeometry, color: BeamCameraPixels,
                                              filter: BeamDepthFilter, includePreview: Bool) -> BeamWeightedPointCloudPair {
        var pair = BeamWeightedPointCloudPair()
        pair.observations.reserveCapacity(sampledPointCount)
        if includePreview { pair.preview.reserveCapacity(sampledPointCount) }
        samplePoints(geometry: geometry, filter: filter, includeUnfilteredMap: false,
                     includePreview: includePreview, includeWeightedMap: true) { position, uv, showInPreview, evidence, nearCamera, _ in
            let point = BeamMetalPoint(position: position, color: color.color(uv: uv))
            if let evidence {
                pair.observations.append(BeamPointObservation(point: point, evidence: evidence,
                                                              requiresConfirmation: nearCamera))
            }
            if showInPreview { pair.preview.append(point) }
            return true
        }
        return pair
    }

    func visitUnfilteredPoints(geometry: BeamLiDARGeometry, filter: BeamDepthFilter,
                               _ visit: (SIMD3<Float>, SIMD2<Float>) -> Bool) {
        samplePoints(geometry: geometry, filter: filter, includeUnfilteredMap: true,
                     includePreview: false, includeWeightedMap: false) { position, uv, _, _, _, _ in
            visit(position, uv)
        }
    }

    func visitArchivePoints(geometry: BeamLiDARGeometry, filter: BeamDepthFilter, sampling: ArchiveSampling = .stride2,
                            _ visit: (SIMD3<Float>, SIMD2<Float>, Bool) -> Void) {
        var samplingFilter = filter
        if filter.confidence == 1 { samplingFilter.confidence = 0 }
        samplePoints(geometry: geometry, filter: samplingFilter, step: sampling.step, includeUnfilteredMap: true,
                     includePreview: false, includeWeightedMap: false) { position, uv, _, _, _, confidence in
            visit(position, uv, confidence.map { $0 < filter.confidence } ?? false)
            return true
        }
    }

    private func samplePoints(geometry: BeamLiDARGeometry, filter: BeamDepthFilter, step: Int = 2,
                              includeUnfilteredMap: Bool, includePreview: Bool, includeWeightedMap: Bool,
                              _ visit: (SIMD3<Float>, SIMD2<Float>, Bool, SIMD4<Float>?, Bool, UInt8?) -> Bool) {
        let camera = geometry.cameraToWorld.columns.3
        let cameraPosition = SIMD3(camera.x, camera.y, camera.z)
        for y in stride(from: 0, to: height, by: step) {
            let depths = samples.row(y)
            let confidence = self.confidence?.row(y)
            for x in stride(from: 0, to: width, by: step) {
                let meters = depths.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                let level = confidence?.load(fromByteOffset: x, as: UInt8.self)
                guard filter.accepts(meters, confidence: level) else { continue }
                var support = 0
                var supportedOnBothAxes = false
                if includeWeightedMap {
                    let horizontal = Int(matches(x - step, y, meters, 0.025, filter) ? 1 : 0) +
                        Int(matches(x + step, y, meters, 0.025, filter) ? 1 : 0)
                    let vertical = Int(matches(x, y - step, meters, 0.025, filter) ? 1 : 0) +
                        Int(matches(x, y + step, meters, 0.025, filter) ? 1 : 0)
                    support = horizontal + vertical
                    supportedOnBothAxes = horizontal > 0 && vertical > 0
                }
                // Use the established preview threshold for edge pixels even when collecting map evidence.
                let showInPreview = includePreview && (support > 0 ||
                    hasNearbyDepth(x: x, y: y, meters: meters, step: step, filter: filter))
                guard includeUnfilteredMap || showInPreview || supportedOnBothAxes else { continue }
                let uv = geometry.imageUV(x: x, y: y)
                guard let position = geometry.worldPoint(uv: uv, depth: meters) else { continue }

                var evidence: SIMD4<Float>?
                var nearCamera = false
                if supportedOnBothAxes {
                    let towardCamera = cameraPosition - position
                    let range = simd_length(towardCamera)
                    if range.isFinite, range > 0 {
                        // Confidence leads, then neighbor support, then distance in decimeter bins.
                        let rank = level.map { Int(min($0, 2)) + 1 } ?? 0
                        let distanceRank = 511 - Int(min(range * 10, 511))
                        let quality = rank * 4096 + support * 512 + distanceRank
                        evidence = SIMD4(towardCamera / range, Float(quality))
                        nearCamera = range < 0.4
                    }
                }
                guard includeUnfilteredMap || showInPreview || evidence != nil else { continue }
                guard visit(position, uv, showInPreview, evidence, nearCamera, level) else { return }
            }
        }
    }
}

#if os(iOS)
import ARKit

/// A synchronized capture without retaining the ARFrame or exposing pointers across callbacks.
struct BeamCaptureFrame {
    let timestamp: TimeInterval
    let capturedImage: CVPixelBuffer
    let depthMap: CVPixelBuffer?
    let confidenceMap: CVPixelBuffer?
    let cameraToWorld: simd_float4x4
    let intrinsics: simd_float3x3
    let imageSize: SIMD2<Int>
    let isTrackingNormally: Bool

    init(frame: ARFrame) {
        let camera = frame.camera
        timestamp = frame.timestamp
        capturedImage = frame.capturedImage
        depthMap = frame.sceneDepth?.depthMap
        confidenceMap = frame.sceneDepth?.confidenceMap
        cameraToWorld = camera.transform
        intrinsics = camera.intrinsics
        imageSize = SIMD2(Int(camera.imageResolution.width), Int(camera.imageResolution.height))
        if case .normal = camera.trackingState {
            isTrackingNormally = true
        } else {
            isTrackingNormally = false
        }
    }

    func geometry(for depth: BeamDepthPixels) -> BeamLiDARGeometry {
        BeamLiDARGeometry(intrinsics: intrinsics, imageSize: imageSize,
                          depthSize: SIMD2(depth.width, depth.height), cameraToWorld: cameraToWorld)
    }

    func withPixels<Result>(_ body: (BeamCameraPixels, BeamDepthPixels?) -> Result) -> Result? {
        let image = capturedImage
        let flags = CVPixelBufferLockFlags.readOnly
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
              format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferLockBaseAddress(image, flags) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, flags) }

        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
              CVPixelBufferGetWidthOfPlane(image, 0) == width, CVPixelBufferGetHeightOfPlane(image, 0) == height,
              CVPixelBufferGetWidthOfPlane(image, 1) == width / 2, CVPixelBufferGetHeightOfPlane(image, 1) == height / 2,
              let y = BeamPixelPlane.borrowed(CVPixelBufferGetBaseAddressOfPlane(image, 0),
                                              rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 0),
                                              widthBytes: width, height: height),
              let cbcr = BeamPixelPlane.borrowed(CVPixelBufferGetBaseAddressOfPlane(image, 1),
                                                 rowBytes: CVPixelBufferGetBytesPerRowOfPlane(image, 1),
                                                 widthBytes: width, height: height / 2) else { return nil }
        let color = BeamCameraPixels(luma: y, chroma: cbcr, width: width, height: height, format: format)

        return withDepth { body(color, $0) }
    }

    func withDepth<Result>(_ body: (BeamDepthPixels?) -> Result) -> Result {
        BeamDepthPixels.withLockedBuffers(depthMap, confidence: confidenceMap, body)
    }

    func makePointCloud(filter: BeamDepthFilter, hidingIsolatedPoints: Bool = false) -> [BeamMetalPoint] {
        guard isTrackingNormally else { return [] }
        return withPixels { color, depth in
            guard let depth else { return [] }
            return depth.makePointCloud(geometry: geometry(for: depth), color: color, filter: filter,
                                        hidingIsolatedPoints: hidingIsolatedPoints)
        } ?? []
    }

    func makeMapAndPreviewPointClouds(filter: BeamDepthFilter) -> BeamLiDARPointCloudPair {
        guard isTrackingNormally else { return BeamLiDARPointCloudPair() }
        return withPixels { color, depth in
            guard let depth else { return BeamLiDARPointCloudPair() }
            return depth.makeMapAndPreviewPointClouds(geometry: geometry(for: depth), color: color, filter: filter)
        } ?? BeamLiDARPointCloudPair()
    }

    func makeWeightedMapAndPreviewPointClouds(filter: BeamDepthFilter,
                                              includePreview: Bool) -> BeamWeightedPointCloudPair {
        guard isTrackingNormally else { return BeamWeightedPointCloudPair() }
        return withPixels { color, depth in
            guard let depth else { return BeamWeightedPointCloudPair() }
            return depth.makeWeightedMapAndPreviewPointClouds(geometry: geometry(for: depth), color: color,
                                                              filter: filter, includePreview: includePreview)
        } ?? BeamWeightedPointCloudPair()
    }
}
#endif
