// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// One instance per viewer and geometry revision. Build, query and purge on
/// the viewer's serial work queue. No raw RGB or borrowed planes are retained.
final class BeamObservationIndex {
    struct Bounds3D {
        let minimum: SIMD3<Float>
        let maximum: SIMD3<Float>

        init(center: SIMD3<Float>, radius: Float) {
            minimum = center - radius
            maximum = center + radius
        }

        init(minimum: SIMD3<Float>, maximum: SIMD3<Float>) {
            self.minimum = minimum
            self.maximum = maximum
        }

        func contains(_ point: SIMD3<Float>) -> Bool {
            all(point .>= minimum) && all(point .<= maximum)
        }

        fileprivate var corners: [SIMD4<Float>] {
            (0..<8).map { bits in
                SIMD4(bits & 1 == 0 ? minimum.x : maximum.x,
                      bits & 2 == 0 ? minimum.y : maximum.y,
                      bits & 4 == 0 ? minimum.z : maximum.z, 1)
            }
        }
    }

    struct FrameRef: Hashable, Codable {
        let pass: Int
        let block: Int
        let frame: Int
        let timestamp: TimeInterval
    }

    struct Observation {
        let position: SIMD3<Float>
        let normal: SIMD3<Float>?
        let confidence: UInt8?
        let pixel: SIMD2<Int>
        let frame: FrameRef
        let camera: SIMD3<Float>
        /// Half diagonal, in meters, of the measured depth pixel.
        let footprint: Float
    }

    enum Failure: Error {
        case staleGeometry, invalidBounds, tooManySamples
    }

    private struct Region {
        let x: Range<Int>
        let y: Range<Int>

        func expanded(by margin: Int, in size: SIMD2<Int>) -> Region {
            Region(x: max(0, x.lowerBound - margin)..<min(size.x, x.upperBound + margin),
                   y: max(0, y.lowerBound - margin)..<min(size.y, y.upperBound + margin))
        }

        func contains(_ other: Region) -> Bool {
            x.lowerBound <= other.x.lowerBound && x.upperBound >= other.x.upperBound &&
                y.lowerBound <= other.y.lowerBound && y.upperBound >= other.y.upperBound
        }
    }

    /// An inverse projection is a conservative spatial test even for scans
    /// with no upper depth limit. Compact frusta require only frame headers.
    private struct Entry {
        let ref: FrameRef
        let selectedBlock: Int
        let geometry: BeamLiDARGeometry
        let cameraFromWorld: simd_float4x4

        func region(_ corners: [SIMD4<Float>], filter: BeamDepthFilter) -> Region? {
            let size = geometry.depthSize
            let full = Region(x: 0..<size.x, y: 0..<size.y)
            let k = geometry.intrinsics.columns
            var lo = SIMD2<Float>(repeating: .infinity)
            var hi = SIMD2<Float>(repeating: -.infinity)
            var nearest = Float.infinity, farthest = -Float.infinity
            for corner in corners {
                let p = cameraFromWorld * corner
                let d = -p.z
                guard d.isFinite else { return full }
                nearest = min(nearest, d)
                farthest = max(farthest, d)
                guard d > 0.0001 else { continue }
                let uv = SIMD2((p.x / d * k.0.x + k.2.x) / Float(geometry.imageSize.x),
                               (k.2.y - p.y / d * k.1.y) / Float(geometry.imageSize.y))
                guard uv.x.isFinite && uv.y.isFinite else { return full }
                lo = simd_min(lo, uv)
                hi = simd_max(hi, uv)
            }
            if farthest < max(0, filter.minimum) - 0.0001 ||
                (filter.maximum > 0 && nearest > filter.maximum + 0.0001) { return nil }
            // The projection of a box crossing the camera plane is unbounded.
            guard nearest > 0.0001 else { return full }
            func clipped(_ low: Float, _ high: Float, _ length: Int) -> Range<Int>? {
                // Allow a whole pixel for rounding. Convert only clipped values to Int.
                let a = max(0, floor(low * Float(length)) - 1)
                let b = min(Float(length), ceil(high * Float(length)) + 1)
                guard b > a else { return nil }
                return Int(a)..<Int(b)
            }
            guard let x = clipped(lo.x, hi.x, size.x), let y = clipped(lo.y, hi.y, size.y) else { return nil }
            return Region(x: x, y: y)
        }
    }

