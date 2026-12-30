// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamNativePipeFixtureTests {
    private static let pipe = SIMD3<Float>(0, 0, 0.055)
    private static let neighbor = SIMD3<Float>(0.235, 0, 0.0675)

    static func main() throws {
        verifyPhotoAxisOffset()
        let args = CommandLine.arguments
        precondition(args.count == 2, "Pass the directory containing near-wall front and orbit archives")
        let root = URL(fileURLWithPath: args[1], isDirectory: true)

        try verifyDepthLayers(in: root)
        try verifySectionTiming(in: root)
        try verifyNearFittingSensitivity(in: root)

        func run(_ name: String, _ label: String, at seed: SIMD3<Float>) throws -> BeamPipeFitter.Fit? {
            let file = root.appendingPathComponent("near-wall-\(name).beamscan")
            let reader = try BeamScanStore.Reader(url: file)
            let fit = try BeamNativePipeSample.fit(reader: reader, at: seed, filter: BeamDepthFilter(),
                                                  isCancelled: { false })
            if let fit {
                let midpoint = (fit.start + fit.end) / 2
                let ang = abs(simd_normalize(fit.end - fit.start).y)
                print(String(format: "%@ %@ | %d frames | Ø %.2f mm | RMS %.2f mm | coverage %.1f° | length %.3f m | center x/z %.4f/%.4f | vertical %.5f",
                             name, label, reader.summary.frameCount, 1000 * fit.outsideDiameter,
                             1000 * fit.radialRMSError, fit.angularCoverageDegrees, fit.length,
                             midpoint.x, midpoint.z, ang))
            } else {
                print("\(name) \(label) | \(reader.summary.frameCount) frames | nil")
            }
            return fit
        }

        func verify(_ fit: BeamPipeFitter.Fit, diameter: Float, center: SIMD2<Float>, biased: Bool = false) {
            let midpoint = (fit.start + fit.end) / 2
            precondition(abs(fit.outsideDiameter - diameter) < 0.005, "Cylinder diameter drifted")
            let rms: Range<Float> = biased ? 0.006..<0.009 : 0..<0.005
            precondition(rms.contains(fit.radialRMSError) && fit.length > 0.30, "Stale barrel error")
            precondition(simd_distance(SIMD2(midpoint.x, midpoint.z), center) < 0.005, "Selected a different surface")
            precondition(abs(simd_normalize(fit.end - fit.start).y) > 0.995, "Pipe axis drifted")
        }

        let orbit = try run("orbit", "primary", at: pipe)
        guard let orbit else { throw Failure(message: "Full orbit rejected the known 110 mm pipe") }
        verify(orbit, diameter: 0.110, center: .zero)
        let reopened = try run("orbit", "primary reopened", at: pipe)
        precondition(reopened?.start == orbit.start && reopened?.end == orbit.end &&
                     reopened?.outsideDiameter == orbit.outsideDiameter, "Reopening changed the fit")
        guard let photo = try run("photo-biased-orbit", "RGB correction", at: pipe) else {
            throw Failure(message: "The pipe with a biased depth measurement could not be fitted")
        }
        let photoCenter = (photo.start + photo.end) / 2
        try verifySamePoseForPickAndSection(in: root)
        precondition(simd_length(SIMD2(photoCenter.x, photoCenter.z)) < 0.002,
                     "Photo contours should correct the 10.8 mm depth-derived transverse offset")
        verify(photo, diameter: 0.110, center: .zero, biased: true)
        try verifyAxisDiagnostics(in: root, corrected: photo)
        let front = try run("front", "primary", at: pipe)
        let frontNeighbor = try run("front", "neighbor", at: neighbor)
        let orbitNeighbor = try run("orbit", "neighbor", at: neighbor)
        let frontWall = try run("front", "wall seed", at: SIMD3(-0.245, 0, -0.155))
        let orbitWall = try run("orbit", "wall seed", at: SIMD3(-0.245, 0, -0.62))
        precondition(frontWall == nil && orbitWall == nil, "A wall seed must not jump to the nearby pipe")
        guard let front, let frontNeighbor, let orbitNeighbor else {
            throw Failure(message: "A known pipe could not be fitted")
        }
        verify(front, diameter: 0.110, center: .zero)
        verify(frontNeighbor, diameter: 0.085, center: SIMD2(0.235, 0.025))
        verify(orbitNeighbor, diameter: 0.085, center: SIMD2(0.235, 0.025))
        for name in ["front", "orbit"] {
            let source = root.appendingPathComponent("near-wall-\(name).beamscan")
            let reader = try BeamScanStore.Reader(url: source)
            func section(at tap: SIMD3<Float>) throws -> BeamPipeFitter.Section? {
                try BeamNativePipeSample.section(reader: reader, at: tap, filter: BeamDepthFilter(),
                                               isCancelled: { false })
            }
            for (tap, diameter) in [(pipe + SIMD3(0, -0.10, 0), Float(0.110)),
                                    (neighbor + SIMD3(0, 0.14, 0), Float(0.085))] {
                guard let ring = try section(at: tap) else {
                    throw Failure(message: "Data from \(name) should support a cross-section")
                }
                precondition(abs(ring.diameter - diameter) < 0.004)
                precondition(abs(ring.center.y - tap.y) < 0.002)
                print(String(format: "%@ at %.2f m | Ø %.2f mm | C %.2f mm", name, tap.y,
                             ring.diameter * 1000, ring.circumference * 1000))
            }
            let wall = SIMD3<Float>(-0.245, 0, name == "front" ? -0.155 : -0.62)
            let wallRing = try section(at: wall)
            precondition(wallRing == nil)
        }
        let frontReopened = try run("front", "primary reopened", at: pipe)
        precondition(frontReopened?.start == front.start && frontReopened?.end == front.end &&
                     frontReopened?.outsideDiameter == front.outsideDiameter)
    }

    private static func verifySamePoseForPickAndSection(in root: URL) throws {
        let shift = SIMD3<Float>(0.125, 0, 0)
        for name in ["front", "orbit", "photo-biased-orbit"] {
            let reader = try BeamScanStore.Reader(url: root.appendingPathComponent("near-wall-\(name).beamscan"))
            var poses: [Int: simd_float4x4] = [:]
            try reader.forEachMetadata(while: { true }) { metadata in
                var pose = metadata.geometry.cameraToWorld
                pose.columns.3 += SIMD4(shift, 0)
                poses[poses.count] = pose
            }
            let moved = try BeamScanTrajectory(reader: reader, poses: poses)
            let filter = BeamDepthFilter()
            let tap = pipe + shift
            guard let fit = try BeamNativePipeSample.fit(reader: reader, at: tap, filter: filter,
                                                          trajectory: moved, isCancelled: { false }) else {
                throw Failure(message: "Shifted measured pipe failed at \(name)")
            }
            let midpoint = (fit.start + fit.end) / 2
            let tolerance: Float = name == "photo-biased-orbit" ? 0.002 : 0.005
            precondition(simd_distance(SIMD2(midpoint.x, midpoint.z), SIMD2(shift.x, shift.z)) < tolerance)
            if name != "photo-biased-orbit" {
                guard let ring = try BeamNativePipeSample.section(reader: reader, at: tap, filter: filter,
                                                                    trajectory: moved, isCancelled: { false }) else {
                    throw Failure(message: "Shifted section failed at \(name)")
                }
                precondition(simd_distance(ring.center, shift) < 0.005 && abs(ring.diameter - 0.110) < 0.004)
            }
        }
        print("F03 125 mm shared shift in measured pipe section, depth fit and RGB correction passed")
    }

    private static func verifySectionTiming(in root: URL) throws {
        let front = root.appendingPathComponent("near-wall-front.beamscan")
        let compact = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".beamscan")
        defer { try? FileManager.default.removeItem(at: compact) }
        let writer = try BeamScanStore(url: compact, framesPerBlock: 1, compactColor: true)
        try BeamScanStore.Reader(url: front).forEachFrame { frame in
            precondition(writer.offer(at: frame.metadata.timestamp) { frame })
            writer.waitForPendingWrites()
        }
        let done = DispatchSemaphore(value: 0)
        var finished: Result<BeamScanStore.Summary, Error>?
        writer.finish { finished = $0; done.signal() }
        precondition(done.wait(timeout: .now() + 10) == .success)
        _ = try finished!.get()
        let compactBlock = try Data(contentsOf: compact.appendingPathComponent("block-0.rgbd"))
        let codec = compactBlock.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
        print("M02 compact archive frame encoding", codec)
        let stages = ["read", "normals", "smoothing", "axis", "section", "diagnostics", "validation"]
        for (version, url) in [(2, front), (3, compact)] {
            let reader = try BeamScanStore.Reader(url: url)
            for tap in [pipe, neighbor, SIMD3<Float>(-2.5, 0, 0)] {
                for repeated in [false, true] {
                    let timing = BeamPipeFitter.SectionTiming(replacing: repeated)
                    let ring = try BeamNativePipeSample.section(reader: reader, at: tap, filter: BeamDepthFilter(),
                                                                timing: timing, isCancelled: { false })
                    if ring != nil { _ = timing.presentation }
                    let fields = timing.fields
                    precondition(JSONSerialization.isValidJSONObject(fields))
                    precondition(fields["version"] as? Int == version && fields["replacing"] as? Bool == repeated)
                    precondition(fields["scanned_frames"] as? Int == reader.summary.frameCount)
                    let times = stages.map { fields[$0 + "_ms"] as! Double }
                    let total = fields["compute_ms"] as! Double
                    precondition(times.allSatisfy { $0 >= 0 } && abs(times.reduce(0, +) - total) < 0.00001)
                    if tap.x < -2 {
                        precondition(ring == nil && fields["outcome"] as? String == "no_axis")
                        precondition(fields["samples"] as? Int == 0 && fields["touch_to_ready_ms"] == nil)
                    } else {
                        guard let ring else { throw Failure(message: "Missing profiled section") }
                        precondition(fields["outcome"] as? String == "measured" && times.dropLast().allSatisfy { $0 > 0 })
                        precondition(fields["touch_to_ready_ms"] as! Double >= total && fields["smoothing_calls"] as! Int > 0)
                        precondition(fields["diameter_m"] as? Float == ring.diameter)
                        precondition(abs(ring.diameter - (tap == pipe ? 0.110 : 0.085)) < 0.004)
                        let control = try BeamNativePipeSample.section(reader: reader, at: tap, filter: BeamDepthFilter(),
                                                                      isCancelled: { false })
                        precondition(control?.diameter == ring.diameter && control?.axis == ring.axis &&
                                     control?.center == ring.center && control?.evidence?.groupCount == ring.evidence?.groupCount)
                    }
                    let json = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
                    print("M02", String(decoding: json, as: UTF8.self))
                }
            }
            let cancelled = BeamPipeFitter.SectionTiming(replacing: true)
            do {
                _ = try BeamNativePipeSample.section(reader: reader, at: pipe, filter: BeamDepthFilter(),
                                                     timing: cancelled, isCancelled: { cancelled.depthFrames >= 1 })
                fatalError("Expected cancellation during sampling")
            } catch is CancellationError {}
            precondition(cancelled.fields["outcome"] as? String == "cancelled")
            precondition(cancelled.fields["diameter_m"] == nil && cancelled.fields["touch_to_ready_ms"] == nil)
        }
    }

    private static func verifyNearFittingSensitivity(in root: URL) throws {
        func sample(_ name: String, y: Float, diameter: Float) throws -> BeamPipeFitter.SectionEvidence {
            let reader = try BeamScanStore.Reader(url: root.appendingPathComponent("near-wall-\(name).beamscan"))
            let tap = SIMD3<Float>(0, y, diameter / 2)
            guard let ring = try BeamNativePipeSample.section(reader: reader, at: tap, filter: BeamDepthFilter(),
                                                              isCancelled: { false }),
                  let evidence = ring.evidence else { throw Failure(message: "Missing section in \(name) at \(y)") }
            precondition(abs(ring.diameter - diameter) < 0.003 && abs(ring.center.y - y) < 0.002)
            print(name, "at", y, "m | Ø", ring.diameter * 1000, "mm | coverage", evidence.angularCoverageDegrees,
                  "degrees | groups", evidence.groupCount, "| fitting", evidence.nearFitting,
                  "| spread, mm", evidence.diameterSpread.map { String($0 * 1000) } ?? "unavailable")
            return evidence
        }
        let front = try sample("front", y: 0, diameter: 0.11)
        let orbit = try sample("orbit", y: 0, diameter: 0.11)
        precondition(front.needsOppositeSide && !front.nearFitting)
        precondition(!orbit.needsOppositeSide && !orbit.nearFitting)
        precondition(orbit.groupCount > front.groupCount && orbit.angularCoverageDegrees > front.angularCoverageDegrees)
        precondition(orbit.diameterSpread.map { $0 < 0.003 } == true)
        for y: Float in [-0.15, -0.04, 0.04, 0.15, -0.15] {
            let result = try sample("coupling", y: y, diameter: y < 0 ? 0.110 : 0.140)
            precondition(result.nearFitting == (abs(y) < 0.10), "Fitting warning did not follow tap at \(y)")
        }
    }

    private static func verifyAxisDiagnostics(in root: URL, corrected: BeamPipeFitter.Fit) throws {
        for name in ["front", "orbit", "photo-biased-orbit"] {
            let reader = try BeamScanStore.Reader(url: root.appendingPathComponent("near-wall-\(name).beamscan"))
            guard let report = try BeamNativePipeSample.axisDiagnostics(reader: reader, at: pipe,
                                                                         filter: BeamDepthFilter(),
                                                                         isCancelled: { false }) else {
                throw Failure(message: "Expected measured support for \(name)")
            }
            let support = report.support
            for fit in [report.original, report.corrected] {
                let axis = simd_normalize(fit.end - fit.start)
                let errors = support.points.map { simd_length(simd_cross($0 - fit.start, axis)) - fit.outsideDiameter / 2 }
                let rms = sqrt(errors.reduce(Float(0)) { $0 + $1 * $1 } / Float(errors.count))
                precondition(abs(rms - fit.radialRMSError) < 0.000001)
                func bin(_ point: SIMD3<Float>) -> Int {
                    let p = point - fit.start
                    let angle = atan2(simd_dot(p, support.v), simd_dot(p, support.u))
                    return min(15, Int((angle + .pi) * 8 / .pi))
                }
                let grouped = Dictionary(grouping: support.points, by: bin)
                let active = Set(grouped.filter { $0.value.count >= 3 }.keys)
                var sector = Set<Int>()
                var stack = [bin(support.anchor)]
                while let next = stack.popLast() {
                    guard active.contains(next), sector.insert(next).inserted else { continue }
                    stack.append((next + 1) % 16)
                    stack.append((next + 15) % 16)
                }
                precondition(Float(sector.count) * 22.5 == fit.angularCoverageDegrees)
            }
            if name == "photo-biased-orbit" {
                guard let check = report.heldOut, let shift = check.shift else {
                    throw Failure(message: "Missing held-out contour check")
                }
                precondition(check.improvedViews * 4 >= check.totalViews * 3 && check.totalViews >= 5)
                precondition(check.medianAfter < check.medianBefore * 0.7)
                precondition(simd_distance(shift, SIMD3(-0.009, 0, 0.006)) < 0.002)
                precondition(corrected.start == report.corrected.start && corrected.end == report.corrected.end)
                precondition(corrected.radialRMSError == report.corrected.radialRMSError)
                let ring = try BeamNativePipeSample.section(reader: reader, at: pipe,
                                                            filter: BeamDepthFilter(), isCancelled: { false })
                precondition(ring.map { simd_distance($0.center, SIMD3(0.009, 0, -0.006)) < 0.001 } == true,
                             "Local depth section must not inherit the photo translation")
            } else {
                precondition(report.heldOut?.shift == nil && report.corrected.start == report.original.start)
                precondition(report.corrected.end == report.original.end)
                precondition(report.corrected.radialRMSError == report.original.radialRMSError)
            }
        }
    }

    private static func verifyDepthLayers(in root: URL) throws {
        let scan = try BeamScanStore.Reader(url: root.appendingPathComponent("quality-control.beamscan"))
        let stripeColumns = [18, 17, 10, 17, 18]
        var frame = 0
        try scan.forEachFrame { sample in
            precondition(frame < stripeColumns.count)
            sample.withPixels { _, depth in
                func meters(_ x: Int, _ y: Int) -> Float {
                    depth.samples.row(y).loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                }
                let stripe = stripeColumns[frame]
                precondition(abs(meters(stripe, 24) - 0.500) < 0.00001)
                precondition(meters(stripe - 1, 24) > 0.8 && meters(stripe + 1, 24) > 0.8)
                if frame == 0 {
                    precondition(abs(meters(48, 32) - 0.445) < 0.00001, "Front pipe lost at crossing")
                    precondition(abs(meters(75, 32) - 0.6275) < 0.00001, "Exposed rear pipe lost")
                    precondition(abs(meters(28, 14) - 1.2) < 0.00001, "Opening bridged")
                }
            }
            frame += 1
        }
        precondition(frame == stripeColumns.count)
        print("Quality control | 5 frames | even and odd stripe, crossing and opening verified")
    }

    private static func verifyPhotoAxisOffset() {
        let shift = SIMD3<Float>(0.009, 0, -0.006)
        let old = BeamPipeFitter.Fit(start: SIMD3(0, -0.20, 0), end: SIMD3(0, 0.20, 0),
                                     outsideDiameter: 0.11, radialRMSError: 0.003, angularCoverageDegrees: 120)
        let normals: [SIMD3<Float>] = [0.0, 0.37, 0.75, 1.15, 1.55, 1.93].map { (r: Float) in
            SIMD3(cos(r), 0, sin(r))
        }
        let views = normals.map { BeamNativePipeSample.PhotoAxisPlane(normal: $0, distance: simd_dot($0, shift)) }
        guard let result = BeamNativePipeSample.photoAxisOffset(views, for: old) else {
            fatalError("Agreed independent contour views should refine the stored axis")
        }
        precondition(simd_distance(result, shift) < 0.0001)
        precondition(BeamNativePipeSample.photoAxisOffset(Array(views.prefix(4)), for: old) == nil)
        precondition(BeamNativePipeSample.photoAxisOffset(Array(repeating: views[0], count: 6), for: old) == nil)
        let tooFar = normals.map { BeamNativePipeSample.PhotoAxisPlane(normal: $0, distance: simd_dot($0, shift * 4)) }
        precondition(BeamNativePipeSample.photoAxisOffset(tooFar, for: old) == nil)
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
