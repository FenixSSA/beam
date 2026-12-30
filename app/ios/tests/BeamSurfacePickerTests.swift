// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamSurfacePickerTests {
    typealias Index = BeamObservationIndex
    typealias Picker = BeamSurfacePicker

    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let reader = try BeamScanStore.Reader(url: root.appendingPathComponent("quality-control.beamscan"))
        let index = try Index(reader: reader, filter: BeamDepthFilter())
        try verifyForegroundAndAmbiguity(index)
        verifyIndependentPlaneSupport()
        print("D03 measured supports, glare, pipe crossing, layer ambiguity, ties and visibility passed")
    }

    private static func verifyIndependentPlaneSupport() {
        let ray = Picker.Ray3D(origin: .zero, direction: [0, 0, -1], radius: 0.012)
        func observation(_ i: Int, _ depth: Float, offset: Float, normal: SIMD3<Float>? = [0, 0, 1]) -> Index.Observation {
            .init(position: [0, 0, -depth], normal: normal, confidence: 2, pixel: [0, 0],
                  frame: .init(pass: 0, block: i, frame: 0, timestamp: Double(i)),
                  camera: [offset, 0, 0], footprint: 0.002)
        }
        // All points are within 5 mm of a plane at one meter. The extreme
        // observations differ by 10 mm, more than the single-pixel tolerance.
        let depths: [Float] = [0.995, 0.997, 1, 1.003, 1.005]
        let samples = depths.enumerated().map { observation($0.offset, $0.element, offset: Float($0.offset-2) * 0.12) }
        guard case .confirmed(let hit) = Picker.pick(ray: ray, samples: samples),
              case .confirmed(let reverse) = Picker.pick(ray: ray, samples: Array(samples.reversed())) else {
            fatalError("Independent measurements of one plane were rejected")
        }
        precondition(hit.frame == samples[2].frame && hit.frame == reverse.frame && hit.position == samples[2].position)
        let duplicates = depths.enumerated().map { observation($0.offset, $0.element, offset: 0) }
        guard case .ambiguous = Picker.pick(ray: ray, samples: duplicates) else { fatalError("Stationary duplicates voted") }
        for extra in [observation(5, 0.97, offset: 0.18, normal: nil), observation(6, 1.016, offset: -0.23),
                      observation(7, 1, offset: 0.22, normal: [1, 0, 0])] {
            guard case .ambiguous = Picker.pick(ray: ray, samples: samples + [extra]) else {
                fatalError("Competing layer, depth break or normal conflict was ignored")
            }
        }
        let layers = [observation(0, 0.995, offset: -0.3), observation(1, 0.995, offset: -0.1),
                      observation(2, 1.005, offset: 0.1), observation(3, 1.005, offset: 0.3)]
        guard case .ambiguous = Picker.pick(ray: ray, samples: layers) else { fatalError("A depth gap was bridged") }
    }

    private static func verifyForegroundAndAmbiguity(_ index: Index) throws {
        let targets: [SIMD3<Float>] = [[0, 0, -0.445], [0.094125, 0, -0.6275], [-0.20875, 0.0835, -0.835]]
        for target in targets {
            let ray = Picker.Ray3D(origin: .zero, direction: target, radius: 0.012)
            let samples = try index.samples(in: .init(center: target, radius: 0.055), key: index.key, progress: Progress())
            guard case .confirmed(let hit) = try index.pick(ray: ray, near: target, progress: Progress()) else {
                fatalError("Missing measured surface at \(target)")
            }
            precondition(simd_distance(hit.position, target) < 0.003)
            precondition(samples.contains { $0.frame == hit.frame && $0.pixel == hit.pixel && $0.position == hit.position })
            guard case .confirmed(let reversed) = Picker.pick(ray: ray, samples: Array(samples.reversed())) else { fatalError() }
            precondition(reversed.frame == hit.frame && reversed.pixel == hit.pixel)
        }
        let glare = SIMD3<Float>(0.34, 0.228, -0.861)
        let blank = Picker.Ray3D(origin: .zero, direction: glare, radius: 0.012)
        guard case .missing = try index.pick(ray: blank, near: glare, progress: Progress()) else {
            fatalError("Glare bridged by a neighbor")
        }
        // A layer visible from the offset camera can be occluded by the left
        // edge of the front tube in the original view. Keep the renderer seed
        // behind the pipe to catch an accidental jump to the wall.
        let hidden = SIMD3<Float>(0.0835, 0.0835, -0.835)
        let obstructed = Picker.Ray3D(origin: .zero, direction: hidden, radius: 0.012)
        if case .confirmed = try index.pick(ray: obstructed, near: hidden, progress: Progress()) {
            fatalError("Confirmed an occluded wall")
        }

        let ray = Picker.Ray3D(origin: .zero, direction: [0, 0, -1], radius: 0.012)
        func sample(_ block: Int, _ z: Float, _ x: Float = 0, normal: SIMD3<Float>? = [0, 0, 1]) -> Index.Observation {
            .init(position: [x, 0, z], normal: normal, confidence: 2, pixel: [0, 0],
                  frame: .init(pass: 0, block: block, frame: 0, timestamp: Double(block)), camera: .zero, footprint: 0.002)
        }
        let near = sample(0, -0.5)
        let far = sample(1, -0.85)
        guard case .ambiguous = Picker.pick(ray: ray, samples: [near, far]) else { fatalError("Equal competing surfaces") }
        guard case .missing = Picker.pick(ray: ray, samples: [sample(0, -0.5, 0.011)]) else { fatalError("Filled hole") }
        guard case .ambiguous = Picker.pick(ray: ray, samples: [sample(0, -0.5, normal: nil), far]) else { fatalError("Passed through thin surface") }
        guard case .confirmed(let hit) = Picker.pick(ray: ray, samples: [near, sample(1, -0.85, 0.007)]) else { fatalError() }
        precondition(hit.frame == near.frame)
        let tilted = sample(0, -0.5, 0.0015)
        guard case .confirmed(let actual) = Picker.pick(ray: ray, samples: [tilted]) else { fatalError() }
        precondition(actual.position == tilted.position)
    }
}
