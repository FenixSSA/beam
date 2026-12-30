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

import Darwin
import Foundation
import simd

@main
struct BeamPipeFitterTests {
    private static let axis = simd_normalize(SIMD3<Float>(0.93, 0.27, -0.16))
    private static let normal = simd_normalize(simd_cross(axis, SIMD3<Float>(0, 1, 0)))
    private static let tangent = simd_cross(axis, normal)
    private static let center = SIMD3<Float>(4, -2, 1.5)
    private static let radius: Float = 0.055

    static func main() {
        setlinebuf(stdout)
        let seed = center - radius * normal
        let wall = makeWall()
        guard let fit = estimate(pipe(coverage: 360) + wall, near: seed) else {
            fatalError("The measured 110 mm pipe beside a planar wall must be recovered")
        }
        precondition(abs(fit.outsideDiameter - 0.110) < 0.003, "Estimated OD is \(fit.outsideDiameter)")
        precondition(abs(simd_dot(simd_normalize(fit.end - fit.start), axis)) > 0.998)
        precondition(simd_distance((fit.start + fit.end) * 0.5, center) < 0.025)
        precondition(abs(fit.length - 0.86) < 0.075)
        precondition(fit.radialRMSError < 0.004 && fit.angularCoverageDegrees >= 270)
        let wallPoint = center + normal * (radius + 0.024) + tangent * 0.245
        precondition(estimate(wall, near: wallPoint) == nil, "A planar wall must not be accepted")
        precondition(estimate(wall + pipe(coverage: 360), near: wallPoint) == nil, "A distinct wall tap must stay on the wall")
        verifyFrontArc()
        verifySections()
        verifyGroupedViews()
        verifyTranslatedArc()
        precondition(estimate(pipe(coverage: 360, length: 0.07) + wall, near: seed) == nil, "A short lip is not a pipe run")
        let axisWithNoise = simd_dot(simd_normalize(fit.end - fit.start), axis)
        print("BeamPipeFitter tests passed: OD \(fit.outsideDiameter) m, span \(fit.length) m, RMS \(fit.radialRMSError) m, axis agreement \(abs(axisWithNoise))")
    }

    private static func verifySections() {
        let firstCenter = center - 0.22 * axis
        let secondCenter = center + 0.22 * axis
        let points = pipe(coverage: 180, length: 0.38, origin: firstCenter, diameter: 0.09)
            + pipe(coverage: 180, length: 0.38, origin: secondCenter, diameter: 0.13)
            + makeWall(gap: 0.01)
        for (station, diameter) in [(firstCenter, Float(0.09)), (secondCenter, Float(0.13))] {
            let tap = station - normal * (diameter / 2)
            guard let ring = BeamPipeFitter.section(samples: points, near: tap, axis: axis) else {
                preconditionFailure("A measured half-circumference should support the local ring")
            }
            precondition(abs(ring.diameter - diameter) < 0.003)
            precondition(abs(ring.circumference - .pi * diameter) < 0.010)
            precondition(simd_distance(ring.center, station) < 0.003)
            precondition(abs(simd_dot(ring.center - tap, axis)) < 0.000_01)
            precondition(ring.outline.count == 64)
            precondition(ring.outline.allSatisfy {
                abs(simd_distance($0, ring.center) - diameter / 2) < 0.002 &&
                    abs(simd_dot($0 - tap, axis)) < 0.000_01
            })
            let encoded = try! JSONEncoder().encode(ring)
            let decoded = try! JSONDecoder().decode(BeamPipeFitter.Section.self, from: encoded)
            precondition(decoded.isValid && decoded.center == ring.center && decoded.diameter == ring.diameter)
        }
        let wall = center + normal * (radius + 0.01) + tangent * 0.22
        precondition(BeamPipeFitter.section(samples: points, near: wall, axis: axis) == nil)
        let shallow = pipe(coverage: 65, length: 0.38, origin: firstCenter, diameter: 0.09)
        precondition(BeamPipeFitter.section(samples: shallow, near: firstCenter - normal * 0.045, axis: axis) == nil)
        // There is no measured cross-section in the gap between the two barrels.
        precondition(BeamPipeFitter.section(samples: points, near: center - normal * 0.045, axis: axis) == nil)
    }

    private static func verifyTranslatedArc() {
        let fit = BeamPipeFitter.Fit(start: .zero, end: SIMD3(0, 1, 0), outsideDiameter: 0.11,
                                    radialRMSError: 0, angularCoverageDegrees: 180)
        let points = (0..<180).map { i -> SIMD3<Float> in
            let a = (Float(i) - 89.5) * .pi / 180
            return SIMD3(cos(a) * radius, 0.5, sin(a) * radius)
        }
        let support = BeamPipeFitter.AxisSupport(fit: fit, points: points, anchor: points[90],
                                                 u: SIMD3(1, 0, 0), v: SIMD3(0, 0, 1))
        let moved = support.translated(by: SIMD3(0.01, 0, 0))
        precondition(moved.angularCoverageDegrees == 225 && moved.radialRMSError > 0.006)
    }