    /// Keep a small border for the next drag and a one-pixel halo for normals.
    /// Always copy the requested rows. A Data slice could pin an entire RGB-D frame.
    private struct Patch {
        let region: Region
        let values: Data
        let hasConfidence: Bool
        var lastUse: UInt64

        init(region: Region, pixels: BeamDepthPixels, lastUse: UInt64) {
            self.region = region
            self.lastUse = lastUse
            hasConfidence = pixels.confidence != nil
            let count = region.x.count * region.y.count
            var packed = Data(capacity: count * (hasConfidence ? 5 : 4))
            func copy(_ plane: BeamPixelPlane, stride: Int) {
                for y in region.y {
                    let start = plane.row(y).advanced(by: region.x.lowerBound * stride)
                    packed.append(start.assumingMemoryBound(to: UInt8.self), count: region.x.count * stride)
                }
            }
            copy(pixels.samples, stride: 4)
            if let confidence = pixels.confidence { copy(confidence, stride: 1) }
            values = packed
        }

        func withPixels(_ visit: (BeamDepthPixels) throws -> Void) rethrows {
            let width = region.x.count, height = region.y.count
            try values.withUnsafeBytes { bytes in
                let start = bytes.baseAddress!
                let samples = BeamPixelPlane(address: start, rowBytes: width * 4, widthBytes: width * 4, height: height)
                let levels = hasConfidence ? BeamPixelPlane(address: start.advanced(by: width * height * 4),
                                                            rowBytes: width, widthBytes: width, height: height) : nil
                try visit(BeamDepthPixels(samples: samples, confidence: levels))
            }
        }
    }

    let key: BeamGeometryKey
    private let reader: BeamScanStore.Reader
    private let filter: BeamDepthFilter
    private let trajectoryID: String
    private let entries: [Entry]
    private let cacheByteLimit: Int
    private var patches: [FrameRef: Patch] = [:]
    private var sequence: UInt64 = 0
    private(set) var cachedBytes = 0

    init(reader: BeamScanStore.Reader, filter: BeamDepthFilter, trajectory: BeamScanTrajectory = .original,
         cacheByteLimit: Int = 8 * 1024 * 1024,
         while shouldContinue: () -> Bool = { true }) throws {
        self.reader = reader
        self.filter = filter
        self.trajectoryID = trajectory.identifier
        self.cacheByteLimit = max(0, cacheByteLimit)
        try trajectory.validate(reader: reader, while: shouldContinue)
        let initial = try BeamGeometryKey.make(reader: reader, filter: filter, trajectoryID: trajectory.identifier,
                                               while: shouldContinue)
        let passes = try reader.capturePasses(while: shouldContinue)
        var pass = 0
        var built: [Entry] = []
        try reader.forEachLocatedMetadata(while: shouldContinue) { selected, physical, ordinal, metadata in
            while pass < passes.count && passes[pass].blocks.upperBound <= physical { pass += 1 }
            guard pass < passes.count, passes[pass].blocks.contains(physical) else {
                throw BeamScanStore.StoreError.invalidCaptureHistory
            }
            let ref = FrameRef(pass: passes[pass].id, block: physical, frame: ordinal, timestamp: metadata.timestamp)
            let geometry = metadata.withCameraPose(trajectory.pose(at: built.count)).geometry
            built.append(Entry(ref: ref, selectedBlock: selected, geometry: geometry,
                               cameraFromWorld: geometry.cameraToWorld.inverse))
        }
        guard built.count == reader.summary.frameCount,
              try BeamGeometryKey.make(reader: reader, filter: filter, trajectoryID: trajectory.identifier,
                                       while: shouldContinue) == initial else {
            throw Failure.staleGeometry
        }
        key = initial
        entries = built
    }

    func purgeCache() {
        patches.removeAll()
        cachedBytes = 0
    }

