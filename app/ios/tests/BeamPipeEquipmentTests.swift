// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamPipeEquipmentTests {
    static func main() {
        let straight = [axis(1, SIMD3(-0.6, 0, 0), SIMD3(-0.079, 0, 0)),
                        axis(2, SIMD3(0.075, 0, 0), SIMD3(0.7, 0, 0))]
        let inline = box(from: SIMD3(-0.068, -0.091, -0.08), to: SIMD3(0.065, 0.089, 0.086))
        let found = detect(straight, points: inline)
        precondition(found.count == 1 && found[0].ports.count == 2)
        precondition(simd_distance(found[0].size, SIMD3(0.133, 0.18, 0.166)) < 0.002)
        precondition(abs(found[0].ports[0].position.x + 0.068) < 0.002)
        precondition(abs(found[0].ports[1].position.x - 0.065) < 0.002)
        precondition(detect(straight, points: []).isEmpty)
        let wall = surface(from: SIMD3(-0.4, -0.4, 0.100), to: SIMD3(0.4, 0.4, 0.100))
        precondition(detect(straight, points: wall).isEmpty)

        let centers = [SIMD2<Float>(-0.13, -0.10), SIMD2(0.13, -0.11), SIMD2(-0.13, 0.115), SIMD2(0.13, 0.12)]
        let heat = centers.enumerated().map { i, p in
            axis(i + 1, SIMD3(-0.55, p.x, p.y), SIMD3(0, p.x, p.y))
        }
        let body = box(from: SIMD3(0.014, -0.22, -0.18), to: SIMD3(0.224, 0.22, 0.18))
        let exchangers = detect(heat, points: body)
        precondition(exchangers.count == 1 && exchangers[0].ports.count == 4)
        precondition(simd_distance(exchangers[0].size, SIMD3(0.21, 0.44, 0.36)) < 0.002)
        for port in exchangers[0].ports {
            let expected = centers[port.axisID - 1]
            precondition(simd_distance(port.position, SIMD3(0.014, expected.x, expected.y)) < 0.002)
            precondition(simd_dot(port.outward, SIMD3(-1, 0, 0)) > 0.999)
        }
        let three = detect(Array(heat.dropLast()), points: body)
        precondition(three.count == 1 && three[0].ports.count == 3)
        let one = detect([heat[0]], points: body)
        precondition(one.count == 1 && one[0].ports.count == 1)
        let side = axis(5, SIMD3(0.116, 0.07, 0.6), SIMD3(0.116, 0.07, 0.188))
        let top = axis(6, SIMD3(0.07, 0.7, 0), SIMD3(0.07, 0.23, 0))
        let withBranches = detect(heat + [side, top], points: body)
        precondition(withBranches.count == 1 && withBranches[0].ports.count == 6)
        let sidePort = withBranches[0].ports.first { $0.axisID == 5 }!
        let topPort = withBranches[0].ports.first { $0.axisID == 6 }!
        precondition(simd_distance(sidePort.position, SIMD3(0.116, 0.07, 0.18)) < 0.002)
        precondition(simd_distance(topPort.position, SIMD3(0.07, 0.22, 0)) < 0.002)
        precondition(simd_dot(sidePort.outward, SIMD3(0, 0, 1)) > 0.999)
        precondition(simd_dot(topPort.outward, SIMD3(0, 1, 0)) > 0.999)
        let worldUp = SIMD3<Float>(0, 1, 0)
        let rotation = simd_quaternion(0.47, worldUp)
        let offset = SIMD3<Float>(1, 1.3, -0.4)
        let turned = heat.map { axis($0.id, rotation.act($0.fit.start) + offset, rotation.act($0.fit.end) + offset) }
        let rotated = detect(turned, points: body.map { rotation.act($0) + offset })
        precondition(rotated.count == 1)
        precondition(simd_distance(rotated[0].size, exchangers[0].size) < 0.002)
        print("Inline block and casing with one, three, four and six independently placed ports passed; empty space and plane rejected.")
    }

    private static func axis(_ id: Int, _ start: SIMD3<Float>, _ end: SIMD3<Float>) -> BeamPipeEquipmentDetector.Axis {
        .init(id: id, fit: .init(start: start, end: end, outsideDiameter: 0.08,
                                radialRMSError: 0.002, angularCoverageDegrees: 160))
    }

    private static func detect(_ axes: [BeamPipeEquipmentDetector.Axis], points: [SIMD3<Float>]) -> [BeamPipeEquipment] {
        BeamPipeEquipmentDetector.detect(axes: axes, near: SIMD3(-1, 0, 0)) { visit in points.forEach(visit) }
    }

    private static func box(from low: SIMD3<Float>, to high: SIMD3<Float>) -> [SIMD3<Float>] {
        (0..<3).flatMap { axis -> [SIMD3<Float>] in
            var a = low, b = high
            a[axis] = high[axis]
            b[axis] = low[axis]
            return surface(from: low, to: b) + surface(from: a, to: high)
        }
    }

    private static func surface(from low: SIMD3<Float>, to high: SIMD3<Float>) -> [SIMD3<Float>] {
        let d = high - low
        let steps = (0..<3).map { Int(ceil(d[$0] / 0.006)) }
        var result: [SIMD3<Float>] = []
        for x in 0...steps[0] {
            for y in 0...steps[1] {
                for z in 0...steps[2] {
                    let ratio = SIMD3(Float(x) / Float(max(1, steps[0])),
                                      Float(y) / Float(max(1, steps[1])),
                                      Float(z) / Float(max(1, steps[2])))
                    result.append(low + d * ratio)
                }
            }
        }
        return result
    }
}