    private static func verifyGroupedViews() {
        let tap = center - radius * normal
        let front = pipe(coverage: 180, length: 0.38)
        let back = pipe(coverage: 180, length: 0.38, diameter: 0.113).map {
            BeamPipeFitter.Sample(position: 2 * center - $0.position, normal: -$0.normal)
        }
        var neighborhood = BeamPipeFitter.Neighborhood(near: tap)
        var views = BeamPipeFitter.SectionViews(near: tap)
        func capture(from camera: SIMD3<Float>, _ samples: [BeamPipeFitter.Sample]) {
            views.beginFrame(from: camera)
            for sample in samples {
                views.insert(sample)
                neighborhood.insert(sample)
            }
        }
        for i in 0..<20 {
            capture(from: center - normal + Float(i % 2) * 0.004 * tangent, front)
        }
        // Moving along the pipe also leaves the same side visible.
        capture(from: center - normal + 0.55 * axis, front)
        guard let single = BeamPipeFitter.section(samples: neighborhood.samples, near: tap, axis: axis, views: views),
              let one = single.evidence else { fatalError("Missing single-sided ring") }
        precondition(one.groupCount == 1 && one.diameterSpread == nil && one.needsOppositeSide)
        precondition(!one.nearFitting && one.angularCoverageDegrees <= 225)
        var withWall = views
        withWall.beginFrame(from: center + normal)
        for i in -2...2 {
            for j in -1...1 {
                let p = center + normal * (radius + 0.001) + Float(i) * 0.011 * axis + Float(j) * 0.013 * tangent
                withWall.insert(.init(position: p, normal: normal))
            }
        }
        let extra = BeamPipeFitter.section(samples: neighborhood.samples, near: tap, axis: axis, views: withWall)
        precondition(extra?.evidence?.groupCount == 1, "A tangent wall must not count as another pipe view")
        capture(from: center + normal, back)
        guard let both = BeamPipeFitter.section(samples: neighborhood.samples, near: tap, axis: axis, views: views),
              let two = both.evidence, let spread = two.diameterSpread else {
            fatalError("Two complete sides should allow exclusion of either view")
        }
        precondition(two.groupCount == 2 && two.angularCoverageDegrees >= 270 && !two.needsOppositeSide)
        precondition((0.001...0.005).contains(spread), "Wrong diameter range after excluding each side: \(spread)")
        precondition(!two.nearFitting)
        let encoded = try! JSONEncoder().encode(both)
        let decoded = try! JSONDecoder().decode(BeamPipeFitter.Section.self, from: encoded)
        precondition(decoded.evidence == nil && decoded.diameter == both.diameter)
        precondition(!String(decoding: encoded, as: UTF8.self).contains("evidence"))
        precondition(BeamPipeFitter.section(samples: neighborhood.samples, near: tap, axis: axis,
                                             views: views, isCancelled: { true }) == nil)
        print("Grouped views | 21 same-side frames: 1 group | two sides: 2 groups | spread", spread * 1000, "mm")
    }