    func candidates(in bounds: Bounds3D, key: BeamGeometryKey) throws -> [FrameRef] {
        try validate(key, while: { true })
        return try regions(in: bounds, while: { true }).map { $0.entry.ref }
    }

    private typealias Request = (entry: Entry, region: Region)

    private func regions(in bounds: Bounds3D, while shouldContinue: () -> Bool) throws -> [Request] {
        let corners = bounds.corners
        guard all(bounds.minimum .<= bounds.maximum),
              corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw Failure.invalidBounds
        }
        return try entries.compactMap { entry in
            guard shouldContinue() else { throw CancellationError() }
            guard let region = entry.region(corners, filter: filter) else { return nil }
            return (entry, region)
        }
    }

    private func validate(_ expected: BeamGeometryKey, while shouldContinue: () -> Bool) throws {
        guard shouldContinue() else { throw CancellationError() }
        guard expected == key, try BeamGeometryKey.make(reader: reader, filter: filter, trajectoryID: trajectoryID,
                                                        while: shouldContinue) == key else {
            throw Failure.staleGeometry
        }
    }

    /// Experimental, display-only patch. The base cloud and measurement LRU
    /// are untouched. Reserve space for the CPU array, a GPU copy, and a small
    /// screen-space depth/index buffer. As in block preview, decode at most one
    /// RGB-D frame at a time and release it before moving to the next source.
    func visibleDetail(near hit: SIMD3<Float>, viewProjection: simd_float4x4, key: BeamGeometryKey,
                       byteLimit: Int = 2 * 1024 * 1024, progress: Progress) throws -> [BeamMetalPoint] {
        let active = { !progress.isCancelled }
        try validate(key, while: active)
        let center = viewProjection * SIMD4(hit, 1)
        guard center.w.isFinite, center.w > 0, center.z >= 0, center.z <= center.w,
              abs(center.x) <= center.w, abs(center.y) <= center.w else { return [] }
        let budget = max(0, min(byteLimit, 2 * 1024 * 1024))
        let stride = MemoryLayout<BeamMetalPoint>.stride
        let side = Int(sqrt(Double(budget / (2 * stride + 16))))
        guard side >= 2 else { return [] }
        let bounds = Bounds3D(center: hit, radius: min(0.5, max(0.055, 0.55 * center.w)))
        let requests = try detailSources(hit: hit, bounds: bounds, viewProjection: viewProjection, while: active)
        guard !requests.isEmpty else { return [] }
        var indices = [Int32](repeating: -1, count: side * side)
        var nearest = [Float](repeating: .infinity, count: side * side)
        var points: [BeamMetalPoint] = []
        points.reserveCapacity(side * side)
        guard (points.capacity + side * side) * stride + indices.capacity * MemoryLayout<Int32>.stride
                + nearest.capacity * MemoryLayout<Float>.stride <= budget else { return [] }
        for request in requests {
            guard active() else { throw CancellationError() }
            try autoreleasepool {
                let entry = request.entry
                let frame = try reader.readFrame(inSelectedBlock: entry.selectedBlock, at: entry.ref.frame, while: active)
                guard frame.metadata.timestamp == entry.ref.timestamp else { throw Failure.staleGeometry }
                try frame.withPixels { color, depth in
                    let geometry = entry.geometry
                    guard geometry.depthSize == SIMD2(depth.width, depth.height) else { throw Failure.staleGeometry }
                    func value(_ x: Int, _ y: Int) -> Float? {
                        guard (0..<depth.width).contains(x), (0..<depth.height).contains(y) else { return nil }
                        let d = depth.samples.row(y).loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                        let level = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
                        return filter.accepts(d, confidence: level) ? d : nil
                    }
                    for y in request.region.y {
                        guard active() else { throw CancellationError() }
                        for x in request.region.x {
                            guard let d = value(x, y), let p = geometry.worldPoint(x: x, y: y, depth: d),
                                  bounds.contains(p) else { continue }
                            let clip = viewProjection * SIMD4(p, 1)
                            guard clip.w.isFinite, clip.w > 0, clip.z >= 0, clip.z <= clip.w,
                                  abs(clip.x) <= clip.w, abs(clip.y) <= clip.w else { continue }
                            let pixel = (SIMD2(clip.x, clip.y) / clip.w + 1) * (0.5 * Float(side))
                            let slot = min(Int(pixel.y), side - 1) * side + min(Int(pixel.x), side - 1)
                            guard clip.w < nearest[slot] else { continue }
                            func adjacent(_ u: Int, _ v: Int) -> Bool {
                                guard let z = value(u, v) else { return false }
                                return abs(d - z) <= 0.025
                            }
                            guard adjacent(x - 1, y) || adjacent(x + 1, y),
                                  adjacent(x, y - 1) || adjacent(x, y + 1) else { continue }
                            let point = BeamMetalPoint(position: p, color: color.color(uv: geometry.imageUV(x: x, y: y)))
                            if indices[slot] < 0 {
                                indices[slot] = Int32(points.count)
                                points.append(point)
                            } else {
                                points[Int(indices[slot])] = point
                            }
                            nearest[slot] = clip.w
                        }
                    }
                }
            }
        }
        try validate(key, while: active)
        return points
    }

    /// Rank only cameras that see this patch from the viewer's side. Keep
    /// six entries in total, independent of the number of archived frames.
    private func detailSources(hit: SIMD3<Float>, bounds: Bounds3D, viewProjection: simd_float4x4,
                               while shouldContinue: () -> Bool) throws -> [Request] {
        let columns = viewProjection.columns
        let forward = simd_normalize(SIMD3(columns.0.w, columns.1.w, columns.2.w))
        let corners = bounds.corners
        var best: [(request: Request, score: Float)] = []
        for entry in entries {
            guard shouldContinue() else { throw CancellationError() }
            guard let region = entry.region(corners, filter: filter) else { continue }
            let c = entry.geometry.cameraToWorld.columns.3
            let delta = hit - SIMD3(c.x, c.y, c.z)
            let range = simd_length(delta)
            guard range > 0.05 else { continue }
            let alignment = simd_dot(delta / range, forward)
            guard alignment > 0.5 else { continue }
            let g = entry.geometry
            let focal = g.intrinsics.columns.0.x * Float(g.depthSize.x) / Float(g.imageSize.x)
            let score = range / (focal * alignment * alignment)
            guard score.isFinite else { continue }
            let rank = best.firstIndex(where: { score < $0.score }) ?? best.count
            guard rank < 6 else { continue }
            best.insert(((entry, region), score), at: rank)
            if best.count > 6 { best.removeLast() }
        }
        return best.map(\.request)
    }

    private func store(_ pixels: BeamDepthPixels, for request: Request) {
        let region = request.region.expanded(by: 9, in: request.entry.geometry.depthSize)
        let bytes = region.x.count * region.y.count * (pixels.confidence == nil ? 4 : 5)
        guard bytes <= cacheByteLimit else { return }
        let ref = request.entry.ref
        cachedBytes -= patches.removeValue(forKey: ref)?.values.count ?? 0
        while cachedBytes > cacheByteLimit - bytes {
            guard let oldest = patches.min(by: { $0.value.lastUse < $1.value.lastUse })?.key else { break }
            cachedBytes -= patches.removeValue(forKey: oldest)?.values.count ?? 0
        }
        sequence &+= 1
        patches[ref] = Patch(region: region, pixels: pixels, lastUse: sequence)
        cachedBytes += bytes
    }

    /// Read only the affected depth payloads. Filtering in world coordinates
    /// after inverse projection keeps even odd pixels and points on the boundary.
    func samples(in bounds: Bounds3D, key: BeamGeometryKey, progress: Progress,
                 includeOccluder: (SIMD3<Float>) -> Bool = { _ in false }) throws -> [Observation] {
        let active = { !progress.isCancelled }
        try validate(key, while: active)
        let requests = try regions(in: bounds, while: active)
        var found: [Observation] = []
        var i = requests.startIndex
        while i < requests.endIndex {
            guard active() else { throw CancellationError() }
            let block = requests[i].entry.selectedBlock
            let start = i
            while i < requests.endIndex && requests[i].entry.selectedBlock == block { i += 1 }
            let group = requests[start..<i]
            if group.allSatisfy({ request in
                let halo = request.region.expanded(by: 1, in: request.entry.geometry.depthSize)
                return patches[request.entry.ref]?.region.contains(halo) == true
            }) {
                for request in group {
                    let ref = request.entry.ref
                    sequence &+= 1
                    patches[ref]?.lastUse = sequence
                    guard let patch = patches[ref] else { throw Failure.staleGeometry }
                    let origin = SIMD2(patch.region.x.lowerBound, patch.region.y.lowerBound)
                    try patch.withPixels { depth in
                        try collect(depth, origin: origin, request: request, bounds: bounds,
                                    includeOccluder: includeOccluder, while: active, into: &found)
                    }
                }
            } else {
                var next = start
                try reader.readDepthBlock(block, while: active, selecting: { ordinal in
                    next < i && requests[next].entry.ref.frame == ordinal
                }) { _, metadata, depth in
                    let request = requests[next]
                    guard metadata.timestamp == request.entry.ref.timestamp,
                          request.entry.geometry.depthSize == SIMD2(depth.width, depth.height) else {
                        throw Failure.staleGeometry
                    }
                    try collect(depth, origin: .zero, request: request, bounds: bounds,
                                includeOccluder: includeOccluder, while: active, into: &found)
                    store(depth, for: request)
                    next += 1
                }
                guard next == i else { throw Failure.staleGeometry }
            }
        }
        try validate(key, while: active)
        return found
    }

    private func collect(_ pixels: BeamDepthPixels, origin: SIMD2<Int>, request: Request, bounds: Bounds3D,
                         includeOccluder: (SIMD3<Float>) -> Bool, while shouldContinue: () -> Bool,
                         into result: inout [Observation]) throws {
        let geometry = request.entry.geometry
        let t = geometry.cameraToWorld.columns.3
        let camera = SIMD3(t.x, t.y, t.z)
        let k = geometry.intrinsics.columns
        let sx = Float(geometry.imageSize.x) / Float(geometry.depthSize.x) / k.0.x
        let sy = Float(geometry.imageSize.y) / Float(geometry.depthSize.y) / k.1.y
        let footprint = 0.5 * hypot(sx, sy)
        func sample(_ x: Int, _ y: Int) -> (Float, UInt8?)? {
            let u = x - origin.x, v = y - origin.y
            guard u >= 0 && u < pixels.width && v >= 0 && v < pixels.height else { return nil }
            let d = pixels.samples.row(v).loadUnaligned(fromByteOffset: u * 4, as: Float.self)
            let level = pixels.confidence?.row(v).load(fromByteOffset: u, as: UInt8.self)
            return filter.accepts(d, confidence: level) ? (d, level) : nil
        }
        for y in request.region.y {
            guard shouldContinue() else { throw CancellationError() }
            for x in request.region.x {
                guard let (d, level) = sample(x, y), let p = geometry.worldPoint(x: x, y: y, depth: d),
                      bounds.contains(p) || includeOccluder(p) else { continue }
                // Bound the output as well. Never trim a query and call it complete.
                guard result.count < 65_536 else { throw Failure.tooManySamples }
                func neighbor(_ u: Int, _ v: Int) -> SIMD3<Float>? {
                    guard let (z, _) = sample(u, v), abs(z - d) <= min(0.025, 2 * d * footprint) else { return nil }
                    return geometry.worldPoint(x: u, y: v, depth: z)
                }
                var normal: SIMD3<Float>?
                if let left = neighbor(x - 1, y), let right = neighbor(x + 1, y),
                   let top = neighbor(x, y - 1), let bottom = neighbor(x, y + 1) {
                    let n = simd_cross(right - left, top - bottom)
                    let length = simd_length(n)
                    if length.isFinite && length > 0 {
                        normal = n / (simd_dot(n, camera - p) < 0 ? -length : length)
                    }
                }
                result.append(Observation(position: p, normal: normal, confidence: level, pixel: SIMD2(x, y),
                                          frame: request.entry.ref, camera: camera, footprint: footprint * d))
            }
        }
    }
}
