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
import SQLite3

/// Spatial index for the live view. Its owner confines it to a serial worker.
final class BeamSpatialPointMap {
    struct Block {
        let id: SIMD3<Int32>
        let revision: Int64
        let points: [BeamMetalPoint]
        /// Sign bit of each published visibility rank. Empty when none of
        /// the cells has support from two independent camera directions.
        var directionalSupport: [UInt32] = []

        func hasDirectionalSupport(at index: Int) -> Bool {
            points.indices.contains(index) && directionalSupport.indices.contains(index >> 5)
                && directionalSupport[index >> 5] & (UInt32(1) << (index & 31)) != 0
        }
    }

    struct CoverageWindow {
        let originAndSide: SIMD4<Int32>
        /// One bit per recorded block whose detailed points are absent from the snapshot.
        let omittedBlocks: [UInt32]
    }

    struct Snapshot {
        var blocks: [Block] = []
        var archivedPointCount = 0
        var publishedBlocks = 0
        var coverageWindow: CoverageWindow?

        var workingBytes: Int {
            let windowBytes = (coverageWindow?.omittedBlocks.count ?? 0) * MemoryLayout<UInt32>.stride
            return blocks.reduce(windowBytes) {
                $0 + $1.points.capacity * MemoryLayout<BeamMetalPoint>.stride
                    + $1.directionalSupport.capacity * MemoryLayout<UInt32>.stride
            }
        }
    }

    fileprivate let url: URL
    private let isPersistent: Bool
    private var database: OpaquePointer?
    private var reader: OpaquePointer?
    private var cacheLock: FileHandle?
    private var removeOnClose = false
    private let maximumWorkingPoints: Int
    private let maximumWorkingBlocks: Int
    private let workingRadius = 6
    private static let coverageWindowRadius: Int32 = 10
    private static let cellSize: Float = 0.025
    private static let blockBits = 5
    private static let cellsPerAxis = 1 << blockBits
    static let blockSize = cellSize * Float(cellsPerAxis)
    private static let pointsPerBlock = cellsPerAxis * cellsPerAxis * cellsPerAxis
    private struct Progress {
        var blocks = 0
        var revision: Int64 = 0
        var points = 0
        var nearSamples: [SIMD3<Int32>: SIMD3<Float>] = [:]
        var visibility: [BeamSurfaceVisibility.LiveView] = []
    }

    private struct NearSample {
        let id: SIMD3<Int32>
        let position: SIMD3<Float>
    }

    private static let schemaVersion = 3
    private static let applicationID = 0x424D4356
    private static let maximumNearSamples = 16_384
    private var committed = Progress()
    private var staged: Progress?
    private var workingBlocks: [SIMD3<Int32>: Block] = [:]
    private var workingSnapshot = Snapshot()
    private var workingCenter: SIMD3<Int32>?
    private lazy var cellLookup = [Cell](repeating: Cell(), count: Self.pointsPerBlock)

    var committedBlockCount: Int { committed.blocks }

    init(url: URL, maximumWorkingPoints: Int = 180_000, maximumWorkingBlocks: Int = 64,
         persistent: Bool = false, maximumBlockCount: Int? = nil, validationOrigin: SIMD3<Float>? = nil,
         generation: String? = nil) throws {
        precondition(maximumWorkingPoints > 0 && (1...Int(Int32.max)).contains(maximumWorkingBlocks))
        guard url.isFileURL, maximumBlockCount.map({ $0 >= 0 }) ?? true else {
            throw NSError(domain: "BeamSpatialPointMap", code: Int(SQLITE_MISUSE))
        }
        self.url = url
        isPersistent = persistent
        self.maximumWorkingPoints = maximumWorkingPoints
        self.maximumWorkingBlocks = maximumWorkingBlocks
        var created = false
        do {
            if persistent {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                cacheLock = try lockPersistentCache()
            }
            created = try createDatabaseIfNeeded()
            removeOnClose = created && !persistent
            do {
                try open(creating: created, maximumBlockCount: maximumBlockCount, validationOrigin: validationOrigin)
                if let generation, !created { try checkGeneration(generation, blocks: maximumBlockCount) }
            } catch let failure as NSError where persistent && !created && Self.isInvalidCache(failure) {
                close()
                try removeDatabaseFiles()
                created = try createDatabaseIfNeeded()
                try open(creating: created, maximumBlockCount: maximumBlockCount, validationOrigin: validationOrigin)
                if let generation, !created { try checkGeneration(generation, blocks: maximumBlockCount) }
            }
        } catch {
            close()
            if created { try? removeDatabaseFiles() }
            throw error
        }
    }

    deinit {
        close()
        if removeOnClose { try? removeDatabaseFiles() }
    }

    static func cacheURL(for archive: URL, filter: BeamDepthFilter, selectionKey: String? = nil) -> URL? {
        let files = FileManager.default
        guard let attributes = try? files.attributesOfItem(atPath: archive.path),
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let created = attributes[.creationDate] as? Date,
              let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        // The directory identity survives renaming. A copied scan is indexed independently.
        let folder = caches.appendingPathComponent(BeamStorageMaintenance.Cache.coverage.rawValue, isDirectory: true)
        let name = "\(device)-\(inode)-\(created.timeIntervalSince1970.bitPattern)-\(filter.minimum.bitPattern)-\(filter.maximum.bitPattern)-\(filter.confidence)"
        return folder.appendingPathComponent(name + (selectionKey.map { "-" + $0 } ?? "")).appendingPathExtension("sqlite")
    }

