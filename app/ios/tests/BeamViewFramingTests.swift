// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamViewFramingTests {
    typealias Framing = BeamViewFraming
    private static let portrait = Framing.Viewport(size: CGSize(width: 393, height: 852),
                                                    safeArea: CGRect(x: 12, y: 116, width: 362, height: 494))
    private static let landscape = Framing.Viewport(size: CGSize(width: 852, height: 393),
                                                     safeArea: CGRect(x: 70, y: 56, width: 546, height: 266))
    private static let initial = Framing.Orientation(yaw: 0, pitch: 0.18)

    static func main() throws {
        verifyFitAndShowAll()
        for argument in CommandLine.arguments.dropFirst() where argument.hasSuffix(".beamscan") {
            let reader = try BeamScanStore.Reader(url: URL(fileURLWithPath: argument))
            let points = try BeamGeometrySource.overview(reader: reader, filter: BeamDepthFilter(),
                                                        cacheDirectory: nil, while: { true }, report: { _ in }).points
            let start = ProcessInfo.processInfo.systemUptime
            let all = Framing.fit(points: points, viewport: portrait, orientation: initial, mode: .all)!
            let split = ProcessInfo.processInfo.systemUptime
            let main = Framing.fit(points: points, viewport: portrait, orientation: initial, mode: .main)!
            let end = ProcessInfo.processInfo.systemUptime
            let included = countVisible(points, main, portrait, initial)
            precondition(countVisible(points, all, portrait, initial) == points.count)
            precondition(included >= Int(0.94 * Double(points.count)))
            print(String(format: "%d frames, %d points | all %.3f m, %.3f ms | main %.3f m, %.3f ms, %d visible",
                         reader.summary.frameCount, points.count, all.distance, (split-start) * 1000, main.distance,
                         (end-split) * 1000, included))
        }
        print("E03 perspective, asymmetric viewport, pitch, yaw, weighted mass and Show All passed")
    }

    // Test against the viewer's full matrix path, independent of support bounds.
    private static func countVisible(_ points: [BeamMetalPoint], _ fit: Framing.CameraFit,
                                     _ viewport: Framing.Viewport, _ orientation: Framing.Orientation) -> Int {
        let yaw = orientation.yaw, pitch = orientation.pitch
        let back = SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
        let eye = fit.center + fit.distance * back
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        let view = simd_float4x4(columns: (
            SIMD4(right.x, up.x, back.x, 0), SIMD4(right.y, up.y, back.y, 0), SIMD4(right.z, up.z, back.z, 0),
            SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), -simd_dot(back, eye), 1)
        ))
        let aspect = Float(viewport.size.width / viewport.size.height)
        let far = max(100, fit.distance * 4)
        let depth = far / (0.025 - far)
        let matrix = simd_float4x4(columns: (
            SIMD4(1.73 / max(aspect, 1), 0, 0, 0), SIMD4(0, 1.73 * min(aspect, 1), 0, 0),
            SIMD4(0, 0, depth, -1), SIMD4(0, 0, depth * 0.025, 0)
        )) * view
        let margin = viewport.padding - 0.05
        let usable = viewport.safeArea.insetBy(dx: margin, dy: margin)
        var visible = 0
        for point in points {
            let clip = matrix * point.position
            let x = (1 + CGFloat(clip.x / clip.w)) * viewport.size.width * 0.5
            let y = (1 - CGFloat(clip.y / clip.w)) * viewport.size.height * 0.5
            if clip.w > 0 && clip.z >= 0 && clip.z <= clip.w && usable.contains(CGPoint(x: x, y: y)) {
                visible += 1
            }
        }
        return visible
    }

    private static func verifyFitAndShowAll() {
        func point(_ p: SIMD3<Float>) -> BeamMetalPoint { BeamMetalPoint(position: p, color: .zero) }
        func box(_ size: SIMD3<Float>) -> [BeamMetalPoint] {
            var points: [BeamMetalPoint] = []
            for i in 0...12 {
                for j in 0...12 {
                    for k in 0...12 {
                        let unit = SIMD3<Float>(Float(i), Float(j), Float(k)) / 12 - 0.5
                        points.append(point(size * unit + SIMD3(2.5, 1.2, -0.8)))
                    }
                }
            }
            return points
        }
        let plant = box([0.85, 1.8, 0.43])
        let outlier = point([33, 9, 6])
        let distant = plant + [outlier]
        let branch = plant + (0...150).map { point([Float($0) * 0.09, 1, -0.5]) }
        for viewport in [portrait, landscape] {
            for orientation in [initial, .init(yaw: 1.2, pitch: -0.3), .init(yaw: -0.7, pitch: 1.52)] {
                func fit(_ points: [BeamMetalPoint], _ mode: Framing.Mode) -> Framing.CameraFit {
                    Framing.fit(points: points, viewport: viewport, orientation: orientation, mode: mode)!
                }
                let room = SIMD3<Float>(3, 2.8, 4)
                for points in [plant, [outlier], distant, branch, box(room), box([1.6, 2.8, 75])] {
                    let all = fit(points, .all)
                    precondition(countVisible(points, all, viewport, orientation) == points.count)
                    let main = fit(points, .main)
                    precondition(main.distance <= all.distance + 0.0001)
                    precondition(countVisible(points, main, viewport, orientation) >= Int(0.94 * Double(points.count)))
                }
                let model = Framing.fit(center: [2.5, 1.2, -0.8], extent: room, viewport: viewport,
                                         orientation: orientation)!
                precondition(countVisible(box(room), model, viewport, orientation) == plant.count)
                let tight = fit(distant, .main)
                let restored = fit(distant, .all)
                precondition(restored.distance > 2 * tight.distance)
                precondition(countVisible([outlier], tight, viewport, orientation) == 0)
                precondition(countVisible([outlier], restored, viewport, orientation) == 1)
                let weights = [Float](repeating: 1, count: plant.count) + [100]
                let weighted = Framing.fit(points: distant, viewport: viewport, orientation: orientation,
                                            mode: .main, weights: weights)!
                precondition(countVisible([outlier], weighted, viewport, orientation) == 1)
            }
        }
        precondition(Framing.fit(points: [], viewport: portrait, orientation: initial, mode: .all) == nil)
        precondition(Framing.fit(points: [point([.nan, 0, 0])], viewport: portrait, orientation: initial, mode: .all) == nil)
        let hidden = Framing.Viewport(size: portrait.size, safeArea: .zero)
        precondition(Framing.fit(points: plant, viewport: hidden, orientation: initial, mode: .all) == nil)
    }
}
