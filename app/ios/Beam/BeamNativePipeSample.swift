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
import simd

/// Fit the cylinder against measured depth from overlapping camera views, independently of
/// preview decimation and regardless of whether the clean model is displayed.
enum BeamNativePipeSample {
    static func fit(reader: BeamScanStore.Reader, at seed: SIMD3<Float>, filter: BeamDepthFilter,
                    trajectory: BeamScanTrajectory = .original, isCancelled: () -> Bool) throws -> BeamPipeFitter.Fit? {
        try axisDiagnostics(reader: reader, at: seed, filter: filter, trajectory: trajectory, isCancelled: isCancelled)?.corrected
    }

    struct AxisDiagnostics {
        let support: BeamPipeFitter.AxisSupport
        let heldOut: PhotoControl?

        var original: BeamPipeFitter.Fit { support.fit }
        var corrected: BeamPipeFitter.Fit {
            guard let shift = heldOut?.shift else { return original }
            return support.translated(by: shift)
        }
    }

    struct PhotoControl {
        let medianBefore: Float
        let medianAfter: Float
        let improvedViews: Int
        let totalViews: Int
        let shift: SIMD3<Float>?
    }

    static func axisDiagnostics(reader: BeamScanStore.Reader, at seed: SIMD3<Float>, filter: BeamDepthFilter,
                                trajectory: BeamScanTrajectory = .original, isCancelled: () -> Bool) throws -> AxisDiagnostics? {
        let (samples, _) = try samples(reader: reader, at: seed, filter: filter, trajectory: trajectory,
                                       includeViews: false, isCancelled: isCancelled)
        guard let support = BeamPipeFitter.axisSupport(samples: samples, near: seed) else { return nil }
        let control = try refineFromPhotos(support.fit, reader: reader, filter: filter,
                                           trajectory: trajectory, isCancelled: isCancelled)
        try trajectory.validate(reader: reader, while: { !isCancelled() })
        return AxisDiagnostics(support: support, heldOut: control)
    }

    static func section(reader: BeamScanStore.Reader, at seed: SIMD3<Float>, filter: BeamDepthFilter,
                        trajectory: BeamScanTrajectory = .original, timing: BeamPipeFitter.SectionTiming? = nil,
                        isCancelled: () -> Bool) throws -> BeamPipeFitter.Section? {
        timing?.start(version: reader.archiveVersion)
        var outcome = "error"
        var result: BeamPipeFitter.Section?
        defer { timing?.finish(isCancelled() ? "cancelled" : outcome, result: result, at: seed) }
        let (samples, views) = try samples(reader: reader, at: seed, filter: filter, trajectory: trajectory,
                                           includeViews: true, timing: timing, isCancelled: isCancelled)
        timing?.sampleCount = samples.count
        timing?.enter(.axis)
        guard let fit = BeamPipeFitter.fit(samples: samples, near: seed, timing: timing) else {
            outcome = "no_axis"
            return nil
        }
        timing?.enter(.section)
        let section = BeamPipeFitter.section(samples: samples, near: seed, axis: fit.end - fit.start,
                                             views: views, timing: timing, isCancelled: isCancelled)
        timing?.enter(.validation)
        try trajectory.validate(reader: reader, while: { !isCancelled() })
        result = section
        outcome = section == nil ? "no_section" : "measured"
        return section
    }

    struct PhotoAxisPlane {
        let normal: SIMD3<Float>
        let distance: Float
    }

    /// Solve only for translation across the measured axis. Test the translation
    /// on each held-out view before using all the accepted views together.
    static func photoAxisOffset(_ planes: [PhotoAxisPlane], for fit: BeamPipeFitter.Fit) -> SIMD3<Float>? {
        photoControl(planes, for: fit)?.shift
    }