    /// Stream a complete committed map to the bounded saved-scan preview.
    static func visitPublishedBlocks(at url: URL, matching blockCount: Int, while shouldContinue: () -> Bool,
                                     _ visit: ([BeamMetalPoint]) -> Void) throws -> Bool {
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil)
        defer { if let database { sqlite3_close(database) } }
        guard opened == SQLITE_OK, let database else { return false }
        guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK else { return false }

        func number(_ sql: String) -> Int? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int64(statement, 0))
        }

        guard number("PRAGMA application_id") == applicationID, number("PRAGMA user_version") == schemaVersion,
              number("SELECT block_count FROM progress WHERE id = 1") == blockCount,
              let expected = number("SELECT points FROM progress WHERE id = 1"), expected >= 0 else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT points FROM blocks ORDER BY x, y, z", -1,
                                 &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        let stride = MemoryLayout<BeamMetalPoint>.stride
        var read = 0
        while shouldContinue() {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return read == expected }
            guard status == SQLITE_ROW, let pointer = sqlite3_column_blob(statement, 0) else { return false }
            let length = Int(sqlite3_column_bytes(statement, 0))
            guard length > 0, length.isMultiple(of: stride), length / stride <= pointsPerBlock,
                  length / stride <= expected - read else { return false }
            let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
            visit((0..<(length / stride)).map { bytes.loadUnaligned(fromByteOffset: $0 * stride, as: BeamMetalPoint.self) })
            read += length / stride
        }
        throw CancellationError()
    }

    func update(_ samples: [BeamMetalPoint], around origin: SIMD3<Float>) throws -> Snapshot {
        try update(observations: samples.map { BeamPointObservation(point: $0) }, around: origin)
    }

    func update(observations samples: [BeamPointObservation], around origin: SIMD3<Float>) throws -> Snapshot {
        try stage(samples)
        try publish(throughBlockCount: nil)
        return try snapshot(around: origin)
    }

    /// Stream each frame into SQLite's uncommitted transaction. The reader still sees the published view.
    fileprivate func stage(_ samples: [BeamPointObservation],
                           visibility: BeamSurfaceVisibility.LiveView? = nil) throws {
        let canReuseWorkingBlocks = staged == nil && workingCenter != nil
        if staged == nil { try execute("BEGIN IMMEDIATE") }
        var next = staged ?? committed
        do {
            var observations: [SIMD3<Int32>: [BeamPointObservation]] = [:]
            var nearSamples: [SIMD3<Int32>: SIMD3<Float>] = [:]
            for sample in samples {
                let position = Self.position(sample.point)
                guard let key = Self.blockID(position), sample.evidence.w.isFinite else { continue }
                if sample.requiresConfirmation {
                    // Require near-camera observations to stay put across two admitted frames.
                    // Hands and motion near the lens otherwise leave permanent samples on first sight.
                    guard let cell = Self.cellID(position) else { continue }
                    if nearSamples.count < Self.maximumNearSamples, nearSamples[cell] == nil {
                        nearSamples[cell] = position
                    }
                    let tolerance = Self.cellSize / 2
                    guard let previous = next.nearSamples[cell],
                          simd_distance_squared(position, previous) <= tolerance * tolerance else { continue }
                }
                observations[key, default: []].append(sample)
            }
            if let visibility, !next.visibility.isEmpty {
                for id in try visibleBlocks(from: visibility) where observations[id] == nil {
                    observations[id] = []
                }
            }
            for (id, samples) in observations {
                let cached = canReuseWorkingBlocks ? workingBlocks[id]?.points : nil
                var points = try cached ?? load(id).points
                var evidence = try loadEvidence(id, pointCount: points.count)
                let previousCount = points.count
                let visibilityChanged = visibility.map {
                    Self.recheck(points: &points, evidence: &evidence, from: $0, prior: next.visibility)
                } ?? false
                let observationsChanged = !samples.isEmpty &&
                    Self.apply(samples, in: id, to: &points, evidence: &evidence, cells: &cellLookup)
                guard visibilityChanged || observationsChanged else { continue }
                let (revision, revisionOverflow) = next.revision.addingReportingOverflow(1)
                let (pointCount, pointOverflow) = next.points.addingReportingOverflow(points.count - previousCount)
                guard !revisionOverflow, !pointOverflow else { throw error(SQLITE_CORRUPT) }
                if points.isEmpty {
                    try removeBlock(id)
                } else {
                    try write(points, evidence: evidence, id: id, revision: revision)
                }
                next.revision = revision
                next.points = pointCount
            }
            next.nearSamples = nearSamples
            if let visibility {
                next.visibility.append(visibility)
                if next.visibility.count > 12 { next.visibility.removeFirst() }
            }
            staged = next
        } catch {
            discardStaged()
            throw error
        }
    }

    fileprivate func publish(throughBlockCount count: Int?) throws {
        if let count {
            guard count > 0 else {
                discardStaged()
                throw error(SQLITE_MISUSE)
            }
            if count <= committed.blocks {
                discardStaged()
                return
            }
            guard count - committed.blocks == 1 else {
                discardStaged()
                throw error(SQLITE_MISUSE)
            }
        } else if isPersistent {
            discardStaged()
            throw error(SQLITE_MISUSE)
        }
        guard count != nil || staged != nil else { return }
        if staged == nil { try execute("BEGIN IMMEDIATE") }
        var next = staged ?? committed
        next.blocks = count ?? committed.blocks
        do {
            if isPersistent { try execute("DELETE FROM generation") }
            try writeProgress(next)
            try execute("COMMIT")
        } catch {
            discardStaged()
            throw error
        }
        staged = nil
        if next.revision != committed.revision { workingCenter = nil }
        workingSnapshot.publishedBlocks = next.blocks
        committed = next
    }

    private func discardStaged() {
        try? execute("ROLLBACK")
        staged = nil
    }

    /// Recenter the read window without changing the archived observations or near-sample evidence.
    func snapshot(around origin: SIMD3<Float>) throws -> Snapshot {
        guard let center = Self.blockID(origin) else { return Snapshot(archivedPointCount: committed.points, publishedBlocks: committed.blocks) }
        if workingCenter == center { return workingSnapshot }
        let blocks = try readWorkingSet(center)
        let loadedPointCount = blocks.reduce(0) { $0 + $1.points.count }
        let coverageWindow = loadedPointCount < committed.points
            ? try readCoverageWindow(center, excluding: Set(blocks.map(\.id))) : nil
        workingBlocks = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        workingSnapshot = Snapshot(blocks: blocks, archivedPointCount: committed.points, publishedBlocks: committed.blocks, coverageWindow: coverageWindow)
        workingCenter = center
        return workingSnapshot
    }

    // Each slot holds the indices of the samples observed from either side of a voxel.
    // A block holds at most 32³ points, so the last index fits in Int16.
    private struct Cell {
        var first: Int16 = -1
        var second: Int16 = -1
    }

    private static func slot(for position: SIMD3<Float>, in block: SIMD3<Int32>) -> Int? {
        guard let cell = cellID(position),
              SIMD3(cell.x >> blockBits, cell.y >> blockBits, cell.z >> blockBits) == block else { return nil }
        let mask = Int32(cellsPerAxis - 1)
        let localX = Int(cell.x & mask), localY = Int(cell.y & mask), localZ = Int(cell.z & mask)
        return localX | (localY << blockBits) | (localZ << (2 * blockBits))
    }

    private static func apply(_ samples: [BeamPointObservation], in block: SIMD3<Int32>,
                              to points: inout [BeamMetalPoint], evidence: inout [SIMD4<Float>],
                              cells: inout [Cell]) -> Bool {
        cells.withUnsafeMutableBufferPointer { $0.update(repeating: Cell()) }
        for (index, point) in points.enumerated() {
            guard let slot = slot(for: position(point), in: block) else { continue }
            if cells[slot].first < 0 {
                cells[slot].first = Int16(index)
            } else {
                cells[slot].second = Int16(index)
            }
        }

        var changed = false
        for sample in samples {
            let point = position(sample.point)
            guard let slot = slot(for: point, in: block) else { continue }
            let first = Int(cells[slot].first)
            let second = Int(cells[slot].second)
            if first < 0 {
                guard points.count < pointsPerBlock else { continue }
                cells[slot].first = Int16(points.count)
                points.append(sample.point)
                evidence.append(sample.evidence)
                changed = true
                continue
            }
            guard sample.evidence.w > 0 else { continue }
            let firstDot = viewDot(sample.evidence, evidence[first])
            let index: Int
            if second >= 0 {
                let secondDot = viewDot(sample.evidence, evidence[second])
                if max(firstDot, secondDot) < 0 { continue }
                index = secondDot > firstDot ? second : first
            } else if firstDot < -0.35 {
                // Keep a separate sample when a thin surface is measured from opposite sides.
                // Preserve the existing visibility if the measurements coincide within sensor noise.
                guard points.count < pointsPerBlock,
                      simd_distance_squared(point, position(points[first])) >= 0.003 * 0.003 else { continue }
                cells[slot].second = Int16(points.count)
                points.append(sample.point)
                evidence.append(sample.evidence)
                changed = true
                continue
            } else {
                guard firstDot >= 0 else { continue }
                index = first
            }
            // Choose an actual measured sample. Limit motion inside the cell so unrelated nearby
            // surfaces cannot move the representative, even when their confidence is higher.
            let maximumShift = cellSize / 2
            guard sample.evidence.w > abs(evidence[index].w),
                  simd_distance_squared(point, position(points[index])) <= maximumShift * maximumShift else { continue }
            points[index] = sample.point
            let confirmed = evidence[index].w < 0
            evidence[index] = sample.evidence
            if confirmed { evidence[index].w.negate() }
            changed = true
        }
        return changed
    }

    private static func viewDot(_ lhs: SIMD4<Float>, _ rhs: SIMD4<Float>) -> Float {
        if rhs.w == 0 { return 1 }
        return simd_dot(SIMD3(lhs.x, lhs.y, lhs.z), SIMD3(rhs.x, rhs.y, rhs.z))
    }

    private static func position(_ point: BeamMetalPoint) -> SIMD3<Float> {
        SIMD3(point.position.x, point.position.y, point.position.z)
    }

    private static func recheck(points: inout [BeamMetalPoint], evidence: inout [SIMD4<Float>],
                                from current: BeamSurfaceVisibility.LiveView,
                                prior: [BeamSurfaceVisibility.LiveView]) -> Bool {
        guard !prior.isEmpty else { return false }

        func isIndependent(_ a: SIMD3<Float>, _ b: SIMD3<Float>, at point: SIMD3<Float>) -> Bool {
            guard simd_distance_squared(a, b) >= 0.10 * 0.10 else { return false }
            let da = simd_normalize(a - point), db = simd_normalize(b - point)
            return simd_dot(da, db) <= 0.9986
        }

        var removed = 0
        var confirmed = false
        for i in points.indices {
            let point = position(points[i])
            var keep = true
            // A negative rank records that already published geometry has two independent supports.
            // Legacy zero ranks carry no measured visibility evidence.
            if evidence[i].w > 0 {
                switch current.reading(at: point) {
                case .unknown: break
                case .supportsSurface:
                    if prior.contains(where: { isIndependent($0.origin, current.origin, at: point)
                        && $0.reading(at: point) == .supportsSurface }) {
                        evidence[i].w.negate()
                        confirmed = true
                    }
                case .freeSpace:
                    var second: SIMD3<Float>?
                    var threeClearViews = false
                    var supported = false
                    for view in prior.reversed() {
                        switch view.reading(at: point) {
                        case .supportsSurface: supported = true
                        case .freeSpace:
                            if !threeClearViews, isIndependent(view.origin, current.origin, at: point) {
                                if let second {
                                    threeClearViews = isIndependent(view.origin, second, at: point)
                                } else {
                                    second = view.origin
                                }
                            }
                        case .unknown: break
                        }
                        if supported { break }
                    }
                    keep = supported || !threeClearViews
                }
            }
            if !keep {
                removed += 1
            } else if removed > 0 {
                points[i - removed] = points[i]
                evidence[i - removed] = evidence[i]
            }
        }
        if removed > 0 {
            points.removeLast(removed)
            evidence.removeLast(removed)
        }
        return removed > 0 || confirmed
    }

    private func visibleBlocks(from view: BeamSurfaceVisibility.LiveView) throws -> [SIMD3<Int32>] {
        guard let center = Self.blockID(view.origin) else { return [] }
        // Bounds cover the four-meter optical depth range without retaining map points in memory.
        // Limit inspected points per accepted view to the same budget as the render working set.
        let sql = """
            SELECT x, y, z, length(points)
            FROM blocks
            WHERE x BETWEEN ?1 - ?4 AND ?1 + ?4
              AND y BETWEEN ?2 - ?4 AND ?2 + ?4
              AND z BETWEEN ?3 - ?4 AND ?3 + ?4
            ORDER BY (x - ?1)*(x - ?1) + (y - ?2)*(y - ?2) + (z - ?3)*(z - ?3), x, y, z
            """
        return try statement(sql) { cursor in
            bind(center, to: cursor)
            sqlite3_bind_int(cursor, 4, 10)
            var blocks: [SIMD3<Int32>] = []
            var remaining = maximumWorkingPoints
            while blocks.count < maximumWorkingBlocks && remaining > 0 {
                let status = sqlite3_step(cursor)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw error(status) }
                let id = SIMD3(sqlite3_column_int(cursor, 0), sqlite3_column_int(cursor, 1), sqlite3_column_int(cursor, 2))
                let count = Int(sqlite3_column_int(cursor, 3)) / MemoryLayout<BeamMetalPoint>.stride
                guard count <= remaining, view.canSee(center: (SIMD3<Float>(id) + SIMD3(repeating: 0.5)) * Self.blockSize,
                                                      radius: Self.blockSize * 0.867) else { continue }
                blocks.append(id)
                remaining -= count
            }
            return blocks
        }
    }

    private func removeBlock(_ id: SIMD3<Int32>) throws {
        try statement("DELETE FROM blocks WHERE x = ?1 AND y = ?2 AND z = ?3") { cursor in
            bind(id, to: cursor)
            let status = sqlite3_step(cursor)
            guard status == SQLITE_DONE else { throw error(status) }
        }
    }

    private func readWorkingSet(_ center: SIMD3<Int32>) throws -> [Block] {
        let sql = """
            SELECT x, y, z, revision, length(points)
            FROM blocks
            WHERE x BETWEEN ?1 - ?4 AND ?1 + ?4
              AND y BETWEEN ?2 - ?4 AND ?2 + ?4
              AND z BETWEEN ?3 - ?4 AND ?3 + ?4
            ORDER BY (x - ?1)*(x - ?1) + (y - ?2)*(y - ?2) + (z - ?3)*(z - ?3), x, y, z
            LIMIT ?5
            """
        return try statement(sql, reading: true) { cursor in
            bind(center, to: cursor)
            sqlite3_bind_int(cursor, 4, Int32(workingRadius))
            sqlite3_bind_int(cursor, 5, Int32(maximumWorkingBlocks))
            var blocks: [Block] = []
            var remaining = maximumWorkingPoints
            while true {
                let status = sqlite3_step(cursor)
                if status == SQLITE_DONE { return blocks }
                guard status == SQLITE_ROW else { throw error(status) }
                let count = Int(sqlite3_column_int(cursor, 4)) / MemoryLayout<BeamMetalPoint>.stride
                guard count <= remaining else { continue }
                let id = SIMD3(sqlite3_column_int(cursor, 0), sqlite3_column_int(cursor, 1), sqlite3_column_int(cursor, 2))
                let revision = sqlite3_column_int64(cursor, 3)
                if let existing = workingBlocks[id], existing.revision == revision {
                    blocks.append(existing)
                } else {
                    blocks.append(try load(id, publishedRevision: revision))
                }
                remaining -= count
            }
        }
    }

    private func readCoverageWindow(_ center: SIMD3<Int32>, excluding loaded: Set<SIMD3<Int32>>) throws -> CoverageWindow {
        let radius = Self.coverageWindowRadius
        let side = Int(2 * radius + 1)
        let first = center &- SIMD3(repeating: radius)
        var words = [UInt32](repeating: 0, count: (side * side * side + 31) / 32)
        let sql = """
            SELECT x, y, z FROM blocks
            WHERE x BETWEEN ?1 - ?4 AND ?1 + ?4
              AND y BETWEEN ?2 - ?4 AND ?2 + ?4
              AND z BETWEEN ?3 - ?4 AND ?3 + ?4
            """
        try statement(sql, reading: true) { cursor in
            bind(center, to: cursor)
            sqlite3_bind_int(cursor, 4, radius)
            while true {
                let status = sqlite3_step(cursor)
                if status == SQLITE_DONE { return }
                guard status == SQLITE_ROW else { throw error(status) }
                let id = SIMD3(sqlite3_column_int(cursor, 0), sqlite3_column_int(cursor, 1), sqlite3_column_int(cursor, 2))
                guard !loaded.contains(id) else { continue }
                let relative = id &- first
                let index = (Int(relative.z) * side + Int(relative.y)) * side + Int(relative.x)
                words[index / 32] |= 1 << (index % 32)
            }
        }
        return CoverageWindow(originAndSide: SIMD4(first, Int32(side)), omittedBlocks: words)
    }

    private func load(_ id: SIMD3<Int32>, publishedRevision: Int64? = nil) throws -> Block {
        let columns = publishedRevision == nil ? "points" : "points, evidence"
        return try statement("SELECT \(columns) FROM blocks WHERE x = ?1 AND y = ?2 AND z = ?3",
                             reading: publishedRevision != nil) { cursor in
            bind(id, to: cursor)
            let status = sqlite3_step(cursor)
            if status == SQLITE_DONE, publishedRevision == nil { return Block(id: id, revision: 0, points: []) }
            guard status == SQLITE_ROW else { throw error(status) }
            let length = Int(sqlite3_column_bytes(cursor, 0))
            let stride = MemoryLayout<BeamMetalPoint>.stride
            guard let pointer = sqlite3_column_blob(cursor, 0), length > 0,
                  length % stride == 0, length / stride <= Self.pointsPerBlock else {
                throw error(SQLITE_CORRUPT)
            }
            let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
            let points = (0..<(length / stride)).map { bytes.loadUnaligned(fromByteOffset: $0 * stride, as: BeamMetalPoint.self) }
            var support: [UInt32] = []
            if publishedRevision != nil {
                let step = MemoryLayout<SIMD4<Float>>.stride
                let size = Int(sqlite3_column_bytes(cursor, 1))
                guard size == points.count * step, let data = sqlite3_column_blob(cursor, 1) else { throw error(SQLITE_CORRUPT) }
                let ranks = UnsafeRawBufferPointer(start: data, count: size)
                for i in points.indices where ranks.loadUnaligned(fromByteOffset: i * step, as: SIMD4<Float>.self).w < 0 {
                    if support.isEmpty { support = [UInt32](repeating: 0, count: (points.count + 31) / 32) }
                    support[i >> 5] |= 1 << (i & 31)
                }
            }
            return Block(id: id, revision: publishedRevision ?? 0, points: points, directionalSupport: support)
        }
    }

    private func loadEvidence(_ id: SIMD3<Int32>, pointCount: Int) throws -> [SIMD4<Float>] {
        guard pointCount > 0 else { return [] }
        return try statement("SELECT evidence FROM blocks WHERE x = ?1 AND y = ?2 AND z = ?3") { cursor in
            bind(id, to: cursor)
            let status = sqlite3_step(cursor)
            guard status == SQLITE_ROW else { throw error(status) }
            let length = Int(sqlite3_column_bytes(cursor, 0))
            let stride = MemoryLayout<SIMD4<Float>>.stride
            guard let pointer = sqlite3_column_blob(cursor, 0), length == pointCount * stride else {
                throw error(SQLITE_CORRUPT)
            }
            let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
            return (0..<pointCount).map { bytes.loadUnaligned(fromByteOffset: $0 * stride, as: SIMD4<Float>.self) }
        }
    }

    private func write(_ points: [BeamMetalPoint], evidence: [SIMD4<Float>], id: SIMD3<Int32>,
                       revision: Int64) throws {
        let sql = """
            INSERT INTO blocks VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            ON CONFLICT (x, y, z) DO UPDATE SET revision = excluded.revision, points = excluded.points,
                evidence = excluded.evidence
            """
        try statement(sql) { cursor in
            bind(id, to: cursor)
            sqlite3_bind_int64(cursor, 4, revision)
            try bindBlob(points, column: 5, to: cursor)
            try bindBlob(evidence, column: 6, to: cursor)
            let status = sqlite3_step(cursor)
            guard status == SQLITE_DONE else { throw error(status) }
        }
    }

    private func bindBlob<Value>(_ values: [Value], column: Int32, to cursor: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let bound = values.withUnsafeBytes { bytes in
            sqlite3_bind_blob(cursor, column, bytes.baseAddress, Int32(bytes.count), transient)
        }
        guard bound == SQLITE_OK else { throw error(bound) }
    }

    private func bind(_ id: SIMD3<Int32>, to cursor: OpaquePointer) {
        sqlite3_bind_int(cursor, 1, id.x)
        sqlite3_bind_int(cursor, 2, id.y)
        sqlite3_bind_int(cursor, 3, id.z)
    }

    private func statement<Result>(_ sql: String, reading: Bool = false,
                                   _ body: (OpaquePointer) throws -> Result) throws -> Result {
        var cursor: OpaquePointer?
        let status = sqlite3_prepare_v2(reading ? reader : database, sql, -1, &cursor, nil)
        guard status == SQLITE_OK, let cursor else { throw error(status) }
        defer { sqlite3_finalize(cursor) }
        return try body(cursor)
    }

    private func execute(_ sql: String) throws {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw error(status) }
    }

    private func error(_ code: Int32) -> NSError {
        NSError(domain: "BeamSpatialPointMap", code: Int(code))
    }

    private static func isInvalidCache(_ error: NSError) -> Bool {
        guard error.domain == "BeamSpatialPointMap" else { return false }
        let code = Int32(error.code) & 0xff
        return code == SQLITE_CORRUPT || code == SQLITE_NOTADB || code == SQLITE_SCHEMA || code == SQLITE_ERROR
    }

    private func createDatabaseIfNeeded() throws -> Bool {
        if isPersistent, let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw error(SQLITE_CANTOPEN) }
            return false
        }
        try Data().write(to: url, options: .withoutOverwriting)
        return true
    }

    private func lockPersistentCache() throws -> FileHandle {
        let lockURL = url.appendingPathExtension("lock")
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            try? lock.close()
            if failure == EWOULDBLOCK { throw error(SQLITE_BUSY) }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        return lock
    }

    private func open(creating: Bool, maximumBlockCount: Int?, validationOrigin: SIMD3<Float>?) throws {
        let status = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
        guard status == SQLITE_OK else { throw error(status) }
        if creating {
            try execute("""
                PRAGMA application_id = \(Self.applicationID);
                PRAGMA user_version = \(Self.schemaVersion);
                CREATE TABLE blocks (x INTEGER, y INTEGER, z INTEGER, revision INTEGER, points BLOB, evidence BLOB,
                    PRIMARY KEY (x, y, z)) WITHOUT ROWID;
                CREATE TABLE progress (id INTEGER PRIMARY KEY CHECK (id = 1), block_count INTEGER NOT NULL,
                    revision INTEGER NOT NULL, points INTEGER NOT NULL, near_samples BLOB NOT NULL);
                INSERT INTO progress VALUES (1, 0, 0, 0, X'');
                """)
        } else {
            guard try pragmaInt("application_id") == Self.applicationID,
                  (1...Self.schemaVersion).contains(try pragmaInt("user_version")) else { throw error(SQLITE_SCHEMA) }
            try statement("SELECT x, y, z, revision, points, evidence FROM blocks LIMIT 0") { _ in }
            try execute("PRAGMA user_version = \(Self.schemaVersion)")
        }

        try execute("CREATE TABLE IF NOT EXISTS generation (id INTEGER PRIMARY KEY CHECK (id = 1), identity BLOB NOT NULL)")
        let restored = try readProgress()
        guard maximumBlockCount.map({ restored.blocks <= $0 }) ?? true else { throw error(SQLITE_CORRUPT) }
        try statement("PRAGMA journal_mode = WAL") { cursor in
            let result = sqlite3_step(cursor)
            guard result == SQLITE_ROW else { throw error(result) }
            guard let mode = sqlite3_column_text(cursor, 0), String(cString: mode) == "wal" else {
                throw error(SQLITE_CANTOPEN)
            }
        }
        try execute("PRAGMA cache_size = -2048; PRAGMA synchronous = NORMAL;")
        // SQLite can require a writable descriptor to initialize a fresh WAL.
        let readerStatus = sqlite3_open_v2(url.path, &reader, SQLITE_OPEN_READWRITE, nil)
        guard readerStatus == SQLITE_OK else { throw error(readerStatus) }
        let readerConfig = sqlite3_exec(reader, "PRAGMA query_only = ON; PRAGMA cache_size = -2048", nil, nil, nil)
        guard readerConfig == SQLITE_OK else { throw error(readerConfig) }
        workingCenter = nil
        workingBlocks.removeAll()
        workingSnapshot = .init()
        committed = restored
        if let validationOrigin { _ = try snapshot(around: validationOrigin) }
    }

    private func pragmaInt(_ name: String) throws -> Int {
        try statement("PRAGMA \(name)") { cursor in
            let status = sqlite3_step(cursor)
            guard status == SQLITE_ROW else { throw error(status) }
            return Int(sqlite3_column_int64(cursor, 0))
        }
    }

    private func readProgress() throws -> Progress {
        try statement("SELECT block_count, revision, points, near_samples FROM progress WHERE id = 1") { cursor in
            let status = sqlite3_step(cursor)
            if status == SQLITE_DONE { throw error(SQLITE_CORRUPT) }
            guard status == SQLITE_ROW else { throw error(status) }
            let blocks = sqlite3_column_int64(cursor, 0)
            let revision = sqlite3_column_int64(cursor, 1)
            let points = sqlite3_column_int64(cursor, 2)
            let length = Int(sqlite3_column_bytes(cursor, 3))
            let stride = MemoryLayout<NearSample>.stride
            guard blocks >= 0, revision >= 0, points >= 0, sqlite3_column_type(cursor, 3) == SQLITE_BLOB,
                  length % stride == 0, length / stride <= Self.maximumNearSamples else { throw error(SQLITE_CORRUPT) }
            let raw = sqlite3_column_blob(cursor, 3)
            guard length == 0 || raw != nil else { throw error(SQLITE_NOMEM) }
            let bytes = UnsafeRawBufferPointer(start: raw, count: length)
            var nearSamples: [SIMD3<Int32>: SIMD3<Float>] = [:]
            for offset in Swift.stride(from: 0, to: length, by: stride) {
                let sample = bytes.loadUnaligned(fromByteOffset: offset, as: NearSample.self)
                guard Self.cellID(sample.position) == sample.id, nearSamples[sample.id] == nil else {
                    throw error(SQLITE_CORRUPT)
                }
                nearSamples[sample.id] = sample.position
            }
            return Progress(blocks: Int(blocks), revision: revision, points: Int(points), nearSamples: nearSamples)
        }
    }

    /// Every new publication invalidates the previous identity in its own transaction.
    /// Only a completed, reread archive can authorize reuse across sessions.
    fileprivate func seal(_ key: String, blocks: Int) throws {
        guard staged == nil, blocks == committed.blocks, !key.isEmpty else { throw error(SQLITE_MISUSE) }
        try statement("INSERT OR REPLACE INTO generation VALUES (1, ?1)") { cursor in
            try bindBlob(Array(key.utf8), column: 1, to: cursor)
            let result = sqlite3_step(cursor)
            guard result == SQLITE_DONE else { throw error(result) }
        }
    }

    private func checkGeneration(_ key: String, blocks: Int?) throws {
        guard blocks == committed.blocks else { throw error(SQLITE_SCHEMA) }
        try statement("SELECT 1 FROM generation WHERE id = 1 AND identity = ?1") { cursor in
            try bindBlob(Array(key.utf8), column: 1, to: cursor)
            guard sqlite3_step(cursor) == SQLITE_ROW else { throw error(SQLITE_SCHEMA) }
        }
    }

    private func writeProgress(_ progress: Progress) throws {
        try statement("UPDATE progress SET block_count = ?1, revision = ?2, points = ?3, near_samples = ?4 WHERE id = 1") { cursor in
            sqlite3_bind_int64(cursor, 1, Int64(progress.blocks))
            sqlite3_bind_int64(cursor, 2, progress.revision)
            sqlite3_bind_int64(cursor, 3, Int64(progress.points))
            if progress.nearSamples.isEmpty {
                let result = sqlite3_bind_zeroblob(cursor, 4, 0)
                guard result == SQLITE_OK else { throw error(result) }
            } else {
                try bindBlob(progress.nearSamples.map { NearSample(id: $0.key, position: $0.value) }, column: 4, to: cursor)
            }
            let status = sqlite3_step(cursor)
            guard status == SQLITE_DONE else { throw error(status) }
        }
    }

    private func close() {
        if let reader { sqlite3_close(reader) }
        if let database { sqlite3_close(database) }
        reader = nil
        database = nil
    }

    private func removeDatabaseFiles() throws {
        for suffix in ["-wal", "-shm", "-journal", ""] {
            do {
                let path = url.path + suffix
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw self.error(SQLITE_CANTOPEN) }
                try FileManager.default.removeItem(atPath: path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            }
        }
    }

    private static func cellID(_ position: SIMD3<Float>) -> SIMD3<Int32>? {
        let cells = (position * (1 / cellSize)).rounded(.down)
        guard let x = Int32(exactly: cells.x), let y = Int32(exactly: cells.y),
              let z = Int32(exactly: cells.z) else { return nil }
        return SIMD3(x, y, z)
    }

    static func blockID(_ position: SIMD3<Float>) -> SIMD3<Int32>? {
        let cells = (position * (1 / cellSize)).rounded(.down)
        let coordinates = (cells / Float(cellsPerAxis)).rounded(.down)
        guard let x = Int32(exactly: coordinates.x), let y = Int32(exactly: coordinates.y),
              let z = Int32(exactly: coordinates.z) else { return nil }
        return SIMD3(x, y, z)
    }
}

