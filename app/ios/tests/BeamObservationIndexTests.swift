// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

@main
enum BeamObservationIndexTests {
    typealias Index = BeamObservationIndex
    typealias Bounds = Index.Bounds3D
    typealias Reader = BeamScanStore.Reader

    static func main() throws {
        precondition(CommandLine.arguments.count >= 2)
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let source = root.appendingPathComponent("quality-control.beamscan")
        let scan = root.appendingPathComponent(UUID().uuidString + ".beamscan")
        try makePasses(from: source, at: scan)
        defer { try? FileManager.default.removeItem(at: scan) }
        let reader = try Reader(url: scan)
        try verifyIndexAgainstFullScan(reader)
        try verifySharedTrajectory(reader, in: root)
        try verifyVisibleDetailBudget(reader)
        try verifyLocalDepthAndCancellation(reader)
        if CommandLine.arguments.count == 3 {
            try profile(Reader(url: URL(fileURLWithPath: CommandLine.arguments[2])))
        }
        print("D01 D02 full-grid equality, passes, cancellation, stale-key rejection and cache budget passed")
    }

    // Preserve the calibrated A04 pixels, grouping its frames into three blocks.
    private static func makePasses(from source: URL, at scan: URL) throws {
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: false)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("index.json"))) as! [String: Any]
        var blocks: [[String: Int]] = []
        for group in [[0, 1], [2], [3, 4]] {
            var bytes = Data()
            for i in group { bytes += try Data(contentsOf: BeamScanStore.blockURL(i, in: source)) }
            try bytes.write(to: BeamScanStore.blockURL(blocks.count, in: scan))
            blocks.append(["frames": group.count, "bytes": bytes.count])
        }
        json["blocks"] = blocks
        try JSONSerialization.data(withJSONObject: json).write(to: scan.appendingPathComponent("index.json"))
        let history: [String: Any] = ["version": 1, "excluded": [1],
                                      "starts": (0..<3).map { ["block": $0, "inferred": false] }]
        try JSONSerialization.data(withJSONObject: history).write(to: scan.appendingPathComponent("capture-history.json"))
    }

    private struct Sample: Hashable {
        let timestamp: Double
        let pixel: SIMD2<Int>
        let point: SIMD3<Float>
        let confidence: UInt8?
    }

    private static func exhaustive(_ reader: Reader, _ filter: BeamDepthFilter, _ bounds: Bounds) throws -> Set<Sample> {
        var result = Set<Sample>()
        try reader.forEachDepthFrame(while: { true }, selecting: { $0 }) { metadata, depth in
            let geometry = metadata.geometry
            for y in 0..<depth.height {
                for x in 0..<depth.width {
                    let d = depth.samples.row(y).loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                    let level = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
                    if filter.accepts(d, confidence: level), let point = geometry.worldPoint(x: x, y: y, depth: d),
                       all(point .>= bounds.minimum), all(point .<= bounds.maximum) {
                        result.insert(Sample(timestamp: metadata.timestamp, pixel: SIMD2(x, y), point: point, confidence: level))
                    }
                }
            }
        }
        return result
    }

    private static func verifyIndexAgainstFullScan(_ reader: Reader) throws {
        let regions = [
            Bounds(center: [0, 0, -0.445], radius: 0.018),
            Bounds(center: [-0.15, 0, -0.5], radius: 0.006),
            Bounds(center: [0, 0, -0.8], radius: 0.12),
            Bounds(center: [5, 5, 5], radius: 0.01),
            Bounds(center: [0, 0, -0.6], radius: 0.7)
        ]
        let filter = BeamDepthFilter()
        let index = try Index(reader: reader, filter: filter)
        for region in regions {
            let refs = try index.candidates(in: region, key: index.key)
            let truth = try exhaustive(reader, filter, region)
            let samples = try index.samples(in: region, key: index.key, progress: Progress())
            let actual = samples.map { Sample(timestamp: $0.frame.timestamp, pixel: $0.pixel, point: $0.position, confidence: $0.confidence) }
            precondition(Set(actual) == truth && actual.count == truth.count)
            precondition(Set(refs).count == refs.count && Set(samples.map(\.frame)).isSubset(of: Set(refs)))
            for ref in refs {
                precondition(ref.pass == ref.block && ref.block != 1)
                precondition(ref.timestamp == Double((ref.block == 0 ? 1 : 4) + ref.frame))
            }
        }
        let offscreen = try index.candidates(in: regions[3], key: index.key)
        precondition(offscreen.isEmpty)
        let preview = try reader.previewing(1..<2)
        let visible = try Index(reader: preview, filter: filter)
        let hidden = try visible.candidates(in: regions[0], key: visible.key)
        precondition(hidden.count == 1 && hidden[0].block == 1 && hidden[0].pass == 1)
    }

    private static let projection = simd_float4x4(columns: (
        [1.73, 0, 0, 0], [0, 1.73, 0, 0], [0, 0, -1.00025, -1], [0, 0, -0.025006, 0]
    ))

    private static func verifyVisibleDetailBudget(_ reader: Reader) throws {
        let filter = BeamDepthFilter()
        let index = try Index(reader: reader, filter: filter)
        let seed = SIMD3<Float>(0, 0, -0.445)
        let ray = BeamSurfacePicker.Ray3D(origin: .zero, direction: seed, radius: 0.012)
        guard case .confirmed(let before) = try index.pick(ray: ray, near: seed, progress: Progress()) else { fatalError() }
        let previousCache = index.cachedBytes
        func detail(_ limit: Int, progress: Progress = Progress()) throws -> [BeamMetalPoint] {
            try index.visibleDetail(near: seed, viewProjection: projection, key: index.key, byteLimit: limit, progress: progress)
        }
        let small = try detail(8192)
        let large = try detail(2 * 1024 * 1024)
        let empty = try detail(0)
        precondition(empty.isEmpty && !small.isEmpty && large.count > small.count)
        precondition((small.capacity + small.count) * MemoryLayout<BeamMetalPoint>.stride <= 8192)
        precondition((large.capacity + large.count) * MemoryLayout<BeamMetalPoint>.stride <= 2 * 1024 * 1024)
        let truth = try exhaustive(reader, filter, Bounds(center: seed, radius: 0.25))
        let valid = Set(truth.map(\.point))
        let odd = Set(truth.filter { $0.pixel.x % 2 == 1 || $0.pixel.y % 2 == 1 }.map(\.point))
        let positions = large.map { SIMD3($0.position.x, $0.position.y, $0.position.z) }
        precondition(Set(positions).isSubset(of: valid) && !odd.isDisjoint(with: positions))
        for point in large {
            let clip = projection * point.position
            precondition(clip.w > 0 && abs(clip.x) <= clip.w && abs(clip.y) <= clip.w)
        }
        let cancelled = Progress()
        cancelled.cancel()
        do {
            _ = try detail(8192, progress: cancelled)
            fatalError("Cancelled detail changed the active patch")
        } catch is CancellationError {}
        var checks = 0
        do {
            _ = try reader.readFrame(inSelectedBlock: 1, at: 1, while: { checks += 1; return checks < 3 })
            fatalError("Skipped header traversal ignored cancellation")
        } catch is CancellationError {}
        let selected = try reader.readFrame(inSelectedBlock: 1, at: 1, while: { true })
        let original = try reader.readPhotoFrame(at: 4)
        precondition(selected.metadata.timestamp == 5 && original.packedPixels == selected.packedPixels)
        let next = try index.visibleDetail(near: [0.094125, 0, -0.6275], viewProjection: projection, key: index.key,
                                           progress: Progress())
        precondition(!next.isEmpty && index.cachedBytes == previousCache)
        guard case .confirmed(let after) = try index.pick(ray: ray, near: seed, progress: Progress()) else { fatalError() }
        precondition(before.frame == after.frame && before.pixel == after.pixel && before.position == after.position)
        print("G06 visible detail \(small.count)/\(large.count) points, two budgets, cancellation, pick parity passed")
    }

    private static func verifySharedTrajectory(_ reader: Reader, in root: URL) throws {
        let cache = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cache) }
        let shift = SIMD3<Float>(0.125, 0, 0)
        let filter = BeamDepthFilter()
        var poses: [Int: simd_float4x4] = [:]
        try reader.forEachMetadata(while: { true }) { metadata in
            var pose = metadata.geometry.cameraToWorld
            pose.columns.3 += SIMD4(shift, 0)
            poses[poses.count] = pose
        }
        let moved = try BeamScanTrajectory(reader: reader, poses: poses)
        let original = try Index(reader: reader, filter: filter)
        let shifted = try Index(reader: reader, filter: filter, trajectory: moved)
        precondition(original.key != shifted.key)
        let seed = SIMD3<Float>(0, 0, -0.445)
        let before = BeamSurfacePicker.Ray3D(origin: .zero, direction: seed, radius: 0.012)
        let after = BeamSurfacePicker.Ray3D(origin: shift, direction: seed, radius: 0.012)
        guard case .confirmed(let first) = try original.pick(ray: before, near: seed, progress: Progress()),
              case .confirmed(let last) = try shifted.pick(ray: after, near: seed + shift, progress: Progress()) else {
            fatalError("A04 failed to pick the shifted foreground")
        }
        precondition(first.frame == last.frame && first.pixel == last.pixel)
        precondition(simd_distance(last.position, first.position + shift) < 0.00001)
        do {
            _ = try shifted.candidates(in: .init(center: seed, radius: 0.02), key: original.key)
            fatalError("A trajectory change must invalidate the pick")
        } catch Index.Failure.staleGeometry {}
        let offset = try reader.firstFrameIndex(inSelectedBlock: 1)
        precondition(offset == 2)
        func assertShifted(_ a: [BeamMetalPoint], _ b: [BeamMetalPoint]) {
            precondition(!a.isEmpty && !b.isEmpty)
            for edge in [min as (Float, Float) -> Float, max] {
                let left = a.dropFirst().reduce(a[0].position.x) { edge($0, $1.position.x) }
                let right = b.dropFirst().reduce(b[0].position.x) { edge($0, $1.position.x) }
                precondition(abs(right - left - shift.x) < 0.012)
            }
        }
        let block = try BeamGeometrySource.block(reader: reader, number: 1, filter: filter, while: { true })
        let other = try BeamGeometrySource.block(reader: reader, number: 1, filter: filter, trajectory: moved, while: { true })
        assertShifted(block, other)
        func overview(_ trajectory: BeamScanTrajectory) throws -> (points: [BeamMetalPoint], fromCache: Bool) {
            try BeamGeometrySource.overview(reader: reader, filter: filter, trajectory: trajectory, cacheDirectory: cache,
                                           while: { true }, report: { _ in })
        }
        let raw = try overview(.original)
        let corrected = try overview(moved)
        precondition(!raw.fromCache && !corrected.fromCache)
        assertShifted(raw.points, corrected.points)
        let reopened = try overview(.original)
        let again = try overview(moved)
        precondition(reopened.fromCache && again.fromCache)
        assertShifted(reopened.points, again.points)
        do {
            _ = try Index(reader: reader.previewing(), filter: filter, trajectory: moved)
            fatalError("Changing the active passes must invalidate a trajectory")
        } catch BeamScanTrajectory.Failure.staleInput {}
        try moved.validate(reader: Reader(url: reader.url))
        print("F03 shared trajectory across selected blocks, cached overview and measured picks passed")
    }

    private static func verifyLocalDepthAndCancellation(_ reader: Reader) throws {
        let filter = BeamDepthFilter(maximum: 0.6)
        let region = Bounds(center: [0, 0, -0.445], radius: 0.025)
        let index = try Index(reader: reader, filter: filter, cacheByteLimit: 24 * 1024)
        let samples = try index.samples(in: region, key: index.key, progress: Progress())
        precondition(!samples.isEmpty && samples.contains { $0.normal?.z ?? 0 > 0.98 })
        precondition(index.cachedBytes > 0 && index.cachedBytes <= 24 * 1024)
        for size: Float in [0.012, 0.03, 0.004] {
            let bounds = Bounds(center: [0.005, 0, -0.448], radius: size)
            let truth = try exhaustive(reader, filter, bounds)
            let points = try index.samples(in: bounds, key: index.key, progress: Progress())
            precondition(!truth.isEmpty && points.count == truth.count)
            precondition(Set(points.map(\.position)) == Set(truth.map(\.point)))
            precondition(index.cachedBytes <= 24 * 1024)
        }
        index.purgeCache()
        precondition(index.cachedBytes == 0)
        var checks = 0
        do {
            _ = try Index(reader: reader, filter: filter, while: { checks += 1; return checks < 4 })
            preconditionFailure("Partial index escaped cancellation")
        } catch is CancellationError {}
        let cancelled = Progress()
        cancelled.cancel()
        do {
            _ = try index.samples(in: region, key: index.key, progress: cancelled)
            preconditionFailure("Returned a cancelled sample")
        } catch is CancellationError {}
        let other = try BeamGeometryKey.make(reader: reader, filter: BeamDepthFilter())
        do {
            _ = try index.samples(in: region, key: other, progress: Progress())
            preconditionFailure("Returned a stale sample")
        } catch Index.Failure.staleGeometry {}
        let noCache = try Index(reader: reader, filter: filter, cacheByteLimit: 0)
        let replay = try noCache.samples(in: region, key: noCache.key, progress: Progress())
        precondition(noCache.cachedBytes == 0 && replay.map(\.position) == samples.map(\.position))
        // This reader owns a temporary fixture, never a supplied archive.
        let block = reader.fileURL(forBlock: 0)!
        let replacement = try Data(contentsOf: block)
        try replacement.write(to: block, options: .atomic)
        do {
            _ = try index.samples(in: region, key: index.key, progress: Progress())
            preconditionFailure("Same-length replacement accepted by stale reader")
        } catch Index.Failure.staleGeometry {}
    }

    private static func profile(_ reader: Reader) throws {
        let clock = { ProcessInfo.processInfo.systemUptime }
        let start = clock()
        let filter = BeamDepthFilter()
        let index = try Index(reader: reader, filter: filter)
        print("D02 frames=\(reader.summary.frameCount) metadata_ms=\((clock() - start) * 1000)")
        var seed: SIMD3<Float>?
        var camera = SIMD3<Float>.zero
        var view = matrix_identity_float4x4
        var grid: [SIMD3<Float>] = []
        try reader.readBlock(reader.summary.blockCount / 2) { frame in
            let points = frame.makePointCloud(filter: filter)
            guard seed == nil, !points.isEmpty else { return }
            let p = points[points.count / 2].position, c = frame.metadata.geometry.cameraToWorld.columns.3
            seed = SIMD3(p.x, p.y, p.z)
            camera = SIMD3(c.x, c.y, c.z)
            view = frame.metadata.geometry.cameraToWorld.inverse
            frame.withPixels { _, depth in
                for j in 1...7 {
                    for i in 1...7 {
                        let x = i * depth.width / 8, y = j * depth.height / 8
                        let z = depth.samples.row(y).loadUnaligned(fromByteOffset: 4 * x, as: Float.self)
                        let level = depth.confidence?.row(y).load(fromByteOffset: x, as: UInt8.self)
                        if filter.accepts(z, confidence: level), let p = frame.metadata.geometry.worldPoint(x: x, y: y, depth: z) {
                            grid.append(p)
                        }
                    }
                }
            }
        }
        guard let seed else { fatalError("Missing profile seed") }
        let bounds = Bounds(center: seed, radius: 0.035)
        let begin = clock()
        let observations = try index.samples(in: bounds, key: index.key, progress: Progress())
        let cold = clock() - begin
        let truth = try exhaustive(reader, filter, bounds)
        precondition(observations.count == truth.count && Set(observations.map(\.position)) == Set(truth.map(\.point)))
        let drag = clock()
        var hits = 0
        for i in 0..<20 {
            let point = seed + SIMD3(Float(i) * 0.0005, 0, 0)
            let ray = BeamSurfacePicker.Ray3D(origin: camera, direction: point - camera, radius: 0.012)
            if case .confirmed = try index.pick(ray: ray, near: point, progress: Progress()) { hits += 1 }
        }
        print("D02 samples=\(observations.count) first_ms=\(cold * 1000) mean_drag_ms=\((clock() - drag) * 50) cached_bytes=\(index.cachedBytes)")
        print("D03 confirmed=\(hits)/20, repeated nearby aims, no independent target")
        let aim = projection * view
        let startDetail = clock()
        let detail = try index.visibleDetail(near: seed, viewProjection: aim, key: index.key, progress: Progress())
        let switchDetail = clock()
        let moved = try index.visibleDetail(near: seed + [0.1, 0, 0], viewProjection: aim, key: index.key, progress: Progress())
        let moveTime = clock() - switchDetail
        print(String(format: "G06 first=%d in %.3f ms, next=%d in %.3f ms, CPU capacity=%d bytes",
                     detail.count, (switchDetail - startDetail) * 1000, moved.count, moveTime * 1000,
                     detail.capacity * MemoryLayout<BeamMetalPoint>.stride))
        var confirmed = 0, ambiguous = 0, missing = 0
        let beginGrid = clock()
        for p in grid {
            let ray = BeamSurfacePicker.Ray3D(origin: camera, direction: p - camera, radius: 0.012)
            switch try index.pick(ray: ray, near: p, progress: Progress()) {
            case .confirmed: confirmed += 1
            case .ambiguous: ambiguous += 1
            case .missing: missing += 1
            }
        }
        print(String(format: "D03 7x7 raw depth grid: %d eligible, %d confirmed, %d ambiguous, %d missing, %.3f ms total. No independent truth.",
                     grid.count, confirmed, ambiguous, missing, (clock() - beginGrid) * 1000))
    }
}
