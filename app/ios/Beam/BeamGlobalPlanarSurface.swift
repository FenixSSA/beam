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

import Foundation
import SQLite3
import simd

/// The scratch database contains a single metric lattice for each directed plane.
final class BeamGlobalPlanarSurface {
    static let pitch: Float = 0.04
    private static let agreement: Float = 0.004
    private static let cosine: Float = 0.999

    struct Plane {
        let id: Int64
        let normal: SIMD3<Float>
        let distance: Float

        private var u: SIMD3<Float> {
            let axis: SIMD3<Float> = abs(normal.y) < 0.8 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
            return simd_normalize(simd_cross(axis, normal))
        }

        func project(_ position: SIMD3<Float>) -> SIMD2<Float> {
            let u = self.u
            return SIMD2(simd_dot(position, u), simd_dot(position, simd_cross(normal, u))) / pitch
        }

        func position(_ point: SIMD2<Float>) -> SIMD3<Float> {
            let u = self.u
            return normal * distance + pitch * (u * point.x + simd_cross(normal, u) * point.y)
        }
    }

    struct Tile: Hashable {
        let x: Int
        let y: Int

        var corners: [SIMD2<Float>] {
            let a = SIMD2(Float(x), Float(y))
            return [a, a + SIMD2(1, 0), a + SIMD2(1, 1), a + SIMD2(0, 1)]
        }
    }

    struct Patch {
        let plane: Plane
        let tiles: Set<Tile>
    }

    struct TextureRank {
        let original: Float
        let detail: Float
    }

    let preferSharpTextures: Bool
    private let database: OpaquePointer
    private var insertTile: OpaquePointer?
    private var queryPlane: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private var lastPlane: Plane?
    private var sharedWalls: [Int: Plane] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(url: URL, preferSharpTextures: Bool = false) throws {
        self.preferSharpTextures = preferSharpTextures
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let handle else {
            let failure = Self.error(result, handle)
            sqlite3_close(handle)
            throw failure
        }
        database = handle
        do {
            try execute("""
                PRAGMA cache_size = -2048;
                PRAGMA synchronous = OFF;
                PRAGMA temp_store = FILE;
                CREATE TABLE planes (id INTEGER PRIMARY KEY, nx REAL, ny REAL, nz REAL, d REAL);
                CREATE INDEX plane_distance ON planes (d);
                CREATE TABLE tiles (
                    plane INTEGER, x INTEGER, y INTEGER, frame INTEGER, quality REAL, first_frame INTEGER, last_frame INTEGER,
                    PRIMARY KEY (plane, x, y)
                ) WITHOUT ROWID;
                CREATE INDEX texture_frame ON tiles (frame);
                CREATE TABLE multiview_planes (plane INTEGER PRIMARY KEY);
                CREATE VIEW mesh_tiles AS
                    SELECT * FROM tiles WHERE plane IN (SELECT plane FROM multiview_planes);
                CREATE TABLE seams (plane INTEGER, x REAL, y REAL, id INTEGER, PRIMARY KEY (plane,x,y)) WITHOUT ROWID;
                CREATE INDEX seams_horizontal ON seams (plane,y,x);
                CREATE TABLE fragments (id INTEGER PRIMARY KEY, frame INTEGER, plane INTEGER, data BLOB);
                CREATE INDEX fragments_frame ON fragments (frame);
                CREATE TABLE texture_geometry (frame INTEGER PRIMARY KEY, metadata BLOB);
                CREATE TABLE patches (
                    frame INTEGER, origin INTEGER, plane INTEGER, PRIMARY KEY (frame, origin)
                ) WITHOUT ROWID;
                """)
            if preferSharpTextures {
                // This experimental map must never change the coverage, source
                // camera for visibility tests, vertex order, or tessellation.
                try execute("""
                    CREATE TABLE texture_sources (
                        plane INTEGER, x INTEGER, y INTEGER, frame INTEGER, quality REAL,
                        PRIMARY KEY (plane, x, y)
                    ) WITHOUT ROWID;
                    CREATE INDEX preferred_frame ON texture_sources (frame);
                    """)
            }
            insertTile = try prepare("""
                INSERT INTO tiles VALUES (?, ?, ?, ?, ?, ?4, ?4)
                ON CONFLICT(plane, x, y) DO UPDATE SET last_frame=excluded.frame,
                    frame=CASE WHEN excluded.quality > tiles.quality THEN excluded.frame ELSE tiles.frame END,
                    quality=MAX(tiles.quality, excluded.quality)
                WHERE tiles.last_frame <> excluded.frame OR excluded.quality > tiles.quality
                """)
            queryPlane = try prepare("""
                SELECT id, nx, ny, nz, d FROM planes WHERE d BETWEEN ? AND ?
                AND nx * ? + ny * ? + nz * ? >= 0.999
                """)
        } catch {
            sqlite3_finalize(insertTile)
            sqlite3_finalize(queryPlane)
            sqlite3_close(handle)
            throw error
        }
    }

    deinit {
        for cursor in statements.values { sqlite3_finalize(cursor) }
        sqlite3_finalize(insertTile)
        sqlite3_finalize(queryPlane)
        sqlite3_close(database)
    }