    private static func verifyFrontArc() {
        let wall = makeWall()
        let corner = makeCorner()
        let selected = center - radius * normal
        let adjacentCenter = center + tangent * 0.151 + normal * 0.016
        let adjacentRadius: Float = 0.084
        let adjacent = pipe(coverage: 180, length: 0.97, origin: adjacentCenter, diameter: adjacentRadius * 2)
        let clutter = wall + corner + adjacent
        var failures = [String]()
        for degrees: Float in [140, 155, 180] {
            let name = "front \(degrees)° beside wall, corner and adjacent pipe"
            let fit = estimate(pipe(coverage: degrees, normalJitter: 0.15) + clutter, near: selected)
            printResult(name, fit)
            guard let fit, abs(fit.outsideDiameter - 0.110) < 0.005,
                  abs(simd_dot(simd_normalize(fit.end - fit.start), axis)) > 0.997,
                  simd_distance((fit.start + fit.end) * 0.5, center) < 0.016,
                  abs(fit.length - 0.86) < 0.065, fit.radialRMSError < 0.005 else {
                failures.append(name)
                continue
            }
        }
        for degrees: Float in [55, 70] {
            let name = "insufficient \(degrees)° with a larger nearby pipe"
            let fit = estimate(pipe(coverage: degrees, normalJitter: 0.15) + clutter, near: selected)
            printResult(name, fit)
            if fit != nil { failures.append(name) }
        }
        let both = pipe(coverage: 155, normalJitter: 0.15) + clutter
        let other = estimate(both, near: adjacentCenter - adjacentRadius * normal)
        printResult("tap the adjacent 168 mm pipe", other)
        if !(other.map { abs($0.outsideDiameter - 0.168) < 0.005 && abs($0.length - 0.97) < 0.075 } ?? false) {
            failures.append("tap the adjacent 168 mm pipe")
        }
        let wallTap = center + normal * (radius + 0.024) - tangent * 0.075
        let wallResult = estimate(both, near: wallTap)
        printResult("tap wall beside both pipes", wallResult)
        if wallResult != nil { failures.append("tap wall beside both pipes") }
        let cornerTap = center + normal * (radius + 0.024) - tangent * 0.105
        let wallOnly = estimate(wall + corner, near: cornerTap)
        printResult("corner only", wallOnly)
        if wallOnly != nil { failures.append("corner only") }
        // The back plane is inside the cylinder's radial tolerance but is not part
        // of the connected observed front arc at the tap.
        let closeGap: Float = 0.003
        let closeWallTap = center + normal * (radius + closeGap)
        let closeWall = estimate(makeWall(gap: closeGap) + pipe(coverage: 180), near: closeWallTap)
        printResult("tap close wall behind an observed front arc", closeWall)
        if closeWall != nil { failures.append("tap close wall behind an observed front arc") }

        let angle = Float.pi * (1 + 60.0 / 180)
        let sideTap = center + radius * (cos(angle) * normal + sin(angle) * tangent) + axis * 0.12
        let sideFit = estimate(pipe(coverage: 140, normalJitter: 0.15) + clutter, near: sideTap)
        printResult("tap the side of a 140° arc off-center", sideFit)
        if !(sideFit.map { abs($0.outsideDiameter - 0.110) < 0.005 &&
                            abs($0.length - 0.86) < 0.065 && $0.radialRMSError < 0.005 } ?? false) {
            failures.append("tap the side of a 140° arc off-center")
        }
        guard failures.isEmpty else {
            FileHandle.standardError.write(Data(("Fitter regressions: " + failures.joined(separator: " | ") + "\n").utf8))
            exit(1)
        }
    }

    private static func printResult(_ name: String, _ fit: BeamPipeFitter.Fit?) {
        guard let fit else {
            print(name, "rejected")
            return
        }
        print(name, "OD", fit.outsideDiameter * 1_000, "mm, span", fit.length * 1_000,
              "mm, RMS", fit.radialRMSError * 1_000, "mm, coverage", fit.angularCoverageDegrees)
    }

    private static func makeCorner() -> [BeamPipeFitter.Sample] {
        var samples = [BeamPipeFitter.Sample]()
        for u in -23...23 {
            for v in 0...20 {
                let bump = sin(Float(u * 13 + v * 7)) * 0.0013
                let position = center + axis * (Float(u) * 0.018)
                    + normal * (radius + 0.024 - Float(v) * 0.015) + tangent * (-0.105 + bump)
                samples.append(.init(position: position, normal: tangent + normal * (bump * 52)))
            }
        }
        return samples
    }

    private static func estimate(_ points: [BeamPipeFitter.Sample], near seed: SIMD3<Float>) -> BeamPipeFitter.Fit? {
        var sample = BeamPipeFitter.Neighborhood(near: seed)
        points.forEach { sample.insert($0) }
        return BeamPipeFitter.fit(samples: sample.samples, near: seed)
    }

    private static func pipe(coverage degrees: Float, length: Float = 0.86, origin: SIMD3<Float> = center,
                             diameter: Float = radius * 2, normalJitter: Float = 0.06) -> [BeamPipeFitter.Sample] {
        var samples = [BeamPipeFitter.Sample]()
        for height in 0...36 {
            let station = axis * ((Float(height) / 36 - 0.5) * length)
            for theta in 0..<72 {
                let angle = .pi + (Float(theta) / 72 - 0.5) * degrees * .pi / 180
                let radial = cos(angle) * normal + sin(angle) * tangent
                let radialNoise = sin(Float(theta * 17 + height * 7)) * 0.0018
                let around = simd_cross(axis, radial)
                let normalNoise = axis * (cos(Float(theta * 7 + height * 11)) * normalJitter)
                    + around * (sin(Float(theta * 31 + height * 13)) * (normalJitter * 0.7))
                let sign: Float = theta.isMultiple(of: 3) ? -1 : 1
                let position = origin + station + (diameter * 0.5 + radialNoise) * radial
                samples.append(.init(position: position, normal: sign * (radial + normalNoise)))
            }
        }
        return samples
    }

    private static func makeWall(gap: Float = 0.024) -> [BeamPipeFitter.Sample] {
        var samples = [BeamPipeFitter.Sample]()
        for u in -25...25 {
            for v in -25...25 {
                let bump = sin(Float(u * 3 + v * 5))
                let position = center + axis * (Float(u) * 0.019) + tangent * (Float(v) * 0.019)
                    + normal * (radius + gap + bump * 0.0013)
                samples.append(.init(position: position, normal: normal + tangent * (bump * 0.06)))
            }
        }
        return samples
    }
}