    private static func photoControl(_ planes: [PhotoAxisPlane], for fit: BeamPipeFitter.Fit) -> PhotoControl? {
        guard planes.count >= 5, fit.length >= 0.12 else { return nil }
        let center = (fit.start + fit.end) / 2
        let axis = (fit.end - fit.start) / fit.length
        let reference = abs(axis.y) < 0.85 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, reference))
        let v = simd_cross(axis, u)
        let equations = planes.map { plane in
            (a: SIMD2(simd_dot(plane.normal, u), simd_dot(plane.normal, v)),
             b: plane.distance - simd_dot(plane.normal, center))
        }
        func solve(excluding skip: Int?) -> SIMD2<Float>? {
            var uu: Float = 0, vv: Float = 0, uv: Float = 0
            var rhs = SIMD2<Float>.zero
            for (index, equation) in equations.enumerated() where index != skip {
                let a = equation.a
                uu += a.x * a.x
                vv += a.y * a.y
                uv += a.x * a.y
                rhs += a * equation.b
            }
            let determinant = uu * vv - uv * uv
            let trace = uu + vv
            guard determinant > 0.035 * trace * trace else { return nil }
            return SIMD2(vv * rhs.x - uv * rhs.y, uu * rhs.y - uv * rhs.x) / determinant
        }
        let maximumShift = min(0.022, fit.outsideDiameter * 0.28)
        var before: [Float] = [], after: [Float] = []
        for (index, equation) in equations.enumerated() {
            guard let candidate = solve(excluding: index), simd_length(candidate) <= maximumShift else { return nil }
            before.append(abs(equation.b))
            after.append(abs(simd_dot(equation.a, candidate) - equation.b))
        }
        let initialError = before.sorted()[before.count / 2], error = after.sorted()[after.count / 2]
        let improvedViews = zip(before, after).filter { $0.0 > $0.1 }.count
        var offset: SIMD3<Float>?
        if error <= 0.7 * initialError, initialError - error >= 0.0015,
           improvedViews * 4 >= planes.count * 3,
           let shift = solve(excluding: nil), simd_length(shift) <= maximumShift {
            offset = u * shift.x + v * shift.y
        }
        return PhotoControl(medianBefore: initialError, medianAfter: error,
                            improvedViews: improvedViews, totalViews: planes.count, shift: offset)
    }

    private static func refineFromPhotos(_ fit: BeamPipeFitter.Fit, reader: BeamScanStore.Reader,
                                         filter: BeamDepthFilter, trajectory: BeamScanTrajectory,
                                         isCancelled: () -> Bool) throws -> PhotoControl? {
        guard fit.length >= 0.12 else { return nil }
        let middle = (fit.start + fit.end) / 2
        let axis = (fit.end - fit.start) / fit.length
        var planes: [PhotoAxisPlane] = []
        var attempted: [SIMD3<Float>] = []
        var ordinal = 0
        var selected: BeamLiDARGeometry?
        try reader.forEachSelectedFrame(while: { !isCancelled() }, selecting: { metadata in
            defer { ordinal += 1 }
            guard attempted.count < 20, planes.count < 10 else { return false }
            let geometry = metadata.withCameraPose(trajectory.pose(at: ordinal)).geometry
            let camera = geometry.cameraToWorld.columns.3
            let eye = SIMD3(camera.x, camera.y, camera.z)
            let offset = eye - middle
            let range = simd_length(offset)
            guard (0.35...3.5).contains(range), abs(simd_dot(offset / range, axis)) < 0.78,
                  Self.project(middle, through: geometry) != nil,
                  attempted.allSatisfy({ simd_distance_squared($0, eye) >= 0.12 * 0.12 }) else { return false }
            attempted.append(eye)
            selected = geometry
            return true
        }) { frame in
            guard let selected else { throw BeamScanStore.StoreError.invalidIndex }
            if let plane = frame.withPixels({ color, depth in
                photoPlane(fit, geometry: selected, color: color, depth: depth, filter: filter)
            }) {
                planes.append(plane)
            }
        }
        return photoControl(planes, for: fit)
    }

    private static func project(_ world: SIMD3<Float>, through geometry: BeamLiDARGeometry,
                                toCamera: simd_float4x4? = nil) -> SIMD3<Float>? {
        let camera = (toCamera ?? geometry.cameraToWorld.inverse) * SIMD4(world, 1)
        let z = -camera.z
        guard z > 0.25 else { return nil }
        let k = geometry.intrinsics
        let pixel = SIMD2(k[0].x * camera.x / z + k[2].x, k[2].y - k[1].y * camera.y / z)
        let bounds = SIMD2<Float>(geometry.imageSize)
        guard all(pixel .>= .zero), all(pixel .< bounds) else { return nil }
        return SIMD3(pixel.x, pixel.y, z)
    }

    private static func photoPlane(_ fit: BeamPipeFitter.Fit, geometry: BeamLiDARGeometry, color: BeamCameraPixels,
                                   depth: BeamDepthPixels, filter: BeamDepthFilter) -> PhotoAxisPlane? {
        guard let confidence = depth.confidence else { return nil }
        let pose = geometry.cameraToWorld.columns
        let toCamera = geometry.cameraToWorld.inverse
        let eye = SIMD3(pose.3.x, pose.3.y, pose.3.z)
        let axis = (fit.end - fit.start) / fit.length
        let toEye = eye - fit.start
        let radial = toEye - simd_dot(axis, toEye) * axis
        let radius = fit.outsideDiameter / 2, distance = simd_length(radial)
        guard distance > 3 * radius else { return nil }
        let toward = radial / distance
        let transverse = simd_cross(axis, toward) * radius * sqrt(1 - pow(radius / distance, 2))
        let tangent = toward * (radius * radius / distance)
        let bounds = SIMD2<Float>(geometry.imageSize)

        var centers: [SIMD2<Float>] = []
        var shifts: [Float] = []
        for fraction: Float in [0.14, 0.26, 0.38, 0.50, 0.62, 0.74, 0.86] {
            let world = fit.start + (fit.end - fit.start) * fraction
            guard let main = project(world, through: geometry, toCamera: toCamera),
                  let face = project(world + toward * radius, through: geometry, toCamera: toCamera),
                  let a = project(world + tangent - transverse, through: geometry, toCamera: toCamera),
                  let b = project(world + tangent + transverse, through: geometry, toCamera: toCamera) else { continue }
            let x = Int(face.x / bounds.x * Float(depth.width)), y = Int(face.y / bounds.y * Float(depth.height))
            let measured = depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
            let level = confidence.row(y).load(fromByteOffset: x, as: UInt8.self)
            guard level >= 2, filter.accepts(measured, confidence: level),
                  abs(measured - face.z) <= min(0.047, max(0.02, radius * 0.8)) else { continue }
            let left = SIMD2(a.x, a.y), right = SIMD2(b.x, b.y)
            let width = simd_distance(left, right)
            guard width >= 24 else { continue }
            let across = (right - left) / width
            let window = min(26, width * 0.26)
            let l = (left - across * window) / bounds
            let r = (right + across * window) / bounds
            let span = across * (2 * window) / bounds
            guard let lower = color.strongColorEdge(from: l, across: span),
                  let upper = color.strongColorEdge(from: r, across: -span) else { continue }
            let shiftLeft = (lower * 2 - 1) * window
            let shiftRight = (1 - upper * 2) * window
            guard abs(shiftLeft - shiftRight) <= width * 0.20 else { continue }
            let shift = (shiftLeft + shiftRight) / 2
            centers.append(SIMD2(main.x, main.y) + across * shift)
            shifts.append(shift / width)
        }
        guard let first = centers.first, let last = centers.last, centers.count >= 3,
              shifts.max()! - shifts.min()! <= 0.15, simd_distance(first, last) >= 24 else { return nil }
        let k = geometry.intrinsics
        func ray(_ pixel: SIMD2<Float>) -> SIMD3<Float> {
            SIMD3((pixel.x - k[2].x) / k[0].x, (k[2].y - pixel.y) / k[1].y, -1)
        }
        let local = simd_normalize(simd_cross(ray(first), ray(last)))
        let oriented = geometry.cameraToWorld * SIMD4(local, 0)
        let normal = SIMD3(oriented.x, oriented.y, oriented.z)
        guard abs(simd_dot(normal, axis)) < 0.012 else { return nil }
        return PhotoAxisPlane(normal: normal, distance: simd_dot(normal, eye))
    }

    private static func samples(reader: BeamScanStore.Reader, at seed: SIMD3<Float>, filter: BeamDepthFilter,
                                trajectory: BeamScanTrajectory, includeViews: Bool,
                                timing: BeamPipeFitter.SectionTiming? = nil,
                                isCancelled: () -> Bool) throws -> ([BeamPipeFitter.Sample], BeamPipeFitter.SectionViews?) {
        try trajectory.validate(reader: reader, while: { !isCancelled() })
        var neighborhood = BeamPipeFitter.Neighborhood(near: seed)
        var views = includeViews ? BeamPipeFitter.SectionViews(near: seed) : nil
        let radius = BeamPipeFitter.Neighborhood.radius
        var ordinal = 0
        try reader.forEachDepthFrame(while: { !isCancelled() }, selecting: { metadata in
            defer { ordinal += 1 }
            timing?.scannedFrames += 1
            let geometry = metadata.withCameraPose(trajectory.pose(at: ordinal)).geometry
            return samplingWindow(for: geometry, near: seed, radius: radius)
        }) { window, image in
            timing?.enter(.normals)
            timing?.depthFrames += 1
            defer { timing?.enter(.read) }
            let geometry = window.geometry
            let camera = geometry.cameraToWorld.columns.3
            let origin = SIMD3(camera.x, camera.y, camera.z)
            views?.beginFrame(from: origin)
            func sample(_ x: Int, _ y: Int) -> (SIMD3<Float>, Float)? {
                let z = image.samples.row(y).loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                let confidence = image.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
                guard filter.accepts(z, confidence: confidence),
                      let point = geometry.worldPoint(x: x, y: y, depth: z) else { return nil }
                return (point, z)
            }
            for y in window.y {
                if isCancelled() { throw CancellationError() }
                for x in window.x {
                    guard let (point, z) = sample(x, y),
                          simd_distance_squared(point, seed) < radius * radius,
                          let (left, zl) = sample(x - 1, y), let (right, zr) = sample(x + 1, y),
                          let (upper, zu) = sample(x, y - 1), let (lower, zd) = sample(x, y + 1) else { continue }
                    let tolerance = max(0.018, z * 0.012)
                    guard max(abs(zl - z), abs(zr - z), abs(zu - z), abs(zd - z)) <= tolerance else { continue }
                    let cross = simd_cross(right - left, upper - lower)
                    let magnitude = simd_length(cross)
                    guard magnitude.isFinite, magnitude > 0.000001 else { continue }
                    let facing = simd_dot(cross, origin - point) > 0 ? 1 / magnitude : -1 / magnitude
                    let pointSample = BeamPipeFitter.Sample(position: point, normal: cross * facing)
                    views?.insert(pointSample)
                    neighborhood.insert(pointSample)
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        return (neighborhood.samples, views)
    }

    private struct SamplingWindow {
        let geometry: BeamLiDARGeometry
        let x: ClosedRange<Int>
        let y: ClosedRange<Int>
    }

    private static func samplingWindow(for geometry: BeamLiDARGeometry, near seed: SIMD3<Float>, radius: Float)
        -> SamplingWindow? {
        let target = geometry.cameraToWorld.inverse * SIMD4(seed, 1)
        guard -target.z + radius > 0 else { return nil }
        let bounds = -target.z > radius
            ? Self.bounds(around: target, radius: radius, geometry: geometry)
            : (x0: 1, x1: geometry.depthSize.x - 2, y0: 1, y1: geometry.depthSize.y - 2)
        guard bounds.x0 <= bounds.x1, bounds.y0 <= bounds.y1 else { return nil }
        return SamplingWindow(geometry: geometry, x: bounds.x0...bounds.x1, y: bounds.y0...bounds.y1)
    }

    private static func bounds(around target: SIMD4<Float>, radius: Float, geometry: BeamLiDARGeometry)
        -> (x0: Int, x1: Int, y0: Int, y1: Int) {
        let intrinsics = geometry.intrinsics
        let scale = SIMD2<Float>(geometry.depthSize) / SIMD2<Float>(geometry.imageSize)
        let focal = SIMD2(intrinsics.columns.0.x, intrinsics.columns.1.y)
        let center = SIMD2(intrinsics.columns.2.x, intrinsics.columns.2.y)
        let x = target.x, y = -target.y
        // Bound the whole target sphere by its camera-space box before projection.
        let near = -target.z - radius, far = -target.z + radius
        func interval(_ axis: Float, _ component: Int) -> (Int, Int) {
            let values = [(axis - radius) / near, (axis - radius) / far,
                          (axis + radius) / near, (axis + radius) / far]
            let a = (values.min()! * focal[component] + center[component]) * scale[component]
            let b = (values.max()! * focal[component] + center[component]) * scale[component]
            let limit = Float(geometry.depthSize[component])
            guard a.isFinite, b.isFinite else { return (1, 0) }
            return (max(1, Int(min(limit, max(0, floor(a))))),
                    min(Int(limit) - 2, Int(max(0, min(limit, ceil(b))))))
        }
        let horizontal = interval(x, 0), vertical = interval(y, 1)
        return (horizontal.0, horizontal.1, vertical.0, vertical.1)
    }
}
