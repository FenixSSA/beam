// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import simd

@main
struct BeamSurfaceAreaTests {
    static func main() {
        let square: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(2, 0, 0), SIMD3(2, 0, 3), SIMD3(0, 0, 3)]
        check(square, area: 6, center: SIMD3(1, 0, 1.5))
        check(Array(square.reversed()), area: 6, center: SIMD3(1, 0, 1.5))
        check(Array(square.dropFirst()) + [square[0]], area: 6, center: SIMD3(1, 0, 1.5))
        check(square.map { SIMD3($0.x, $0.z, 0) }, area: 6, center: SIMD3(1, 1.5, 0))
        check(Array(square.prefix(3)), area: 3, center: SIMD3(4.0 / 3, 0, 1))

        let offset = SIMD3<Float>(103, -7, 62)
        let u = simd_normalize(SIMD3<Float>(1, 1, 0))
        let v = simd_normalize(SIMD3<Float>(-1, 1, 2))
        check(square.map { offset + $0.x * u + $0.z * v }, area: 6, center: offset + u + 1.5 * v)

        let concave: [SIMD3<Float>] = [
            SIMD3(0, 0, 0), SIMD3(3, 0, 0), SIMD3(3, 0, 1),
            SIMD3(1, 0, 1), SIMD3(1, 0, 3), SIMD3(0, 0, 3)
        ]
        check(concave, area: 5, center: SIMD3(1.1, 0, 1.1))
        let withMidpoint = [square[0], SIMD3<Float>(1, 0, 0)] + Array(square.dropFirst())
        check(withMidpoint, area: 6, center: SIMD3(1, 0, 1.5))

        let sixCorners: [SIMD3<Float>] = [
            SIMD3(0, 0.024, 0), SIMD3(1, -0.033, 0), SIMD3(2, 0.024, 0),
            SIMD3(2, 0.020, 3), SIMD3(1, -0.033, 3), SIMD3(0, 0.020, 3)
        ]
        let noisyArea = BeamSurfaceArea.measure(sixCorners)
        precondition(noisyArea.map { abs($0.squareMeters - 6) < 0.01 } == true,
                     "LiDAR noise in a six-point contour should project to the fitted plane")
        let bentContour = sixCorners.enumerated().map { index, point in
            point + SIMD3(0, index == 1 ? 0.18 : 0, 0)
        }
        reject(bentContour)

        let noisy = square.enumerated().map { i, point in
            point + SIMD3(0, i.isMultiple(of: 2) ? 0.012 : -0.012, 0)
        }
        check(noisy, area: 6, center: SIMD3(1, 0, 1.5))
        let rmsWarped = square.enumerated().map { i, point in
            point + SIMD3(0, i.isMultiple(of: 2) ? 0.022 : -0.022, 0)
        }
        reject(rmsWarped)
        var warped = square
        warped[0].y = 0.22
        reject(warped)
        let smallWarped = square.enumerated().map { i, point in
            point * 0.05 + SIMD3(0, i.isMultiple(of: 2) ? 0.009 : -0.009, 0)
        }
        reject(smallWarped)

        reject([])
        reject(Array(square.prefix(2)))
        let maximumBoundary = square.indices.flatMap { index in
            let a = square[index], b = square[(index + 1) % square.count]
            return (0..<16).map { a + (b - a) * (Float($0) / 16) }
        }
        check(maximumBoundary, area: 6, center: SIMD3(1, 0, 1.5))
        reject([maximumBoundary[0], SIMD3(0.06, 0, 0)] + maximumBoundary.dropFirst())
        reject(square + [square[0]])
        reject([square[0], square[1], square[2], square[1], square[3]])
        reject([square[0], SIMD3(0.001, 0, 0), square[1], square[2], square[3]])
        reject([square[0], SIMD3(1, 0, 0), square[1]])
        reject([square[0], square[1], SIMD3(1, 0, 0), square[2], square[3]])
        reject([square[0], square[2], square[1], SIMD3(0, 0, 4)])
        reject([square[0], square[1], square[2], SIMD3(1, 0, 0), square[3]])
        reject(square.map { $0 * 0.003 })
        reject([square[0], square[1], SIMD3(0, .infinity, 1)])
        print("Beam surface area checks passed")
    }

    private static func check(_ points: [SIMD3<Float>], area: Float, center: SIMD3<Float>) {
        guard let result = BeamSurfaceArea.measure(points) else { fatalError("Expected a usable ordered contour") }
        precondition(abs(result.squareMeters - area) < 0.00005, "Unexpected area: \(result.squareMeters)")
        precondition(simd_distance(result.center, center) < 0.00005, "Unexpected centroid: \(result.center)")
    }

    private static func reject(_ points: [SIMD3<Float>]) {
        precondition(BeamSurfaceArea.measure(points) == nil, "Invalid or warped boundary must be rejected")
    }
}