    func collectFrame(_ body: () throws -> Void) throws {
        try execute("BEGIN")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// A source patch proposes nearby tiles, including at former patch seams.
    /// The texture scorer requires measured coplanar depth throughout each proposal.
    func observe(frame: Int, origin: Int, corners: [SIMD3<Float>], normal: SIMD3<Float>,
                 quality: ([SIMD3<Float>], SIMD3<Float>) -> TextureRank?) throws {
        guard corners.count == 4, normal.x.isFinite, normal.y.isFinite, normal.z.isFinite,
              corners.allSatisfy({ simd_length($0) < 100_000 }) else { return }
        let plane = try matchedPlane(corners: corners, normal: normal)
        let footprint = corners.map(plane.project)
        let bounds = Self.tileBounds(footprint)
        let width = bounds.maxX - bounds.minX
        let height = bounds.maxY - bounds.minY
        // Outlier intrinsics can give a patch an implausibly large world footprint.
        // Keep those measurements on the detailed path and bound each tile query.
        guard width > 0, height > 0, width <= 24, height <= 24 else { return }
        for y in bounds.minY..<bounds.maxY {
            for x in bounds.minX..<bounds.maxX {
                let corners = Tile(x: x, y: y).corners
                guard Self.inside(SIMD2(Float(x) + 0.5, Float(y) + 0.5), polygon: footprint),
                      let score = quality(corners.map(plane.position), plane.normal) else { continue }
                try offer(plane: plane, tile: Tile(x: x, y: y), frame: frame, score: score)
            }
        }
        // A neighboring frame may have measured fully contained tiles that this frame
        // could see only in part. Keep the patch mapping even in that case.
        try statement("INSERT INTO patches VALUES (?, ?, ?)") { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try int(Int64(origin), at: 2, in: cursor)
            try int(plane.id, at: 3, in: cursor)
            try check(sqlite3_step(cursor), expected: SQLITE_DONE)
        }
    }

    private func registeredWall(_ wall: BeamMultiviewPlanes.Plane) throws -> Plane {
        if let existing = sharedWalls[wall.group] { return existing }
        let distance = simd_dot(wall.center, wall.normal)
        try statement("INSERT INTO planes (nx, ny, nz, d) VALUES (?, ?, ?, ?)") { row in
            for i in 0..<3 { try real(wall.normal[i], at: Int32(i + 1), in: row) }
            try real(distance, at: 4, in: row)
            try check(sqlite3_step(row), expected: SQLITE_DONE)
        }
        let plane = Plane(id: sqlite3_last_insert_rowid(database), normal: wall.normal, distance: distance)
        sharedWalls[wall.group] = plane
        try statement("INSERT INTO multiview_planes VALUES (?)") { row in
            try int(plane.id, at: 1, in: row)
            try check(sqlite3_step(row), expected: SQLITE_DONE)
        }
        return plane
    }

    struct Footprint {
        let plane: Plane
        var low: SIMD2<Float>
        var high: SIMD2<Float>
    }

    func footprint(for wall: BeamMultiviewPlanes.Plane, point: SIMD3<Float>) throws -> Footprint {
        let plane = try registeredWall(wall)
        let xy = plane.project(point)
        return Footprint(plane: plane, low: xy, high: xy)
    }

    func observe(_ footprint: Footprint, frame: Int,
                 quality: ([SIMD3<Float>], SIMD3<Float>) throws -> TextureRank?) throws {
        let plane = footprint.plane
        let bounds = Self.tileBounds([footprint.low, footprint.high])
        let width = bounds.maxX - bounds.minX, height = bounds.maxY - bounds.minY
        guard width > 0, height > 0, width <= 512, height <= 512 else { return }
        var scores = [Float](repeating: 0, count: width * height)
        var detail = preferSharpTextures ? scores : []
        for y in 0..<height {
            for x in 0..<width {
                let tile = Tile(x: bounds.minX + x, y: bounds.minY + y)
                if let score = try quality(tile.corners.map(plane.position), plane.normal) {
                    scores[y * width + x] = score.original
                    if preferSharpTextures { detail[y * width + x] = score.detail }
                }
            }
        }

        // Compare connected measured coverage, so local texture noise does not
        // make alternating tiles within the same wall switch camera frames.
        var component: [Int] = []
        for first in scores.indices where scores[first] > 0 {
            var sum = scores[first]
            scores[first] = 0
            component.removeAll(keepingCapacity: true)
            component.append(first)
            var head = 0
            while head < component.count {
                let index = component[head]
                head += 1
                let x = index % width
                func enqueue(_ next: Int) {
                    let score = scores[next]
                    guard score > 0 else { return }
                    scores[next] = 0
                    sum += score
                    component.append(next)
                }
                if x > 0 { enqueue(index - 1) }
                if x + 1 < width { enqueue(index + 1) }
                if index >= width { enqueue(index - width) }
                if index + width < scores.count { enqueue(index + width) }
            }
            // Every tile of a view uses the same rank. The quality average
            // favors sharp, front-facing views and the area discourages seams.
            let rank = sum * (sum / Float(component.count))
            var preferred = rank
            if preferSharpTextures {
                let total = component.reduce(Float.zero) { $0 + detail[$1] }
                preferred = total * (total / Float(component.count))
            }
            for index in component {
                let tile = Tile(x: bounds.minX + index % width, y: bounds.minY + index / width)
                let unavailable = preferSharpTextures && detail[index] == 0
                try offer(plane: plane, tile: tile, frame: frame,
                          score: TextureRank(original: rank, detail: unavailable ? 0 : preferred))
            }
        }
    }

    func tiles(in footprint: Footprint) throws -> Patch? {
        let bounds = Self.tileBounds([footprint.low, footprint.high])
        var tiles: Set<Tile> = []
        try statement("""
            SELECT x, y FROM tiles WHERE plane=? AND x>=? AND x<? AND y>=? AND y<?
            """) { row in
            try int(footprint.plane.id, at: 1, in: row)
            try int(Int64(bounds.minX - 1), at: 2, in: row)
            try int(Int64(bounds.maxX + 1), at: 3, in: row)
            try int(Int64(bounds.minY - 1), at: 4, in: row)
            try int(Int64(bounds.maxY + 1), at: 5, in: row)
            try rows(row) {
                tiles.insert(Tile(x: Int(sqlite3_column_int64(row, 0)), y: Int(sqlite3_column_int64(row, 1))))
            }
        }
        return tiles.isEmpty ? nil : Patch(plane: footprint.plane, tiles: tiles)
    }

    private func offer(plane: Plane, tile: Tile, frame: Int, score: TextureRank) throws {
        let cursor = insertTile!
        defer { sqlite3_reset(cursor) }
        try int(plane.id, at: 1, in: cursor)
        try int(Int64(tile.x), at: 2, in: cursor)
        try int(Int64(tile.y), at: 3, in: cursor)
        try int(Int64(frame), at: 4, in: cursor)
        try real(score.original, at: 5, in: cursor)
        try check(sqlite3_step(cursor), expected: SQLITE_DONE)
        if preferSharpTextures && score.detail > 0 {
            try statement("""
                INSERT INTO texture_sources VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(plane, x, y) DO UPDATE SET frame=excluded.frame, quality=excluded.quality
                WHERE excluded.quality > texture_sources.quality
                """) { row in
                try int(plane.id, at: 1, in: row)
                try int(Int64(tile.x), at: 2, in: row)
                try int(Int64(tile.y), at: 3, in: row)
                try int(Int64(frame), at: 4, in: row)
                try real(score.detail, at: 5, in: row)
                try check(sqlite3_step(row), expected: SQLITE_DONE)
            }
        }
    }

    func patches(frame: Int, footprint: (Int) -> [SIMD3<Float>]) throws -> [Int: Patch] {
        var result: [Int: Patch] = [:]
        try statement("""
            SELECT origin, p.id, p.nx, p.ny, p.nz, p.d FROM patches JOIN planes p ON p.id=patches.plane
            WHERE frame=? AND patches.plane IN (SELECT plane FROM multiview_planes)
            """) { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try rows(cursor) {
                let origin = Int(sqlite3_column_int64(cursor, 0))
                let plane = self.plane(cursor, start: 1)
                let corners = footprint(origin).map(plane.project)
                guard corners.count == 4 else { throw CocoaError(.fileReadCorruptFile) }
                let bounds = Self.tileBounds(corners)
                var tiles: Set<Tile> = []
                try statement("""
                    SELECT x, y FROM tiles WHERE plane=? AND x>=? AND x<? AND y>=? AND y<?
                    """) { tilesCursor in
                    try int(plane.id, at: 1, in: tilesCursor)
                    try int(Int64(bounds.minX - 1), at: 2, in: tilesCursor)
                    try int(Int64(bounds.maxX + 1), at: 3, in: tilesCursor)
                    try int(Int64(bounds.minY - 1), at: 4, in: tilesCursor)
                    try int(Int64(bounds.maxY + 1), at: 5, in: tilesCursor)
                    try rows(tilesCursor) {
                        tiles.insert(Tile(x: Int(sqlite3_column_int64(tilesCursor, 0)),
                                          y: Int(sqlite3_column_int64(tilesCursor, 1))))
                    }
                }
                if !tiles.isEmpty { result[origin] = Patch(plane: plane, tiles: tiles) }
            }
        }
        return result
    }

    struct FragmentVertex {
        let position: SIMD3<Float>
        let uv: SIMD2<Float>
        let point: SIMD2<Float>
        let seam: Int?
    }

    struct Fragment {
        let vertices: [FragmentVertex]
        /// Axis of the varying coordinate for each outgoing seam edge, or nil.
        let edges: [Int?]
        let normal: SIMD3<Float>
    }

    struct SeamVertex {
        let point: SIMD2<Float>
        let index: Int
    }

    func frameNeedsMaterial(_ frame: Int) throws -> Bool {
        var present = false
        try statement("""
            SELECT 1 WHERE EXISTS (SELECT 1 FROM mesh_tiles WHERE frame=?)
                            OR EXISTS (SELECT 1 FROM fragments WHERE frame=?)
            """) { cursor in
            for i: Int32 in 1...2 { try int(Int64(frame), at: i, in: cursor) }
            try rows(cursor) { present = true }
        }
        if preferSharpTextures && !present {
            try statement("SELECT 1 FROM texture_sources WHERE frame=? LIMIT 1") { row in
                try int(Int64(frame), at: 1, in: row)
                try rows(row) { present = true }
            }
        }
        return present
    }

    func rememberTextureGeometry(_ metadata: BeamScanStore.Metadata, frame: Int) throws {
        try statement("INSERT INTO texture_geometry VALUES (?, ?)") { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try bind(encoder.encode(metadata), at: 2, in: cursor)
            try check(sqlite3_step(cursor), expected: SQLITE_DONE)
        }
    }

    func forEachTexturedFrame(visit: (Int, BeamScanStore.Metadata) throws -> Void) throws {
        try statement("SELECT frame,metadata FROM texture_geometry ORDER BY frame") { cursor in
            try rows(cursor) {
                let frame = Int(sqlite3_column_int64(cursor, 0))
                try visit(frame, decoder.decode(BeamScanStore.Metadata.self, from: blob(cursor, at: 1)))
            }
        }
    }

    // This binary representation only lives in the export's disposable database.
    // Keep the measured floats exact and the seam ID as a full-width OBJ index.
    private static let fragmentHeaderWords = 3
    private static let fragmentVertexWords = 10

    func stage(_ fragment: Fragment, frame: Int, plane: Int64) throws {
        let normal = fragment.normal
        var words = [normal.x.bitPattern, normal.y.bitPattern, normal.z.bitPattern]
        words.reserveCapacity(Self.fragmentHeaderWords + fragment.vertices.count * Self.fragmentVertexWords)
        for (vertex, edge) in zip(fragment.vertices, fragment.edges) {
            let p = vertex.position, uv = vertex.uv, q = vertex.point
            let seam = UInt64(vertex.seam ?? 0)
            words.append(contentsOf: [p.x.bitPattern, p.y.bitPattern, p.z.bitPattern, uv.x.bitPattern, uv.y.bitPattern,
                                      q.x.bitPattern, q.y.bitPattern, UInt32(truncatingIfNeeded: seam),
                                      UInt32(seam >> 32), UInt32(edge ?? 2)])
        }
        try statement("INSERT INTO fragments(frame, plane, data) VALUES (?, ?, ?)") { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try int(plane, at: 2, in: cursor)
            try words.withUnsafeBytes { bytes in
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                try check(sqlite3_bind_blob(cursor, 3, bytes.baseAddress, Int32(bytes.count), transient))
            }
            try check(sqlite3_step(cursor), expected: SQLITE_DONE)
        }
    }

    private func readFragment(_ cursor: OpaquePointer, at column: Int32) throws -> Fragment {
        let size = Int(sqlite3_column_bytes(cursor, column))
        let wordSize = MemoryLayout<UInt32>.stride
        let count = size / wordSize
        let contents = count - Self.fragmentHeaderWords
        guard size.isMultiple(of: wordSize), contents >= Self.fragmentVertexWords * 3,
              contents.isMultiple(of: Self.fragmentVertexWords),
              let data = sqlite3_column_blob(cursor, column) else { throw CocoaError(.fileReadCorruptFile) }
        func word(_ index: Int) -> UInt32 {
            data.loadUnaligned(fromByteOffset: index * wordSize, as: UInt32.self)
        }
        func value(_ index: Int) -> Float { Float(bitPattern: word(index)) }
        let normal = SIMD3(value(0), value(1), value(2))
        var vertices: [FragmentVertex] = []
        var edges: [Int?] = []
        let vertexCount = contents / Self.fragmentVertexWords
        vertices.reserveCapacity(vertexCount)
        edges.reserveCapacity(vertexCount)
        for offset in stride(from: Self.fragmentHeaderWords, to: count, by: Self.fragmentVertexWords) {
            let seam = UInt64(word(offset + 7)) | (UInt64(word(offset + 8)) << 32)
            let edge = word(offset + 9)
            guard seam <= UInt64(Int.max), edge <= 2 else { throw CocoaError(.fileReadCorruptFile) }
            vertices.append(FragmentVertex(position: SIMD3(value(offset), value(offset + 1), value(offset + 2)),
                                           uv: SIMD2(value(offset + 3), value(offset + 4)),
                                           point: SIMD2(value(offset + 5), value(offset + 6)),
                                           seam: seam == 0 ? nil : Int(seam)))
            edges.append(edge == 2 ? nil : Int(edge))
        }
        return Fragment(vertices: vertices, edges: edges, normal: normal)
    }

    func fragments(frame: Int, visit: (Plane, Fragment) throws -> Void) throws {
        try statement("""
            SELECT p.id, p.nx, p.ny, p.nz, p.d, f.data
            FROM fragments f JOIN planes p ON p.id=f.plane WHERE f.frame=? ORDER BY f.id
            """) { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try rows(cursor) {
                try visit(plane(cursor), readFragment(cursor, at: 5))
            }
        }
    }

    private func bind(_ data: Data, at index: Int32, in cursor: OpaquePointer) throws {
        try data.withUnsafeBytes { bytes in
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try check(sqlite3_bind_blob(cursor, index, bytes.baseAddress, Int32(bytes.count), transient))
        }
    }

    private func blob(_ cursor: OpaquePointer, at index: Int32) throws -> Data {
        let count = Int(sqlite3_column_bytes(cursor, index))
        guard count > 0, let bytes = sqlite3_column_blob(cursor, index) else { throw CocoaError(.fileReadCorruptFile) }
        return Data(bytes: bytes, count: count)
    }

    /// Quantize the location along a seam to about five micrometers. This canonicalizes
    /// reversed-edge clipping and keeps distinct nearby cuts separate at capture scale.
    func canonicalSeam(_ point: SIMD2<Float>) -> SIMD2<Float> {
        (point * 8192).rounded(.toNearestOrAwayFromZero) / 8192
    }

    /// Returns the shared OBJ position index. Call append only for a new seam point.
    func registerSeam(_ point: SIMD2<Float>, on plane: Plane, append: (SIMD3<Float>) -> Int) throws -> Int {
        if point.x == point.x.rounded(), point.y == point.y.rounded() {
            var corner: Int?
            try statement("SELECT id FROM vertices WHERE plane=? AND x=? AND y=?") { cursor in
                try bindPoint(point, plane: plane.id, to: cursor)
                try rows(cursor) { corner = Int(sqlite3_column_int64(cursor, 0)) }
            }
            if let corner { return corner }
        }
        var existing: Int?
        try statement("SELECT id FROM seams WHERE plane=? AND x=? AND y=?") { cursor in
            try bindPoint(point, plane: plane.id, to: cursor)
            try rows(cursor) { existing = Int(sqlite3_column_int64(cursor, 0)) }
        }
        if let existing { return existing }
        let index = append(plane.position(point))
        try statement("INSERT INTO seams (plane,x,y,id) VALUES (?,?,?,?)") { cursor in
            try bindPoint(point, plane: plane.id, to: cursor)
            try int(Int64(index), at: 4, in: cursor)
            try check(sqlite3_step(cursor), expected: SQLITE_DONE)
        }
        return index
    }

    func seamVertices(from a: SIMD2<Float>, to b: SIMD2<Float>, varying: Int, plane: Int64,
                      visit: (SeamVertex) throws -> Void) throws {
        let start = a[varying], end = b[varying]
        guard start != end else { return }
        let fixed = varying == 0 ? "y" : "x"
        let variable = varying == 0 ? "x" : "y"
        let order = start < end ? "ASC" : "DESC"
        try statement("""
            SELECT x,y,id FROM seams WHERE plane=? AND \(fixed)=? AND \(variable)>? AND \(variable)<?
            ORDER BY \(variable) \(order)
            """) { cursor in
            try int(plane, at: 1, in: cursor)
            try real(a[1 - varying], at: 2, in: cursor)
            try real(min(start, end), at: 3, in: cursor)
            try real(max(start, end), at: 4, in: cursor)
            try rows(cursor) {
                let point = SIMD2(Float(sqlite3_column_double(cursor, 0)), Float(sqlite3_column_double(cursor, 1)))
                try visit(SeamVertex(point: point, index: Int(sqlite3_column_int64(cursor, 2))))
            }
        }
    }

    private func bindPoint(_ point: SIMD2<Float>, plane: Int64, to cursor: OpaquePointer) throws {
        try int(plane, at: 1, in: cursor)
        try real(point.x, at: 2, in: cursor)
        try real(point.y, at: 3, in: cursor)
    }

    /// Finalize mesh participation after all observations. Single-view planes keep the
    /// measured tessellation and its image UVs. All tiles still describe the contours.
    func forEachVertex(isCancelled: () -> Bool, visit: (SIMD3<Float>) throws -> Void) throws {
        if isCancelled() { throw CancellationError() }
        try execute("""
            DELETE FROM tiles WHERE first_frame=last_frame AND plane IN (SELECT plane FROM multiview_planes);
            INSERT OR IGNORE INTO multiview_planes
            SELECT plane FROM patches GROUP BY plane HAVING MIN(frame) <> MAX(frame);
            CREATE TABLE vertices (
                id INTEGER PRIMARY KEY, plane INTEGER, x INTEGER, y INTEGER, UNIQUE (plane, x, y)
            );
            INSERT INTO vertices (plane, x, y)
            SELECT plane, x, y FROM mesh_tiles
            UNION SELECT plane, x + 1, y FROM mesh_tiles
            UNION SELECT plane, x + 1, y + 1 FROM mesh_tiles
            UNION SELECT plane, x, y + 1 FROM mesh_tiles;
            """)
        if preferSharpTextures {
            try execute("""
                DELETE FROM texture_sources AS s WHERE NOT EXISTS
                    (SELECT 1 FROM mesh_tiles AS t WHERE t.plane=s.plane AND t.x=s.x AND t.y=s.y);
                """)
        }
        try statement("""
            SELECT p.id, p.nx, p.ny, p.nz, p.d, v.x, v.y
            FROM vertices v JOIN planes p ON p.id=v.plane ORDER BY v.id
            """) { cursor in
            try rows(cursor) {
                if isCancelled() { throw CancellationError() }
                let point = SIMD2(Float(sqlite3_column_int64(cursor, 5)), Float(sqlite3_column_int64(cursor, 6)))
                try visit(plane(cursor).position(point))
            }
        }
    }

    func texturedTiles(frame: Int, visit: (Plane, Tile, [Int], Int) throws -> Void) throws {
        let material = preferSharpTextures ? "COALESCE(s.frame, t.frame)" : "t.frame"
        let source = preferSharpTextures
            ? "LEFT JOIN texture_sources s ON s.plane=t.plane AND s.x=t.x AND s.y=t.y" : ""
        try statement("""
            SELECT p.id, p.nx, p.ny, p.nz, p.d, t.x, t.y, a.id, b.id, c.id, d.id, \(material)
            FROM mesh_tiles t JOIN planes p ON p.id=t.plane
            JOIN vertices a ON a.plane=t.plane AND a.x=t.x AND a.y=t.y
            JOIN vertices b ON b.plane=t.plane AND b.x=t.x+1 AND b.y=t.y
            JOIN vertices c ON c.plane=t.plane AND c.x=t.x+1 AND c.y=t.y+1
            JOIN vertices d ON d.plane=t.plane AND d.x=t.x AND d.y=t.y+1
            \(source)
            WHERE t.frame=? ORDER BY t.plane, t.x, t.y
            """) { cursor in
            try int(Int64(frame), at: 1, in: cursor)
            try rows(cursor) {
                let tile = Tile(x: Int(sqlite3_column_int64(cursor, 5)), y: Int(sqlite3_column_int64(cursor, 6)))
                let indices = (Int32(7)...Int32(10)).map { Int(sqlite3_column_int64(cursor, $0)) }
                try visit(plane(cursor), tile, indices, Int(sqlite3_column_int64(cursor, 11)))
            }
        }
    }

    private struct Edge {
        static let directions = [SIMD2<Int>(1, 0), SIMD2<Int>(0, 1), SIMD2<Int>(-1, 0), SIMD2<Int>(0, -1)]
        let x: Int
        let y: Int
        let direction: Int

        var start: SIMD2<Int> { SIMD2(x, y) }
        var end: SIMD2<Int> { start &+ Self.directions[direction] }

        func endpoints(on plane: Plane) -> (SIMD3<Float>, SIMD3<Float>) {
            (plane.position(SIMD2<Float>(start)), plane.position(SIMD2<Float>(end)))
        }
    }

    private struct Junction {
        let origin: SIMD3<Float>
        let direction: SIMD3<Float>

        init?(_ a: Plane, _ b: Plane) {
            let cross = simd_cross(a.normal, b.normal)
            let lengthSquared = simd_length_squared(cross)
            guard lengthSquared >= 0.25 else { return nil }
            origin = simd_cross(a.distance * b.normal - b.distance * a.normal, cross) / lengthSquared
            direction = cross / sqrt(lengthSquared)
        }

        func support(from endpoints: (SIMD3<Float>, SIMD3<Float>)) -> ClosedRange<Float>? {
            let a = endpoints.0 - origin, b = endpoints.1 - origin
            let u = simd_dot(a, direction), v = simd_dot(b, direction)
            guard abs(u - v) >= pitch * 0.6,
                  simd_length(a - u * direction) <= junctionTolerance,
                  simd_length(b - v * direction) <= junctionTolerance else { return nil }
            return min(u, v)...max(u, v)
        }
    }

    private static let junctionTolerance = pitch * 1.25

    private final class JSONOutput {
        let file: FileHandle
        var buffer = ""

        init(file: FileHandle) { self.file = file }

        func write(_ text: String) throws {
            buffer += text
            if buffer.utf8.count >= 64 * 1024 { try flush() }
        }

        func flush() throws {
            guard !buffer.isEmpty else { return }
            try file.write(contentsOf: Data(buffer.utf8))
            buffer.removeAll(keepingCapacity: true)
        }
    }

    /// Store closed rings separately from the mesh so inspection can show the measured
    /// boundary even across material changes. Opposite winding identifies holes.
    func writeBoundaries(to url: URL, isCancelled: () -> Bool) throws -> Bool {
        var hasTiles = false
        try statement("SELECT 1 FROM tiles LIMIT 1") { cursor in
            try rows(cursor) { hasTiles = true }
        }
        guard hasTiles else { return false }
        try execute("""
            CREATE TABLE edges (plane INTEGER, x INTEGER, y INTEGER, direction INTEGER, visited INTEGER DEFAULT 0,
                                PRIMARY KEY (plane, x, y, direction));
            CREATE INDEX pending_edges ON edges (plane, x, y, direction) WHERE visited=0;
            CREATE VIRTUAL TABLE edge_bounds USING rtree(id, x0, x1, y0, y1, z0, z1);
            CREATE TABLE junctions (a INTEGER, b INTEGER, t0 REAL, t1 REAL, PRIMARY KEY (a, b, t0, t1))
                WITHOUT ROWID;
            """)
        let exits = [(0, -1, 0, 0), (1, 0, 1, 0), (0, 1, 1, 1), (-1, 0, 0, 1)]
        for (direction, exit) in exits.enumerated() {
            if isCancelled() { throw CancellationError() }
            let (dx, dy, cornerX, cornerY) = exit
            try execute("""
                INSERT INTO edges (plane, x, y, direction)
                SELECT t.plane, t.x + (\(cornerX)), t.y + (\(cornerY)), \(direction)
                FROM tiles t LEFT JOIN tiles n ON n.plane=t.plane AND n.x=t.x+ (\(dx)) AND n.y=t.y+ (\(dy))
                WHERE n.plane IS NULL
                """)
        }

        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let output = JSONOutput(file: file)
        try output.write("{\"version\":1,\"planes\":[")
        var first = true
        try collectFrame {
            try statement("""
                SELECT id, nx, ny, nz, d FROM planes
                WHERE EXISTS (SELECT 1 FROM edges WHERE plane=planes.id) ORDER BY id
                """) { planeCursor in
                try rows(planeCursor) {
                    let plane = self.plane(planeCursor)
                    if !first { try output.write(",") }
                    first = false
                    try output.write("{\"id\":\(plane.id),\"normal\":\(Self.json(plane.normal)),\"distance\":\(plane.distance),\"contours\":[")
                    try writeContours(on: plane, to: output, isCancelled: isCancelled)
                    try output.write("]}")
                }
            }
        }
        try output.write("],\"junctions\":[")
        try collectFrame { try collectJunctions(isCancelled: isCancelled) }
        try writeJunctions(to: output, isCancelled: isCancelled)
        try output.write("]}\n")
        try output.flush()
        try file.close()
        return true
    }

    private func writeContours(on plane: Plane, to output: JSONOutput,
                               isCancelled: () -> Bool) throws {
        let firstEdge = try prepare("""
            SELECT rowid,x,y,direction FROM edges WHERE plane=? AND visited=0 ORDER BY x,y,direction LIMIT 1
            """)
        defer { sqlite3_finalize(firstEdge) }
        let nextEdge = try prepare("""
            SELECT rowid,x,y,direction FROM edges
            WHERE plane=? AND x=? AND y=? AND (visited=0 OR rowid=?)
            ORDER BY CASE ((direction - ?) & 3) WHEN 1 THEN 0 WHEN 0 THEN 1 WHEN 3 THEN 2 ELSE 3 END LIMIT 1
            """)
        defer { sqlite3_finalize(nextEdge) }
        let visitEdge = try prepare("UPDATE edges SET visited=1 WHERE rowid=?")
        defer { sqlite3_finalize(visitEdge) }
        let insertBounds = try prepare("INSERT INTO edge_bounds VALUES (?, ?, ?, ?, ?, ?, ?)")
        defer { sqlite3_finalize(insertBounds) }

        func step(_ cursor: OpaquePointer) throws -> (Int64, Edge)? {
            defer { sqlite3_reset(cursor) }
            let status = sqlite3_step(cursor)
            if status == SQLITE_DONE { return nil }
            try check(status, expected: SQLITE_ROW)
            return (sqlite3_column_int64(cursor, 0), edge(cursor, start: 1))
        }

        try int(plane.id, at: 1, in: firstEdge)
        try int(plane.id, at: 1, in: nextEdge)
        var first = true
        while let (id, startEdge) = try step(firstEdge) {
            if !first { try output.write(",") }
            first = false
            let start = startEdge.start
            try int(id, at: 4, in: nextEdge)
            try output.write("{\"vertices\":[\(Self.json(plane.position(SIMD2<Float>(start))))")
            var current = startEdge
            var currentID = id
            var signedArea: Int64 = 0
            while true {
                if isCancelled() { throw CancellationError() }
                let end = current.end
                // Relative coordinates prevent cancellation of large absolute areas.
                let a = current.start &- start, b = end &- start
                signedArea += Int64(a.x) * Int64(b.y) - Int64(b.x) * Int64(a.y)
                let (worldA, worldB) = current.endpoints(on: plane)
                try int(currentID, at: 1, in: insertBounds)
                try bindBounds(simd_min(worldA, worldB), simd_max(worldA, worldB), to: insertBounds, at: 2)
                try check(sqlite3_step(insertBounds), expected: SQLITE_DONE)
                sqlite3_reset(insertBounds)
                try int(currentID, at: 1, in: visitEdge)
                try check(sqlite3_step(visitEdge), expected: SQLITE_DONE)
                sqlite3_reset(visitEdge)
                try output.write(",\(Self.json(worldB))")
                // At a diagonal touch, turn left first and keep the interiors separate.
                // Close only when the walk reaches the same directed edge.
                try int(Int64(end.x), at: 2, in: nextEdge)
                try int(Int64(end.y), at: 3, in: nextEdge)
                try int(Int64(current.direction), at: 5, in: nextEdge)
                guard let next = try step(nextEdge) else { throw CocoaError(.fileReadCorruptFile) }
                if next.0 == id { break }
                (currentID, current) = next
            }
            try output.write("],\"hole\":\(signedArea < 0 ? "true" : "false")}")
        }
    }

    private func collectJunctions(isCancelled: () -> Bool) throws {
        let nearby = try prepare("""
            SELECT p.id, p.nx, p.ny, p.nz, p.d, e.x, e.y, e.direction
            FROM edge_bounds b JOIN edges e ON e.rowid=b.id JOIN planes p ON p.id=e.plane
            WHERE b.x1>=? AND b.x0<=? AND b.y1>=? AND b.y0<=? AND b.z1>=? AND b.z0<=? AND p.id>?
            """)
        defer { sqlite3_finalize(nearby) }
        let insert = try prepare("INSERT OR IGNORE INTO junctions VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(insert) }
        try statement("""
            SELECT p.id, p.nx, p.ny, p.nz, p.d, e.x, e.y, e.direction
            FROM edges e JOIN planes p ON p.id=e.plane
            """) { cursor in
            try rows(cursor) {
                if isCancelled() { throw CancellationError() }
                let a = plane(cursor)
                let endpoints = edge(cursor, start: 5).endpoints(on: a)
                let padding = SIMD3(repeating: Self.junctionTolerance * 2)
                try bindBounds(simd_min(endpoints.0, endpoints.1) - padding,
                               simd_max(endpoints.0, endpoints.1) + padding, to: nearby, at: 1)
                try int(a.id, at: 7, in: nearby)
                defer { sqlite3_reset(nearby) }
                try rows(nearby) {
                    let b = plane(nearby)
                    guard let line = Junction(a, b),
                          let supportA = line.support(from: endpoints),
                          let supportB = line.support(from: edge(nearby, start: 5).endpoints(on: b)) else { return }
                    let start = max(supportA.lowerBound, supportB.lowerBound)
                    let end = min(supportA.upperBound, supportB.upperBound)
                    guard end - start >= Self.pitch * 0.15 else { return }
                    defer { sqlite3_reset(insert) }
                    try int(a.id, at: 1, in: insert)
                    try int(b.id, at: 2, in: insert)
                    try real(start, at: 3, in: insert)
                    try real(end, at: 4, in: insert)
                    try check(sqlite3_step(insert), expected: SQLITE_DONE)
                }
            }
        }
    }

    private func writeJunctions(to output: JSONOutput, isCancelled: () -> Bool) throws {
        var current: (a: Int64, b: Int64, start: Float, end: Float, line: Junction)?
        var first = true
        func emit() throws {
            guard let segment = current, segment.end - segment.start >= Self.pitch * 2 else { return }
            if !first { try output.write(",") }
            first = false
            let start = segment.line.origin + segment.start * segment.line.direction
            let end = segment.line.origin + segment.end * segment.line.direction
            try output.write("{\"planes\":[\(segment.a),\(segment.b)],\"start\":\(Self.json(start)),\"end\":\(Self.json(end))}")
        }
        try statement("""
            SELECT a.id,a.nx,a.ny,a.nz,a.d,b.id,b.nx,b.ny,b.nz,b.d,j.t0,j.t1
            FROM junctions j JOIN planes a ON a.id=j.a JOIN planes b ON b.id=j.b ORDER BY j.a,j.b,j.t0,j.t1
            """) { cursor in
            try rows(cursor) {
                if isCancelled() { throw CancellationError() }
                let a = plane(cursor), b = plane(cursor, start: 5)
                let start = Float(sqlite3_column_double(cursor, 10)), end = Float(sqlite3_column_double(cursor, 11))
                if let segment = current, segment.a == a.id, segment.b == b.id, start <= segment.end + 0.0001 {
                    current?.end = max(segment.end, end)
                } else {
                    try emit()
                    if let line = Junction(a, b) { current = (a.id, b.id, start, end, line) }
                }
            }
        }
        try emit()
    }

    private func edge(_ cursor: OpaquePointer, start: Int32) -> Edge {
        Edge(x: Int(sqlite3_column_int64(cursor, start)), y: Int(sqlite3_column_int64(cursor, start + 1)),
             direction: Int(sqlite3_column_int64(cursor, start + 2)))
    }

    private func bindBounds(_ minimum: SIMD3<Float>, _ maximum: SIMD3<Float>,
                            to cursor: OpaquePointer, at start: Int32) throws {
        for axis in 0..<3 {
            let index = start + 2 * Int32(axis)
            try real(minimum[axis], at: index, in: cursor)
            try real(maximum[axis], at: index + 1, in: cursor)
        }
    }

    private static func json(_ point: SIMD3<Float>) -> String {
        "[\(point.x),\(point.y),\(point.z)]"
    }

    private func matchedPlane(corners: [SIMD3<Float>], normal: SIMD3<Float>) throws -> Plane {
        let center = corners.reduce(.zero, +) / Float(corners.count)
        let distance = simd_dot(center, normal)
        let radius = simd_length(center) * sqrt(2 * (1 - Self.cosine)) + Self.agreement
        let cursor = queryPlane!
        defer { sqlite3_reset(cursor) }
        try real(distance - radius, at: 1, in: cursor)
        try real(distance + radius, at: 2, in: cursor)
        for axis in 0..<3 { try real(normal[axis], at: Int32(axis + 3), in: cursor) }
        func mismatch(_ plane: Plane) -> Float {
            corners.map { abs(simd_dot($0, plane.normal) - plane.distance) }.max()!
        }
        if let lastPlane, simd_dot(lastPlane.normal, normal) >= Self.cosine,
           mismatch(lastPlane) <= Self.agreement * 0.5 { return lastPlane }
        var best: Plane?
        var error = Self.agreement
        try rows(cursor) {
            let candidate = plane(cursor)
            let residual = mismatch(candidate)
            if residual < error {
                best = candidate
                error = residual
            }
        }
        if let best {
            lastPlane = best
            return best
        }
        try statement("INSERT INTO planes (nx, ny, nz, d) VALUES (?, ?, ?, ?)") { row in
            for axis in 0..<3 { try real(normal[axis], at: Int32(axis + 1), in: row) }
            try real(distance, at: 4, in: row)
            try check(sqlite3_step(row), expected: SQLITE_DONE)
        }
        let added = Plane(id: sqlite3_last_insert_rowid(database), normal: normal, distance: distance)
        lastPlane = added
        return added
    }

    private func plane(_ cursor: OpaquePointer, start: Int32 = 0) -> Plane {
        let normal = SIMD3(Float(sqlite3_column_double(cursor, start + 1)),
                           Float(sqlite3_column_double(cursor, start + 2)),
                           Float(sqlite3_column_double(cursor, start + 3)))
        return Plane(id: sqlite3_column_int64(cursor, start), normal: normal,
                     distance: Float(sqlite3_column_double(cursor, start + 4)))
    }

    private static func tileBounds(_ corners: [SIMD2<Float>]) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        let low = corners.reduce(SIMD2(repeating: Float.infinity), simd_min)
        let high = corners.reduce(SIMD2(repeating: -Float.infinity), simd_max)
        return (Int(floor(low.x)), Int(ceil(high.x)), Int(floor(low.y)), Int(ceil(high.y)))
    }

    private static func inside(_ point: SIMD2<Float>, polygon: [SIMD2<Float>]) -> Bool {
        polygon.indices.allSatisfy { index in
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            let edge = b - a, offset = point - a
            return edge.x * offset.y - edge.y * offset.x >= 0
        }
    }

    private func rows(_ cursor: OpaquePointer, visit: () throws -> Void) throws {
        while true {
            let status = sqlite3_step(cursor)
            if status == SQLITE_DONE { return }
            try check(status, expected: SQLITE_ROW)
            try visit()
        }
    }

    private func statement(_ sql: String, visit: (OpaquePointer) throws -> Void) throws {
        let cursor = try statements.removeValue(forKey: sql) ?? prepare(sql)
        defer {
            sqlite3_reset(cursor)
            sqlite3_clear_bindings(cursor)
            if let superseded = statements.updateValue(cursor, forKey: sql) { sqlite3_finalize(superseded) }
        }
        try visit(cursor)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var cursor: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &cursor, nil))
        guard let cursor else { throw CocoaError(.fileWriteUnknown) }
        return cursor
    }

    private func int(_ value: Int64, at index: Int32, in cursor: OpaquePointer) throws {
        try check(sqlite3_bind_int64(cursor, index, value))
    }

    private func real(_ value: Float, at index: Int32, in cursor: OpaquePointer) throws {
        try check(sqlite3_bind_double(cursor, index, Double(value)))
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func check(_ status: Int32, expected: Int32 = SQLITE_OK) throws {
        if status != expected { throw Self.error(status, database) }
    }

    private static func error(_ status: Int32, _ database: OpaquePointer?) -> Error {
        if status == SQLITE_FULL { return CocoaError(.fileWriteOutOfSpace) }
        let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error \(status)"
        return NSError(domain: "Beam.GlobalPlanarSurface", code: Int(status),
                       userInfo: [NSLocalizedDescriptionKey: detail])
    }
}
