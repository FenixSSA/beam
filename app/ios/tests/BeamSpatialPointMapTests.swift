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
import SQLite3
import simd

@main
struct BeamSpatialPointMapTests {
    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--leave-uncommitted" {
            let model = BeamLivePointMap(cacheURL: URL(fileURLWithPath: CommandLine.arguments[2]))
            model.prepare(around: .zero, maximumBlockCount: 1)
            precondition(model.committedBlockCount == 1)
            model.stage(observations: [sample(x: 1.0125), sample(x: 0.0525, near: true)], around: .zero)
            precondition(model.error == nil)
            // Terminate without deinit or ROLLBACK to simulate loss of the recording process.
            _exit(0)
        }
        try verifyLiveVisibility()
        try verifyCommittedGeneration()
        try verifyPersistentCoverage()
        try verifyOppositeFacesAtBlockBoundaries()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-beam-map-\(UUID().uuidString).sqlite")
        let store = try BeamSpatialPointMap(url: url, maximumWorkingPoints: 15_000)
        let color = SIMD3<Float>(1, 0, 0)
        func point(_ x: Float, _ y: Float, _ z: Float) -> BeamMetalPoint {
            BeamMetalPoint(position: SIMD3(x, y, z), color: color)
        }

        var total = 0
        var initial: BeamSpatialPointMap.Snapshot?
        for area in 0..<20 {
            let offset = Float(area) * 9.6
            var samples = [BeamMetalPoint]()
            for x in 0..<20 {
                for y in 0..<20 {
                    for z in 0..<25 {
                        samples.append(point(offset + (Float(x) + 0.5) * 0.025,
                                             (Float(y) + 0.5) * 0.025, (Float(z) + 0.5) * 0.025))
                    }
                }
            }
            let snapshot = try store.update(samples, around: SIMD3(offset, 0, 0))
            total += samples.count
            precondition(snapshot.archivedPointCount == total)
            precondition(snapshot.blocks.reduce(0) { $0 + $1.points.count } == 10_000)
            if area == 0 { initial = snapshot }
        }
        precondition(total == 200_000)
        let revisited = try store.update([point(0.0125, 0.0125, 0.0125)], around: .zero)
        precondition(revisited.archivedPointCount == total)
        precondition(revisited.blocks.map(\.revision) == initial?.blocks.map(\.revision))
        precondition(revisited.blocks.first?.points.count == 10_000)

        let expanded = try store.update([point(-0.0125, 0.0125, 0.0125),
                                         point(0.7, 0.0125, 0.0125)], around: .zero)
        precondition(expanded.archivedPointCount == total + 2)
        precondition(expanded.blocks.count == 2)
        precondition(Set(expanded.blocks.map(\.id)).count == 2)
        let unchanged = try store.update([point(-0.0125, 0.0125, 0.0125),
                                          point(0.7, 0.0125, 0.0125)], around: .zero)
        precondition(unchanged.blocks.map(\.revision) == expanded.blocks.map(\.revision))
        let edited = try store.update([point(0.675, 0.0125, 0.0125)], around: .zero)
        precondition(edited.archivedPointCount == total + 3)
        let previous = Dictionary(uniqueKeysWithValues: unchanged.blocks.map { ($0.id, $0.revision) })
        precondition(edited.blocks.filter { previous[$0.id] != $0.revision }.count == 1)
        print("BeamSpatialPointMap tests passed with \(edited.archivedPointCount) archived points")
    }

    private static func verifyLiveVisibility() throws {
        let suspect = SIMD3<Float>(0, 0, -1)
        let point = BeamPointObservation(point: BeamMetalPoint(position: suspect, color: SIMD3(1, 0, 0)),
                                         evidence: SIMD4(0, 0, 1, 13_000))
        func view(_ x: Float, _ depth: Float, confidence: UInt8 = 2) -> BeamSurfaceVisibility.LiveView {
            let size = 32
            var pose = matrix_identity_float4x4
            pose.columns.3.x = x
            let geometry = BeamLiDARGeometry(intrinsics: simd_float3x3(columns: (SIMD3(24, 0, 0), SIMD3(0, 24, 0), SIMD3(16, 16, 1))),
                                             imageSize: SIMD2(repeating: size), depthSize: SIMD2(repeating: size), cameraToWorld: pose)
            return Array(repeating: depth, count: size * size).withUnsafeBytes { depths in
                Array(repeating: confidence, count: size * size).withUnsafeBytes { levels in
                    let pixels = BeamDepthPixels(samples: BeamPixelPlane(address: depths.baseAddress!, rowBytes: size * 4,
                                                                         widthBytes: size * 4, height: size),
                                                 confidence: BeamPixelPlane(address: levels.baseAddress!, rowBytes: size,
                                                                            widthBytes: size, height: size))
                    return BeamSurfaceVisibility.LiveView(geometry, depth: pixels, filter: BeamDepthFilter())!
                }
            }
        }

        func sample(_ model: BeamLivePointMap, number: Int, _ x: Float, _ d: Float,
                    confidence: UInt8 = 2, observesPoint: Bool = false) -> Int {
            model.stage(observations: observesPoint ? [point] : [], around: SIMD3(x, 0, 0),
                        visibility: view(x, d, confidence: confidence))
            model.publish(throughBlockCount: number)
            precondition(model.error == nil)
            return model.workingSnapshot.archivedPointCount
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beam-live-visibility-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("live.sqlite")
        let model = BeamLivePointMap(cacheURL: url)
        let inputs: [(Float, Float, UInt8, Bool, Int)] = [
            (0, 0, 2, true, 1),
            (0.14, 2, 2, false, 1),
            (0.16, 2, 2, false, 1),
            (0.28, 0.7, 2, false, 1),
            (0.30, 2, 1, false, 1),
            (0.32, 0, 2, false, 1),
            (0.29, 2, 2, false, 1),
            (0.44, 2, 2, false, 0),
            (0.45, 1, 2, true, 1)
        ]
        for (index, input) in inputs.enumerated() {
            let count = sample(model, number: index + 1, input.0, input.1,
                                   confidence: input.2, observesPoint: input.3)
            precondition(count == input.4, "Unexpected visibility after frame \(index + 1)")
        }
        precondition(model.workingSnapshot.blocks.flatMap(\.points).map(\.position) == [point.point.position])

        var saved: [BeamMetalPoint] = []
        let loaded = try BeamSpatialPointMap.visitPublishedBlocks(at: url, matching: inputs.count, while: { true }) {
            saved += $0
        }
        let incomplete = try BeamSpatialPointMap.visitPublishedBlocks(at: url, matching: inputs.count + 1, while: { true }) {
            _ in fatalError("An incomplete cache must not supply preview points")
        }
        precondition(loaded && !incomplete && saved.map(\.position) == [point.point.position])

        let confirmedURL = root.appendingPathComponent("confirmed.sqlite")
        do {
            let confirmed = BeamLivePointMap(cacheURL: confirmedURL)
            precondition(sample(confirmed, number: 1, 0, 1, observesPoint: true) == 1)
            precondition(sample(confirmed, number: 2, 0.15, 1) == 1)
        }
        let reopened = BeamLivePointMap(cacheURL: confirmedURL)
        for index in 2..<5 {
            let count = sample(reopened, number: index + 1, Float(index) * 0.15, 2)
            precondition(count == 1, "The separately confirmed surface must survive reopening and clear-space conflicts")
        }
    }

    private static func verifyOppositeFacesAtBlockBoundaries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("beam-two-sides-\(UUID().uuidString).sqlite")
        let store = try BeamSpatialPointMap(url: url)
        func observation(_ x: Float, color: SIMD3<Float>, direction: Float, quality: Float) -> BeamPointObservation {
            BeamPointObservation(point: BeamMetalPoint(position: SIMD3(x, 0, 0), color: color),
                                 evidence: SIMD4(0, 0, direction, quality))
        }
        let firstColor = SIMD3<Float>(1, 0, 0), oppositeColor = SIMD3<Float>(0, 1, 0)
        let improvedColor = SIMD3<Float>(0, 0, 1)
        // These positions have the same local cell index in two neighboring signed blocks.
        let initial = try store.update(observations: [
            observation(-0.016, color: firstColor, direction: 1, quality: 2),
            observation(-0.005, color: oppositeColor, direction: -1, quality: 2),
            observation(0.7825, color: firstColor, direction: 1, quality: 2),
            observation(0.793, color: oppositeColor, direction: -1, quality: 2)
        ], around: .zero)
        precondition(initial.archivedPointCount == 4 && initial.blocks.count == 2)
        let revised = try store.update(observations: [
            observation(-0.012, color: improvedColor, direction: 1, quality: 3),
            observation(0.789, color: improvedColor, direction: -1, quality: 3)
        ], around: .zero)
        precondition(revised.archivedPointCount == 4)
        let negative = revised.blocks.first { $0.id.x == -1 }!
        let positive = revised.blocks.first { $0.id.x == 0 }!
        precondition(negative.points.map(\.color) == [SIMD4(improvedColor, 1), SIMD4(oppositeColor, 1)])
        precondition(positive.points.map(\.color) == [SIMD4(firstColor, 1), SIMD4(improvedColor, 1)])
    }

    private static func verifyCommittedGeneration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("cache.sqlite")
        func read(_ key: String, blocks: Int) -> BeamLivePointMap {
            let map = BeamLivePointMap(cacheURL: url)
            map.prepare(around: .zero, maximumBlockCount: blocks, matching: key)
            precondition(map.error == nil)
            return map
        }
        try autoreleasepool {
            let initial = read("original", blocks: 1)
            initial.stage(observations: [sample(x: 0.0125)], around: .zero)
            initial.publish(throughBlockCount: 1)
            precondition(initial.workingSnapshot.publishedBlocks == 1)
            try initial.seal("original", blocks: 1)
        }
        autoreleasepool {
            let same = read("original", blocks: 1)
            precondition(same.committedBlockCount == 1 && same.workingSnapshot.archivedPointCount == 1)
        }
        autoreleasepool {
            let other = read("replacement", blocks: 1)
            precondition(other.committedBlockCount == 0 && other.workingSnapshot.archivedPointCount == 0)
            other.stage(observations: [sample(x: 0.5125)], around: .zero)
            other.publish(throughBlockCount: 1)
            // No seal on a cancelled rebuild, even if the block count is correct.
        }
        autoreleasepool {
            let incomplete = read("replacement", blocks: 1)
            precondition(incomplete.committedBlockCount == 0 && incomplete.workingSnapshot.blocks.isEmpty)
        }
    }

    private static func verifyPersistentCoverage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("beam-coverage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("coverage.sqlite")
        let near = sample(x: 0.0525, near: true)
        let first = sample(x: 0.0125)
        var resolves = 0
        var active: BeamLivePointMap? = BeamLivePointMap(resolveCacheURL: {
            resolves += 1
            return url
        })
        precondition(resolves == 0)
        active!.prepare(around: .zero, maximumBlockCount: 0)
        precondition(resolves == 1 && active!.error == nil && active!.committedBlockCount == 0)
        active!.stage(observations: [first, near], around: .zero)
        active!.refresh(around: .zero)
        precondition(active!.workingSnapshot.archivedPointCount == 0, "An uncommitted frame must stay invisible")
        active!.publish(throughBlockCount: 1)
        precondition(active!.committedBlockCount == 1 && active!.workingSnapshot.archivedPointCount == 1)
        let competing = BeamLivePointMap(cacheURL: url)
        competing.prepare(around: .zero)
        precondition((competing.error as NSError?)?.code == Int(SQLITE_BUSY))
        active = nil

        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--leave-uncommitted", url.path]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)

        active = BeamLivePointMap(cacheURL: url)
        active!.prepare(around: .zero, maximumBlockCount: 2)
        precondition(active!.error == nil && active!.committedBlockCount == 1)
        precondition(active!.workingSnapshot.archivedPointCount == 1, "Staged data must roll back after process exit")
        active!.stage(observations: [sample(x: 2.0125)], around: .zero)
        active!.publish(throughBlockCount: 1)
        precondition(active!.committedBlockCount == 1 && active!.workingSnapshot.archivedPointCount == 1)
        active!.stage(observations: [near], around: .zero)
        active!.publish(throughBlockCount: 2, refreshing: false)
        precondition(active!.committedBlockCount == 2 && active!.workingSnapshot.archivedPointCount == 1)
        active!.refresh(around: .zero)
        precondition(active!.workingSnapshot.archivedPointCount == 2, "Confirmed near evidence must survive reopening")
        active!.publish(throughBlockCount: 3)
        precondition(active!.committedBlockCount == 3, "Even a raw block without accepted points advances replay")
        active!.stage(observations: [sample(x: 3.0125)], around: .zero)
        active!.publish(throughBlockCount: 5)
        precondition((active!.error as NSError?)?.code == Int(SQLITE_MISUSE))
        active = nil

        active = BeamLivePointMap(cacheURL: url)
        active!.prepare(around: .zero, maximumBlockCount: 3)
        precondition(active!.committedBlockCount == 3 && active!.workingSnapshot.archivedPointCount == 2)
        active!.prepare(around: .zero, maximumBlockCount: 2)
        precondition(active!.error == nil && active!.committedBlockCount == 0 && active!.workingSnapshot.archivedPointCount == 0)
        active!.stage(observations: [first], around: .zero)
        active!.publish(throughBlockCount: 1)
        active = nil

        try mutateDatabase(url, "UPDATE blocks SET points = X'01'")
        active = BeamLivePointMap(cacheURL: url)
        active!.prepare(around: .zero, maximumBlockCount: 1)
        precondition(active!.error == nil && active!.committedBlockCount == 0, "Malformed geometry must rebuild the cache")
        active = nil
        try mutateDatabase(url, "PRAGMA user_version = 999")
        active = BeamLivePointMap(cacheURL: url)
        active!.prepare(around: .zero)
        precondition(active!.error == nil && active!.committedBlockCount == 0, "Old cache schemas must rebuild")
        active = nil
        try Data("not a SQLite database".utf8).write(to: url)
        active = BeamLivePointMap(cacheURL: url)
        active!.prepare(around: .zero)
        precondition(active!.error == nil && active!.committedBlockCount == 0)

        let temporary = BeamLivePointMap()
        temporary.prepare(around: .zero)
        temporary.stage(observations: [first], around: .zero)
        temporary.publish(throughBlockCount: 1)
        precondition(temporary.error == nil && temporary.committedBlockCount == 1 &&
                     temporary.workingSnapshot.archivedPointCount == 1)
    }

    private static func sample(x: Float, near: Bool = false) -> BeamPointObservation {
        let point = BeamMetalPoint(position: SIMD3(x, 0.0125, 0.0125), color: SIMD3(1, 0, 0))
        return BeamPointObservation(point: point, evidence: SIMD4(0, 0, 1, 2), requiresConfirmation: near)
    }

    private static func mutateDatabase(_ url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