/// The map and its snapshots belong to the recording queue. Stop may be called from the UI.
final class BeamLivePointMap {
    private let lifecycleLock = NSLock()
    private var stopped = false

    var isActive: Bool { lifecycleLock.withLock { !stopped } }

    func stop() {
        lifecycleLock.withLock { stopped = true }
    }

    private var cacheURL: URL?
    private var resolveCacheURL: (() -> URL?)?
    private var storage: BeamSpatialPointMap?
    private var lastStagedOrigin: SIMD3<Float>?
    private var lastVisibility: BeamSurfaceVisibility.LiveView?
    private var lastVisibilityTime: TimeInterval?
    private var viewerOrigin: SIMD3<Float>?
    private(set) var workingSnapshot = BeamSpatialPointMap.Snapshot()
    private(set) var error: Error?

    var committedBlockCount: Int { storage?.committedBlockCount ?? 0 }

    init(cacheURL: URL? = nil, resolveCacheURL: (() -> URL?)? = nil) {
        self.cacheURL = cacheURL
        self.resolveCacheURL = cacheURL == nil ? resolveCacheURL : nil
    }

    /// Only a map built by this reader can supply the saved-scan overview.
    /// Its ephemeral database lives until the read transaction completes.
    func visitRebuiltBlocks(matching count: Int, while shouldContinue: () -> Bool,
                            _ visit: ([BeamMetalPoint]) -> Void) throws {
        guard let storage, cacheURL == nil, storage.committedBlockCount == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let loaded = try withExtendedLifetime(storage) {
            try BeamSpatialPointMap.visitPublishedBlocks(at: storage.url, matching: count, while: shouldContinue, visit)
        }
        guard loaded else { throw CocoaError(.fileReadCorruptFile) }
    }

