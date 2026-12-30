// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import Metal
import simd

/// Exercise the viewer's geometry source and Metal picker on the synthetic A04 scene.
/// Passing the audit directory also replays the A02 cameras using the staged CSV.
@main
struct BeamGeometryReplayTests {
    private typealias Pick = SIMD3<Float>?
    private enum Path: String, CaseIterable { case cold, warm, purged, reopened, imported }
    private enum Window: Int, CaseIterable { case normal = 50, strict = 5 }

    private let queue: MTLCommandQueue
    private let renderer: BeamMetalSavedSceneRenderer
    private let viewport = SIMD2<Float>(1200, 900)

    static func main() throws {
        precondition((2...3).contains(CommandLine.arguments.count), "Pass an optional audit directory and Metal shader")
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            print("Metal unavailable, unable to run geometry replay")
            exit(1)
        }
        let source = try String(contentsOfFile: CommandLine.arguments.last!, encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        let renderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm, library: library)
        let test = Self(queue: queue, renderer: renderer)
        try test.verifyMarkedSurfaces()
        guard CommandLine.arguments.count == 3 else {
            print("Synthetic geometry replay passed. Historical copies were not requested.")
            return
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let scans = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "beamscan" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8) }
        precondition(scans.count == 15, "Expected all 15 historical copies")
        try test.verifyReplayAcrossOpenPaths(scans)
    }

    private func scene(_ reader: BeamScanStore.Reader, cache: URL?, cached: Bool) throws -> BeamMetalScene {
        let result = try BeamGeometrySource.overview(reader: reader, filter: BeamDepthFilter(),
                                                    cacheDirectory: cache, while: { true }, report: { _ in })
        precondition(result.fromCache == cached, "Unexpected overview cache state")
        precondition(!result.points.isEmpty, "Empty overview")
        let buffer = result.points.withUnsafeBytes {
            queue.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)!
        }
        let surface = BeamMetalSurface(vertices: buffer, vertexCount: result.points.count, triangles: nil,
                                       indexCount: 0, texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
        return BeamMetalScene(surfaces: [surface])
    }

    // Match the projection and point diameter in the archived BeamPickAudit.swift.
    private func frame(_ pose: simd_float4x4) -> BeamMetalFrame {
        let view = pose.inverse
        let s: Float = 1.73, n: Float = 0.025, z: Float = 100 / (n - 100)
        let projection = simd_float4x4(columns: (SIMD4(s * 0.75, 0, 0, 0), SIMD4(0, s, 0, 0),
                                                SIMD4(0, 0, z, -1), SIMD4(0, 0, z * n, 0)))
        return BeamMetalFrame(projection: projection * view, view: view, pointSize: 5)
    }

    private func pick(_ scene: BeamMetalScene, _ frame: BeamMetalFrame,
                      _ locations: [SIMD2<Float>], _ window: Window) -> [Pick] {
        autoreleasepool {
            let command = queue.makeCommandBuffer()!
            let targets = locations.map {
                renderer.encodePick(scene: scene, frame: frame, options: BeamMetalViewOptions(mode: 0),
                                    at: $0, viewport: viewport, easierPointCloudPicking: window == .normal,
                                    radius: 0, commandBuffer: command)!
            }
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed, "Metal pick failed: \(String(describing: command.error))")
            return zip(locations, targets).map { point, target in
                BeamMetalSavedSceneRenderer.pickedPosition(from: target, at: point, viewport: viewport, frame: frame)
            }
        }
    }

    private func verifyMarkedSurfaces() throws {
        struct Truth: Decodable {
            struct Frame: Decodable {
                let layer: [String]
                let depth_m: [Float]
                let valid_return: [Bool]
                let edge: [Bool]
            }
            let width, height: Int
            let frames: [Frame]
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: "quality-control.truth.json"))
        let truth = try JSONDecoder().decode(Truth.self, from: data)
        let reader = try BeamScanStore.Reader(url: URL(fileURLWithPath: "quality-control.beamscan"))
        let control = try scene(reader, cache: nil, cached: false)
        let reference = truth.frames[0]
        var geometries: [BeamLiDARGeometry] = []
        try reader.forEachMetadata(while: { true }) { geometries.append($0.geometry) }
        let geometry = geometries[0]
        let camera = frame(geometry.cameraToWorld)
        precondition(geometry.depthSize == SIMD2(truth.width, truth.height))
        // Aim at labeled interior pixels independently of the overview.
        for window in Window.allCases {
            var hits: [String: Int] = [:]
            for y in stride(from: 0, to: truth.height, by: 3) {
                let samples = stride(from: 0, to: truth.width, by: 3).map { y * truth.width + $0 }
                    .filter { reference.valid_return[$0] && !reference.edge[$0] }
                let locations = samples.map { index -> SIMD2<Float> in
                    let position = geometry.worldPoint(x: index % truth.width, y: y, depth: reference.depth_m[index])!
                    let clip = camera.projection * SIMD4(position, 1)
                    return SIMD2(0.5 + 0.5 * clip.x / clip.w, 0.5 - 0.5 * clip.y / clip.w)
                }
                for (index, point) in zip(samples, pick(control, camera, locations, window)) {
                    if let point, abs((camera.view * SIMD4(point, 1)).z + reference.depth_m[index]) < 0.005 {
                        hits[reference.layer[index], default: 0] += 1
                    }
                }
            }
            let summary = hits.keys.sorted().map { "\($0)=\(hits[$0]!)" }.joined(separator: " ")
            print("A04 \(window.rawValue)px marked hits within 5 mm of reference depth: \(summary)")
            precondition(hits["wall"] != nil && (hits["pipe110"] != nil || hits["pipe85"] != nil),
                         "No confirmed wall or pipe hits")
        }
    }

    private struct Differences {
        var masks = 0
        var xyz = 0

        init(_ reference: [Pick], _ replay: [Pick]) {
            precondition(reference.count == replay.count)
            for (a, b) in zip(reference, replay) {
                if let a, let b {
                    if a.x.bitPattern != b.x.bitPattern || a.y.bitPattern != b.y.bitPattern
                        || a.z.bitPattern != b.z.bitPattern { xyz += 1 }
                } else if (a == nil) != (b == nil) {
                    masks += 1
                }
            }
        }
    }

    private func verifyReplayAcrossOpenPaths(_ scans: [URL]) throws {
        let csv = try String(contentsOfFile: "controlled.csv", encoding: .utf8)
        let rows = csv.split(whereSeparator: \.isNewline).dropFirst().map {
            $0.split(separator: ",", omittingEmptySubsequences: false)
        }
        precondition(rows.count == 4860, "Missing historical rays")
        let grid = (0..<9).map { y in (0..<12).map { x in SIMD2((Float(x) + 0.5) / 12, (Float(y) + 0.5) / 9) } }
        var results: [Window: [Path: [Pick]]] = [:]
        for (i, url) in scans.enumerated() {
            let reader = try BeamScanStore.Reader(url: url)
            let files = FileManager.default
            let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try files.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: root) }
            let cache = root.appendingPathComponent("cache")
            let imported = root.appendingPathComponent("import.beamscan")
            var poses: [simd_float4x4] = []
            try reader.forEachMetadata(while: { true }) { poses.append($0.geometry.cameraToWorld) }
            let ordinals = [poses.count / 4, poses.count / 2, 3 * poses.count / 4]
            let frames = ordinals.map { frame(poses[$0]) }
            for (j, ordinal) in ordinals.enumerated() {
                for k in 0..<108 {
                    let row = rows[(3 * i + j) * 108 + k]
                    precondition(row.count == 10 && Int(row[0]) == i + 1 && Int(row[1]) == ordinal
                                 && Int(row[2]) == k % 12 && Int(row[3]) == k / 12, "A02 ray order differs")
                }
            }
            var referencePoints: Data?
            for path in Path.allCases {
                try autoreleasepool {
                    let cloud: BeamMetalScene
                    switch path {
                    case .cold, .warm:
                        cloud = try scene(reader, cache: cache, cached: path == .warm)
                    case .purged:
                        try files.removeItem(at: cache)
                        cloud = try scene(BeamScanStore.Reader(url: url), cache: cache, cached: false)
                    case .reopened:
                        cloud = try scene(BeamScanStore.Reader(url: url), cache: cache, cached: true)
                    case .imported:
                        try reader.copyCommittedScan(to: imported)
                        cloud = try scene(BeamScanStore.Reader(url: imported),
                                          cache: root.appendingPathComponent("import-cache"), cached: false)
                    }
                    let surface = cloud.surfaces[0]
                    let points = Data(bytes: surface.vertices.contents(),
                                      count: surface.vertexCount * MemoryLayout<BeamMetalPoint>.stride)
                    if let referencePoints {
                        precondition(points == referencePoints, "The ordered point buffer changed on \(path)")
                    } else {
                        referencePoints = points
                    }
                    for window in Window.allCases {
                        let picks = frames.flatMap { camera in grid.flatMap { pick(cloud, camera, $0, window) } }
                        results[window, default: [:]][path, default: []] += picks
                    }
                }
            }
            print("C04 scan \(i + 1)/15: \(poses.count) frames, identical point buffers on all five paths")
            fflush(stdout)
        }
        try writeResults(results, rows: rows)
        for window in Window.allCases {
            let reference = results[window]![.cold]!
            precondition(reference.count == 4860)
            let hits = reference.compactMap { $0 }.count
            precondition(hits > 0 && hits < reference.count, "Expected both hits and misses")
            var changed = reference
            let hit = reference.firstIndex { $0 != nil }!
            let miss = reference.firstIndex { $0 == nil }!
            changed[hit]!.x = reference[hit]!.x.nextUp
            changed[miss] = reference[hit]
            let control = Differences(reference, changed)
            precondition(control.xyz == 1 && control.masks == 1, "Replay failed to detect mutations")
            print("C04 \(window.rawValue)px cold: \(hits) hits, \(reference.count - hits) misses, mutation control passed")
            for path in Path.allCases where path != .cold {
                let diff = Differences(reference, results[window]![path]!)
                print("C04 \(window.rawValue)px \(path.rawValue): mask changes=\(diff.masks)/4860, XYZ changes=\(diff.xyz)/\(hits)")
                fflush(stdout)
                precondition(diff.masks == 0 && diff.xyz == 0, "Open paths yielded different picks")
            }
            for (source, offset) in [("map", 0), ("frames", 1)] {
                let column = (window == .normal ? 4 : 7) + offset
                var lost = 0, gained = 0
                for (row, point) in zip(rows, reference) {
                    precondition(row[column] == "1" || row[column] == "0")
                    if row[column] == "1" && point == nil { lost += 1 }
                    if row[column] == "0" && point != nil { gained += 1 }
                }
                print("C04 \(window.rawValue)px vs A02 \(source): lost=\(lost), gained=\(gained)")
            }
        }
        print("Beam geometry replay checks passed")
    }

    /// Keep ray-level evidence in the driver's private run directory, without archive names.
    private func writeResults(_ results: [Window: [Path: [Pick]]], rows: [[Substring]]) throws {
        var csv = "scan,frame,x,y,window_px,path,hit,x_bits,y_bits,z_bits\n"
        for window in Window.allCases {
            for path in Path.allCases {
                let picks = results[window]![path]!
                precondition(picks.count == rows.count)
                for (row, point) in zip(rows, picks) {
                    csv += "\(row.prefix(4).joined(separator: ",")),\(window.rawValue),\(path.rawValue),"
                    if let point {
                        csv += "1,\(point.x.bitPattern),\(point.y.bitPattern),\(point.z.bitPattern)\n"
                    } else {
                        csv += "0,,,\n"
                    }
                }
            }
        }
        try Data(csv.utf8).write(to: URL(fileURLWithPath: "geometry-replay.csv"), options: .withoutOverwriting)
    }
}
