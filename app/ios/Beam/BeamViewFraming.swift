// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Fit the current Metal perspective without changing the scan or orbit angles.
enum BeamViewFraming {
    static let projectionScale: Float = 1.73
    static let near: Float = 0.025

    enum Mode { case all, main }

    struct Viewport {
        let size: CGSize
        /// Unobstructed rectangle in view points, with the origin at the top left.
        let safeArea: CGRect
        let padding: CGFloat

        init(size: CGSize, safeArea: CGRect, padding: CGFloat = 8) {
            self.size = size
            self.safeArea = safeArea
            self.padding = padding
        }
    }

    struct Orientation {
        let yaw: Float
        let pitch: Float
    }

    struct CameraFit {
        let center: SIMD3<Float>
        let distance: Float
    }

    /// The model renderer retains triangle buffers, not a second point array.
    /// Enclosing its eight bounding corners also encloses every triangle.
    static func fit(center: SIMD3<Float>, extent: SIMD3<Float>, viewport: Viewport,
                    orientation: Orientation) -> CameraFit? {
        guard all(extent .>= 0) else { return nil }
        let corners = (0..<8).map { i -> BeamMetalPoint in
            let half = SIMD3<Float>(i & 1 == 0 ? -0.5 : 0.5, i & 2 == 0 ? -0.5 : 0.5, i & 4 == 0 ? -0.5 : 0.5)
            return BeamMetalPoint(position: center + half * extent, color: .zero)
        }
        return fit(points: corners, viewport: viewport, orientation: orientation, mode: .all)
    }

    /// The default preview has one vote per occupied cell. Optional weights
    /// affect only the experimental central framing, never Show All.
    static func fit(points: [BeamMetalPoint], viewport: Viewport, orientation: Orientation, mode: Mode,
                    weights: [Float]? = nil) -> CameraFit? {
        let size = viewport.size
        let area = CGRect(origin: .zero, size: size).intersection(viewport.safeArea)
        guard !points.isEmpty, size.width.isFinite, size.height.isFinite, viewport.padding.isFinite,
              viewport.padding >= 0, !area.isNull, !area.isEmpty,
              area.width > 2 * viewport.padding, area.height > 2 * viewport.padding,
              orientation.yaw.isFinite, orientation.pitch.isFinite else { return nil }
        let safe = area.insetBy(dx: viewport.padding, dy: viewport.padding)
        let focal = CGFloat(projectionScale) * min(size.width, size.height) * 0.5
        let left = Float((safe.minX - size.width * 0.5) / focal)
        let right = Float((safe.maxX - size.width * 0.5) / focal)
        let top = Float((size.height * 0.5 - safe.minY) / focal)
        let bottom = Float((size.height * 0.5 - safe.maxY) / focal)
        guard right > left, top > bottom else { return nil }
        let yaw = orientation.yaw, pitch = orientation.pitch
        let back = SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
        let horizontal = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let vertical = simd_cross(back, horizontal)

        // Perspective half-spaces expressed as linear support functions.
        // For example x - eye.x <= right * (eye.z - z) means
        // eye.x >= max(x + right*z) - right*eye.z.
        func supports(_ point: BeamMetalPoint) -> SIMD8<Float> {
            let p = point.position
            let world = SIMD3(p.x, p.y, p.z)
            let x = simd_dot(horizontal, world), y = simd_dot(vertical, world), z = simd_dot(back, world)
            return SIMD8(x + right * z, -x - left * z, y + top * z, -y - bottom * z, z, -z, 0, 0)
        }
        var lower = SIMD8<Float>(repeating: .infinity)
        var limit = SIMD8<Float>(repeating: -.infinity)
        for point in points {
            let values = supports(point)
            for i in 0..<6 {
                guard values[i].isFinite else { return nil }
                lower[i] = min(lower[i], values[i])
                limit[i] = max(limit[i], values[i])
            }
        }
        if mode == .main {
            guard weights == nil || weights?.count == points.count else { return nil }
            // Upper 99th percentile per supporting plane. Store each bin's
            // outermost measured value to err toward showing more geometry.
            let bins = 2048
            var mass = [Double](repeating: 0, count: 6 * bins)
            var outer = [Float](repeating: -.infinity, count: 6 * bins)
            var total: Double = 0
            let span = limit - lower
            for index in points.indices {
                let weight = Double(weights?[index] ?? 1)
                guard weight >= 0, weight.isFinite else { return nil }
                if weight == 0 { continue }
                total += weight
                let values = supports(points[index])
                for i in 0..<6 where span[i] > 0 && span[i].isFinite {
                    let unit = (values[i] - lower[i]) / span[i]
                    let slot = i * bins + min(bins - 1, Int(unit * Float(bins)))
                    mass[slot] += weight
                    outer[slot] = max(outer[slot], values[i])
                }
            }
            if total > 0 {
                for i in 0..<6 where span[i] > 0 && span[i].isFinite {
                    var tail = 0.0
                    for j in (i * bins..<(i + 1) * bins).reversed() {
                        tail += mass[j]
                        if tail > total * 0.01 {
                            limit[i] = outer[j]
                            break
                        }
                    }
                }
            }
        }
        let middleZ = (limit[4] - limit[5]) * 0.5
        // Symmetric depth about middleZ keeps all included points inside
        // the far plane max(100, 4*distance). Give the near plane 1 cm spare.
        let eyeZ = max(limit[4] + near + 0.01, middleZ + 0.35,
                       (limit[0] + limit[1]) / (right - left), (limit[2] + limit[3]) / (top - bottom))
        let x = (limit[0] - limit[1] - (right + left) * eyeZ) * 0.5
        let y = (limit[2] - limit[3] - (top + bottom) * eyeZ) * 0.5
        let center = horizontal * x + vertical * y + back * middleZ
        let distance = eyeZ - middleZ
        guard distance > near, distance.isFinite, center.x.isFinite, center.y.isFinite, center.z.isFinite else { return nil }
        return CameraFit(center: center, distance: distance)
    }
}
