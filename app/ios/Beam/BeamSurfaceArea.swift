// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import simd

enum BeamSurfaceArea {
    struct Measurement {
        let squareMeters: Float
        let center: SIMD3<Float>
    }

    private static let minimumVertexSeparation = 0.002
    private static let minimumArea = 0.0001
    private static let intersectionTolerance = 0.000001

    /// Measures the simple polygon described by the ordered boundary. The last
    /// point connects to the first implicitly. Coordinates and area are metric.
    static func measure(_ points: [SIMD3<Float>]) -> Measurement? {
        guard (3...64).contains(points.count), points.allSatisfy(finite) else { return nil }
        let vertices = points.map { SIMD3<Double>($0) }
        let origin = vertices.reduce(.zero, +) / Double(vertices.count)
        let local = vertices.map { $0 - origin }

        // Newell's area vector is independent of the starting vertex and works
        // for concave contours. Center first to avoid world-position cancellation.
        var areaVector = SIMD3<Double>.zero
        var extentSquared = 0.0
        for index in local.indices {
            let a = local[index], b = local[(index + 1) % local.count]
            areaVector += simd_cross(a, b)
            extentSquared = max(extentSquared, simd_length_squared(a))
        }
        guard simd_length(areaVector) >= 2 * minimumArea else { return nil }
        let boundaryNormal = simd_normalize(areaVector)
        let normal = local.count > 4 ? fittedNormal(local, near: boundaryNormal) : boundaryNormal

        // Allow sensor noise, with tighter limits on small contours so a warped
        // shape cannot count as planar simply because it is small.
        let span = 2 * extentSquared.squareRoot()
        let maximumDeviation = min(local.count > 4 ? 0.045 : 0.025, max(0.004, span * 0.04))
        let maximumRMS = min(local.count > 4 ? 0.027 : 0.015, max(0.0024, span * 0.025))
        var deviationSquared = 0.0
        for point in local {
            let deviation = simd_dot(point, normal)
            guard abs(deviation) <= maximumDeviation else { return nil }
            deviationSquared += deviation * deviation
        }
        guard deviationSquared / Double(local.count) <= maximumRMS * maximumRMS else { return nil }

        let axis: SIMD3<Double> = abs(normal.y) < 0.8 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, normal))
        let v = simd_cross(normal, u)
        let boundary = local.map { SIMD2(simd_dot(u, $0), simd_dot(v, $0)) }
        guard isSimple(boundary) else { return nil }

        var twiceArea = 0.0
        var centroid = SIMD2<Double>.zero
        for index in boundary.indices {
            let a = boundary[index], b = boundary[(index + 1) % boundary.count]
            let weight = cross(a, b)
            twiceArea += weight
            centroid += (a + b) * weight
        }
        let area = Float(abs(twiceArea) * 0.5)
        guard area.isFinite, abs(twiceArea) >= 2 * minimumArea else { return nil }
        centroid /= 3 * twiceArea
        let center = SIMD3<Float>(origin + u * centroid.x + v * centroid.y)
        guard finite(center) else { return nil }
        return Measurement(squareMeters: area, center: center)
    }

    /// Fit the deviation from the boundary plane to all vertices by least squares.
    private static func fittedNormal(_ points: [SIMD3<Double>], near normal: SIMD3<Double>) -> SIMD3<Double> {
        let axis: SIMD3<Double> = abs(normal.y) < 0.8 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, normal))
        let v = simd_cross(normal, u)
        var xx = 0.0, xy = 0.0, yy = 0.0, xz = 0.0, yz = 0.0
        for point in points {
            let x = simd_dot(point, u), y = simd_dot(point, v), z = simd_dot(point, normal)
            xx += x * x
            xy += x * y
            yy += y * y
            xz += x * z
            yz += y * z
        }
        let determinant = xx * yy - xy * xy
        guard determinant > 1e-12 else { return normal }
        let slopeX = (yy * xz - xy * yz) / determinant
        let slopeY = (xx * yz - xy * xz) / determinant
        return simd_normalize(normal - slopeX * u - slopeY * v)
    }

    private static func isSimple(_ points: [SIMD2<Double>]) -> Bool {
        let count = points.count
        for i in 0..<count {
            let a = points[i], b = points[(i + 1) % count], c = points[(i + 2) % count]
            for j in (i + 1)..<count {
                guard simd_distance_squared(a, points[j]) >= minimumVertexSeparation * minimumVertexSeparation else {
                    return false
                }
            }
            // Consecutive edges may be collinear if they keep moving forward.
            if orientation(a, b, c) == 0, simd_dot(b - a, c - b) < 0 { return false }
        }
        for i in 0..<(count - 2) {
            for j in (i + 2)..<count where i != 0 || j != count - 1 {
                if intersects(points[i], points[i + 1], points[j], points[(j + 1) % count]) { return false }
            }
        }
        return true
    }

    private static func intersects(_ a: SIMD2<Double>, _ b: SIMD2<Double>,
                                   _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Bool {
        let cSide = orientation(a, b, c), dSide = orientation(a, b, d)
        let aSide = orientation(c, d, a), bSide = orientation(c, d, b)
        if cSide * dSide < 0 && aSide * bSide < 0 { return true }
        return (cSide == 0 && withinBounds(c, a, b))
            || (dSide == 0 && withinBounds(d, a, b))
            || (aSide == 0 && withinBounds(a, c, d))
            || (bSide == 0 && withinBounds(b, c, d))
    }

    private static func withinBounds(_ point: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Bool {
        let tolerance = intersectionTolerance
        return point.x >= min(a.x, b.x) - tolerance && point.x <= max(a.x, b.x) + tolerance
            && point.y >= min(a.y, b.y) - tolerance && point.y <= max(a.y, b.y) + tolerance
    }

    private static func orientation(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Int {
        let edge = b - a
        let distance = cross(edge, c - a) / simd_length(edge)
        if distance > intersectionTolerance { return 1 }
        if distance < -intersectionTolerance { return -1 }
        return 0
    }

    private static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        a.x * b.y - a.y * b.x
    }

    private static func finite(_ point: SIMD3<Float>) -> Bool {
        point.x.isFinite && point.y.isFinite && point.z.isFinite
    }
}