    func seal(_ key: String, blocks: Int) throws {
        guard isActive, let storage, error == nil else { throw CancellationError() }
        if cacheURL != nil { try storage.seal(key, blocks: blocks) }
    }

    var walBytes: Int? {
        guard let storage else { return nil }
        return try? URL(fileURLWithPath: storage.url.path + "-wal").resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    func restartInTemporaryStorage() {
        storage = nil
        cacheURL = nil
        resolveCacheURL = nil
        lastVisibilityTime = nil
        lastVisibility = nil
        viewerOrigin = nil
        lastStagedOrigin = nil
        workingSnapshot = .init()
        error = nil
    }

    func prepare(around origin: SIMD3<Float>, maximumBlockCount: Int? = nil, matching key: String? = nil) {
        guard isActive, error == nil else { return }
        do {
            if key != nil || committedBlockCount > (maximumBlockCount ?? Int.max) { storage = nil }
            let map = try openStorage(maximumBlockCount: maximumBlockCount, validationOrigin: origin, generation: key)
            viewerOrigin = origin
            workingSnapshot = try map.snapshot(around: origin)
        } catch {
            fail(error)
        }
    }

    func measureVisibility(_ geometry: BeamLiDARGeometry, depth: BeamDepthPixels, filter: BeamDepthFilter,
                           at timestamp: TimeInterval) -> BeamSurfaceVisibility.LiveView? {
        guard lastVisibilityTime.map({ timestamp - $0 >= 0.20 }) ?? true,
              BeamSurfaceVisibility.LiveView.isDistinct(geometry, from: lastVisibility),
              let view = BeamSurfaceVisibility.LiveView(geometry, depth: depth, filter: filter) else { return nil }
        lastVisibility = view
        lastVisibilityTime = timestamp
        return view
    }

    func stage(observations: [BeamPointObservation], around origin: SIMD3<Float>,
               visibility: BeamSurfaceVisibility.LiveView? = nil) {
        guard isActive, error == nil else { return }
        do {
            try openStorage().stage(observations, visibility: visibility)
            lastStagedOrigin = origin
        } catch {
            fail(error)
        }
    }

    func publish(throughBlockCount: Int? = nil, refreshing: Bool = true) {
        guard isActive, error == nil, storage != nil || throughBlockCount != nil else { return }
        do {
            let map = try openStorage()
            try map.publish(throughBlockCount: throughBlockCount)
            if refreshing, let origin = viewerOrigin ?? lastStagedOrigin {
                workingSnapshot = try map.snapshot(around: origin)
            }
            lastStagedOrigin = nil
        } catch {
            fail(error)
        }
    }

    func refresh(around origin: SIMD3<Float>) {
        guard isActive else { return }
        viewerOrigin = origin
        guard error == nil, let storage else { return }
        do {
            workingSnapshot = try storage.snapshot(around: origin)
        } catch {
            fail(error)
        }
    }

    private func openStorage(maximumBlockCount: Int? = nil, validationOrigin: SIMD3<Float>? = nil, generation: String? = nil) throws -> BeamSpatialPointMap {
        if let storage { return storage }
        if let resolve = resolveCacheURL {
            cacheURL = resolve()
            resolveCacheURL = nil
        }
        let url = cacheURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("BeamLiveMap-\(UUID().uuidString).sqlite")
        let map = try BeamSpatialPointMap(url: url, persistent: cacheURL != nil, maximumBlockCount: maximumBlockCount,
                                         validationOrigin: validationOrigin, generation: generation)
        storage = map
        return map
    }

    private func fail(_ error: Error) {
        self.error = error
        storage = nil
        lastStagedOrigin = nil
        workingSnapshot = BeamSpatialPointMap.Snapshot()
    }
}
