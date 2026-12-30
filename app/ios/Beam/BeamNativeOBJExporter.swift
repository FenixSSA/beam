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

import CoreImage
import CoreVideo
import Foundation
import SQLite3
import simd

/// Exports the measured RGB-D surface in the same metric world space as the point viewer.
enum BeamNativeOBJExporter {
    private struct Sample {
        let position: SIMD3<Float>
        let uv: SIMD2<Float>
        let depth: Float
    }

    private struct PlanarTriangle {
        static let tolerance: Float = 0.004
        let a: SIMD3<Float>
        let b: SIMD3<Float>
        let c: SIMD3<Float>
        let normal: SIMD3<Float>

        init?(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let cross = simd_cross(b - a, c - a)
            let length = simd_length(cross)
            guard length > 0.000001 else { return nil }
            self.a = a
            self.b = b
            self.c = c
            normal = cross / length
        }

        func isNear(_ point: SIMD3<Float>, tolerance: Float = Self.tolerance) -> Bool {
            abs(simd_dot(normal, point - a)) <= tolerance
        }

        func agreesWith(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Bool {
            let cross = simd_cross(b - a, c - a)
            let length = simd_length(cross)
            // Compare directed normals. Measurements of opposite sides stay separate.
            return length > 0.000001 && simd_dot(normal, cross) > 0.996 * length
                && isNear(a) && isNear(b) && isNear(c)
        }
    }

    /// Recent surfaces that actually contributed faces. Marking triangles individually keeps
    /// a repeat pass able to fill a previously invalid or occluded half of a depth cell.
    private struct Coverage {
        let toCamera: simd_float4x4
        let geometry: BeamLiDARGeometry
        let step: Int
        let columns: Int
        let rows: Int
        var depths: [Float]
        var faces: [UInt8]
        var planarFaces: [UInt8]
        var planarMinimum = SIMD3<Float>(repeating: .infinity)
        var planarMaximum = SIMD3<Float>(repeating: -.infinity)

        func projectedGridPoint(_ point: SIMD3<Float>) -> (SIMD2<Float>, Float)? {
            let p = toCamera * SIMD4(point, 1)
            let depth = -p.z
            guard depth > 0 else { return nil }
            let calibration = geometry.intrinsics
            let pixel = SIMD2(calibration.columns.0.x * p.x, -calibration.columns.1.y * p.y) / depth
                + SIMD2(calibration.columns.2.x, calibration.columns.2.y)
            let coord = (pixel * SIMD2<Float>(geometry.depthSize) / SIMD2<Float>(geometry.imageSize)
                         - SIMD2(repeating: 0.5)) / Float(step)
            return (coord, depth)
        }

        func isOnSameSide(of point: SIMD3<Float>, as direction: SIMD3<Float>, normal: SIMD3<Float>) -> Bool {
            let position = geometry.cameraToWorld.columns.3
            let offset = SIMD3(position.x, position.y, position.z) - point
            return simd_dot(normal, offset) * simd_dot(normal, direction) > 0
        }

        func contains(_ point: SIMD3<Float>) -> Bool {
            guard let (coord, depth) = projectedGridPoint(point),
                  coord.x >= -0.0001, coord.y >= -0.0001,
                  coord.x <= Float(columns - 1) + 0.0001, coord.y <= Float(rows - 1) + 0.0001 else { return false }
            let x = min(columns - 2, max(0, Int(coord.x)))
            let y = min(rows - 2, max(0, Int(coord.y)))
            let i = y * columns + x
            let u = coord.x - Float(x), v = coord.y - Float(y)
            let z: Float
            if u + v <= 1 {
                guard faces[i] & 1 != 0 else { return false }
                z = depths[i] * (1-u-v) + depths[i+1] * u + depths[i+columns] * v
            } else {
                guard faces[i] & 2 != 0 else { return false }
                z = depths[i+columns+1] * (u+v-1) + depths[i+1] * (1-v) + depths[i+columns] * (1-u)
            }
            return abs(depth-z) <= max(0.006, depth * 0.004)
        }

        mutating func recordPlanarFace(_ triangle: PlanarTriangle, cell: Int, mask: UInt8) {
            planarFaces[cell] |= mask
            planarMinimum = simd_min(planarMinimum, simd_min(triangle.a, simd_min(triangle.b, triangle.c)))
            planarMaximum = simd_max(planarMaximum, simd_max(triangle.a, simd_max(triangle.b, triangle.c)))
        }

        func covers(_ triangle: PlanarTriangle) -> Bool {
            guard let (a, _) = projectedGridPoint(triangle.a), let (b, _) = projectedGridPoint(triangle.b),
                  let (c, _) = projectedGridPoint(triangle.c) else { return false }

            // Perspective maps straight edges to straight edges. Require every cell in
            // the projected bounding rectangle to contain two retained, coplanar faces.
            // This is deliberately stricter than testing a few points around the triangle.
            let low = simd_min(a, simd_min(b, c)), high = simd_max(a, simd_max(b, c))
            guard low.x >= 0, low.y >= 0, high.x <= Float(columns - 1), high.y <= Float(rows - 1),
                  high.x - low.x <= 4, high.y - low.y <= 4 else { return false }
            let x0 = Int(floor(low.x)), y0 = Int(floor(low.y))
            let x1 = Int(ceil(high.x)) - 1, y1 = Int(ceil(high.y)) - 1
            guard x0 <= x1, y0 <= y1 else { return false }

            func position(_ x: Int, _ y: Int) -> SIMD3<Float>? {
                geometry.worldPoint(x: x * step, y: y * step, depth: depths[y * columns + x])
            }
            for y in y0...y1 {
                for x in x0...x1 {
                    guard planarFaces[y * columns + x] == 3,
                          let a = position(x, y), let b = position(x, y + 1),
                          let c = position(x + 1, y), let d = position(x + 1, y + 1),
                          triangle.agreesWith(a, b, c), triangle.agreesWith(c, b, d) else { return false }
                }
            }
            return true
        }
    }

    /// Persist full coverage grids so a query at a block boundary can still use
    /// samples from both sides. The index stores the bounds of retained planar faces.
    private final class PlanarCoverageIndex {
        private let database: OpaquePointer
        private let encoder = JSONEncoder()
        private let decoder = JSONDecoder()
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(url: URL) throws {
            var handle: OpaquePointer?
            let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
            guard status == SQLITE_OK, let handle else {
                let error = Self.error(status, in: handle)
                sqlite3_close(handle)
                throw error
            }
            database = handle
            do {
                try execute("""
                    PRAGMA cache_size = -2048;
                    PRAGMA synchronous = OFF;
                    CREATE TABLE grids (id INTEGER PRIMARY KEY, metadata BLOB, depths BLOB, masks BLOB);
                    CREATE VIRTUAL TABLE bounds USING rtree(id, x0, x1, y0, y1, z0, z1);
                    """)
            } catch {
                // A failed Swift initializer does not run deinit.
                sqlite3_close(handle)
                throw error
            }
        }

        deinit { sqlite3_close(database) }

        func insert(_ coverage: Coverage, metadata: BeamScanStore.Metadata) throws {
            let metadata = try encoder.encode(metadata)
            try execute("BEGIN")
            do {
                try statement("INSERT INTO grids (metadata, depths, masks) VALUES (?, ?, ?)") { cursor in
                    try metadata.withUnsafeBytes { try bind($0, to: cursor, at: 1) }
                    try coverage.depths.withUnsafeBytes { try bind($0, to: cursor, at: 2) }
                    try coverage.planarFaces.withUnsafeBytes { try bind($0, to: cursor, at: 3) }
                    try check(sqlite3_step(cursor), expecting: SQLITE_DONE)
                }
                let id = sqlite3_last_insert_rowid(database)
                try statement("INSERT INTO bounds VALUES (?, ?, ?, ?, ?, ?, ?)") { cursor in
                    try check(sqlite3_bind_int64(cursor, 1, id))
                    let padding = SIMD3(repeating: PlanarTriangle.tolerance * 2)
                    try bindBounds(minimum: coverage.planarMinimum - padding,
                                   maximum: coverage.planarMaximum + padding, to: cursor, startingAt: 2)
                    try check(sqlite3_step(cursor), expecting: SQLITE_DONE)
                }
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        /// The caller can reject frame-wide candidates by bounds before loading a grid.
        /// At most one decoded grid is live regardless of the number of archived observations.
        func visit(minimum: SIMD3<Float>, maximum: SIMD3<Float>,
                   _ visit: (SIMD3<Float>, SIMD3<Float>, () throws -> Coverage) throws -> Bool) throws {
            try statement("SELECT metadata, depths, masks FROM grids WHERE id = ?") { grid in
                try statement("""
                    SELECT id, x0, x1, y0, y1, z0, z1 FROM bounds
                    WHERE x1 >= ? AND x0 <= ? AND y1 >= ? AND y0 <= ? AND z1 >= ? AND z0 <= ?
                    """) { cursor in
                    try bindBounds(minimum: minimum, maximum: maximum, to: cursor, startingAt: 1)
                    while true {
                        let status = sqlite3_step(cursor)
                        if status == SQLITE_DONE { return }
                        try check(status, expecting: SQLITE_ROW)
                        let id = sqlite3_column_int64(cursor, 0)
                        let low = SIMD3(Float(sqlite3_column_double(cursor, 1)), Float(sqlite3_column_double(cursor, 3)),
                                        Float(sqlite3_column_double(cursor, 5)))
                        let high = SIMD3(Float(sqlite3_column_double(cursor, 2)), Float(sqlite3_column_double(cursor, 4)),
                                         Float(sqlite3_column_double(cursor, 6)))
                        if try !visit(low, high, { try readCoverage(grid, id: id) }) { return }
                    }
                }
            }
        }

        private func readCoverage(_ cursor: OpaquePointer, id: Int64) throws -> Coverage {
            defer { sqlite3_reset(cursor) }
            try check(sqlite3_bind_int64(cursor, 1, id))
            try check(sqlite3_step(cursor), expecting: SQLITE_ROW)
            let metadataData = try Data(bytes(in: cursor, at: 0))
            let metadata = try decoder.decode(BeamScanStore.Metadata.self, from: metadataData)
            let step = samplingStep(width: metadata.depthWidth, height: metadata.depthHeight)
            let columns = (metadata.depthWidth + step - 1) / step
            let rows = (metadata.depthHeight + step - 1) / step
            let depthBytes = try bytes(in: cursor, at: 1)
            let masks = try bytes(in: cursor, at: 2)
            guard depthBytes.count == rows * columns * MemoryLayout<Float>.stride,
                  masks.count == rows * columns else { throw CocoaError(.fileReadCorruptFile) }
            var depths = [Float](repeating: 0, count: rows * columns)
            depths.withUnsafeMutableBytes { $0.copyMemory(from: depthBytes) }
            let geometry = metadata.geometry
            return Coverage(toCamera: geometry.cameraToWorld.inverse, geometry: geometry, step: step,
                            columns: columns, rows: rows, depths: depths, faces: [], planarFaces: Array(masks))
        }

        private func bytes(in cursor: OpaquePointer, at index: Int32) throws -> UnsafeRawBufferPointer {
            let count = Int(sqlite3_column_bytes(cursor, index))
            guard let pointer = sqlite3_column_blob(cursor, index), count > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return UnsafeRawBufferPointer(start: pointer, count: count)
        }

        private func bind(_ bytes: UnsafeRawBufferPointer, to cursor: OpaquePointer, at index: Int32) throws {
            try check(sqlite3_bind_blob(cursor, index, bytes.baseAddress, Int32(bytes.count), Self.transient))
        }

        private func bindBounds(minimum: SIMD3<Float>, maximum: SIMD3<Float>,
                                to cursor: OpaquePointer, startingAt first: Int32) throws {
            for axis in 0..<3 {
                let index = first + 2 * Int32(axis)
                try check(sqlite3_bind_double(cursor, index, Double(minimum[axis])))
                try check(sqlite3_bind_double(cursor, index + 1, Double(maximum[axis])))
            }
        }

        private func statement(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
            var prepared: OpaquePointer?
            try check(sqlite3_prepare_v2(database, sql, -1, &prepared, nil))
            guard let prepared else { throw CocoaError(.fileReadCorruptFile) }
            defer { sqlite3_finalize(prepared) }
            try body(prepared)
        }

        private func execute(_ sql: String) throws {
            try check(sqlite3_exec(database, sql, nil, nil, nil))
        }

        private func check(_ status: Int32, expecting expected: Int32 = SQLITE_OK) throws {
            if status != expected { throw Self.error(status, in: database) }
        }

        private static func error(_ status: Int32, in database: OpaquePointer?) -> Error {
            if status == SQLITE_FULL { return CocoaError(.fileWriteOutOfSpace) }
            return NSError(domain: "Beam.PlanarCoverageIndex", code: Int(status),
                           userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))])
        }
    }

    private struct Face {
        let indices: SIMD3<Int>
        let cell: Int
        let mask: UInt8
    }

    private static func samplingStep(width: Int, height: Int) -> Int {
        max(1, (max(width, height) + 191) / 192)
    }

    enum Progress {
        case aligningFrames
        case measuringPlanes
        case writingSurface
        case packaging
        case readingModel
    }

    private static func observationSignature(_ frame: BeamScanStore.Frame) -> Int {
        var hash = Hasher()
        hash.combine(frame.metadata.cameraToWorld)
        hash.combine(frame.packedPixels.count)
        frame.packedPixels.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for offset in stride(from: 0, to: bytes.count, by: max(1, bytes.count / 64)) {
                hash.combine(bytes[offset])
            }
        }
        return hash.finalize()
    }

    private static func sameObservation(_ a: BeamScanStore.Frame, _ b: BeamScanStore.Frame) -> Bool {
        let x = a.metadata, y = b.metadata
        return x.cameraToWorld == y.cameraToWorld && x.intrinsics == y.intrinsics &&
            x.colorWidth == y.colorWidth && x.colorHeight == y.colorHeight && x.colorFormat == y.colorFormat &&
            x.yCbCrMatrix == y.yCbCrMatrix && x.colorPrimaries == y.colorPrimaries &&
            x.transferFunction == y.transferFunction && x.depthWidth == y.depthWidth &&
            x.depthHeight == y.depthHeight && x.hasConfidence == y.hasConfidence &&
            a.packedPixels == b.packedPixels
    }

    static func writePackage(from scan: URL, to destination: URL, planarOverlap: Bool = true,
                             pruneUnsupported: Bool = true, refinePhotoEdges: Bool = true,
                             alignCameraPoses: Bool = true, preferSharpTextures: Bool = false,
                             filter: BeamDepthFilter = BeamDepthFilter(), trajectory: BeamScanTrajectory? = nil,
                             progress: (Progress) -> Void = { _ in }, isCancelled: () -> Bool) throws {
        try writePackage(reading: BeamScanStore.Reader(url: scan), to: destination, planarOverlap: planarOverlap,
                         pruneUnsupported: pruneUnsupported, refinePhotoEdges: refinePhotoEdges,
                         alignCameraPoses: alignCameraPoses, preferSharpTextures: preferSharpTextures,
                         filter: filter, trajectory: trajectory,
                         progress: progress, isCancelled: isCancelled)
    }

    static func writePackage(reading reader: BeamScanStore.Reader, to destination: URL, planarOverlap: Bool = true,
                             pruneUnsupported: Bool = true, refinePhotoEdges: Bool = true,
                             alignCameraPoses: Bool = true, preferSharpTextures: Bool = false,
                             filter: BeamDepthFilter = BeamDepthFilter(), trajectory: BeamScanTrajectory? = nil,
                             progress: (Progress) -> Void = { _ in }, isCancelled: () -> Bool) throws {
        let files = FileManager.default
        let poses: BeamScanTrajectory
        if let trajectory {
            try trajectory.validate(reader: reader, while: { !isCancelled() })
            poses = trajectory
        } else if alignCameraPoses, reader.summary.frameCount >= 2, BeamPoseRefinement.isAvailable {
            progress(.aligningFrames)
            poses = try withoutActuallyEscaping(isCancelled) {
                try BeamScanTrajectory.refined(reader: reader, isCancelled: $0)
            }
        } else {
            poses = .original
        }
        if isCancelled() { throw CancellationError() }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }

        let obj = staging.appendingPathComponent("mesh.obj")
        let mtl = staging.appendingPathComponent("mesh.mtl")
        try Data("# Beam RGB-D surface, meters, Y up\n# Beam trajectory \(poses.identifier)\nmtllib mesh.mtl\n".utf8)
            .write(to: obj)
        try Data().write(to: mtl)
        let geometryFile = try FileHandle(forWritingTo: obj)
        let materialFile = try FileHandle(forWritingTo: mtl)
        defer { try? geometryFile.close(); try? materialFile.close() }
        try geometryFile.seekToEnd()
        var imageOptions: [CIContextOption: Any] = [.cacheIntermediates: false]
        if #available(iOS 17, macOS 14, *) { imageOptions[.memoryTarget] = 24 }
        let images = CIContext(options: imageOptions)
        let global = planarOverlap ? try BeamGlobalPlanarSurface(url: staging.appendingPathComponent("planes.sqlite"),
                                                                 preferSharpTextures: preferSharpTextures) : nil
        let walls = planarOverlap ? try BeamMultiviewPlanes(url: staging.appendingPathComponent("regions.bin")) : nil
        let visibilityBuilder = pruneUnsupported
            ? try BeamSurfaceVisibility.Builder(url: staging.appendingPathComponent("visibility.bin")) : nil
        if walls != nil || visibilityBuilder != nil {
            progress(.measuringPlanes)
            var number = 0
            try reader.forEachDepthFrame(while: { !isCancelled() }, selecting: {
                defer { number += 1 }
                return $0.withCameraPose(poses.pose(at: number))
            }) { metadata, depth in
                let geometry = metadata.geometry
                try walls?.observe(geometry, depth: depth, step: samplingStep(width: depth.width, height: depth.height),
                                   filter: filter, isCancelled: isCancelled)
                try visibilityBuilder?.observe(geometry, depth: depth, filter: filter,
                                               capturedAt: metadata.timestamp, isCancelled: isCancelled)
            }
            if isCancelled() { throw CancellationError() }
            try walls?.finish(isCancelled: isCancelled)
        }
        let visibility = try visibilityBuilder?.finish()
        var duplicates = IndexSet()
        var exposureAdjustments: [BeamTextureExposure.Adjustment] = []
        if let global {
            var exposure = BeamTextureExposure()
            var number = 0
            var previous: (signature: Int, block: Int, ordinal: Int, pose: simd_float4x4?)?
            var previousTimestamp: TimeInterval?
            for block in 0..<reader.summary.blockCount {
                var ordinal = 0
                try reader.readBlock(block, while: { !isCancelled() }) { frame in
                    defer { ordinal += 1; number += 1 }
                    guard previousTimestamp.map({ frame.metadata.timestamp > $0 }) ?? true else {
                        throw BeamScanStore.StoreError.damagedBlock(block)
                    }
                    previousTimestamp = frame.metadata.timestamp
                    try autoreleasepool {
                        let signature = observationSignature(frame)
                        let pose = poses.pose(at: number)
                        if let prior = previous, signature == prior.signature, prior.pose == pose {
                            var matches = false
                            var index = 0
                            try reader.readBlock(prior.block, while: { index <= prior.ordinal && !isCancelled() }) { candidate in
                                if index == prior.ordinal { matches = sameObservation(frame, candidate) }
                                index += 1
                            }
                            if isCancelled() { throw CancellationError() }
                            if matches {
                                duplicates.insert(number)
                                return
                            }
                        }
                        previous = (signature, block, ordinal, pose)
                        try global.collectFrame {
                            try frame.withPixels { color, depth in
                                let geometry = frame.metadata.withCameraPose(pose).geometry
                                try exposure.observe(frame: number, color: color, depth: depth, geometry: geometry,
                                                     filter: filter, isCancelled: isCancelled)
                                try collectPlanarObservations(in: global, frame: number, color: color, depth: depth,
                                                              geometry: geometry, filter: filter, walls: walls?.projection(for: number),
                                                              isCancelled: isCancelled)
                            }
                        }
                    }
                }
                if isCancelled() { throw CancellationError() }
            }
            exposureAdjustments = try exposure.adjustments(isCancelled: isCancelled)
        }
        if isCancelled() { throw CancellationError() }
        progress(.writingSurface)
        var recent: [Coverage] = []
        let planarIndex = planarOverlap ? try PlanarCoverageIndex(url: staging.appendingPathComponent("coverage.sqlite")) : nil
        var attachments = [obj, mtl]
        var vertexCount = try writePlanarVertices(global, to: geometryFile, isCancelled: isCancelled)
        var textureViews = [Int: Coverage]()
        func view(_ geometry: BeamLiDARGeometry) -> Coverage {
            Coverage(toCamera: geometry.cameraToWorld.inverse, geometry: geometry,
                     step: samplingStep(width: geometry.depthSize.x, height: geometry.depthSize.y),
                     columns: 0, rows: 0, depths: [], faces: [], planarFaces: [])
        }
        var textureCount = 0
        var frameNumber = 0
        try reader.forEachFrame(while: { !isCancelled() }) { frame in
            try autoreleasepool {
                defer { frameNumber += 1 }
                if duplicates.contains(frameNumber) { return }
                let name = "frame-\(frameNumber)"
                let metadata = frame.metadata.withCameraPose(poses.pose(at: frameNumber))
                let geometry = metadata.geometry
                let visibilityQuery = visibility?.query(from: geometry.cameraToWorld, capturedAt: metadata.timestamp)
                func constructMesh() throws -> (obj: String, vertices: Int, coordinates: Int, coverage: Coverage)? {
                    try frame.withPixels { color, depth in
                        try triangles(in: depth, photo: refinePhotoEdges ? color : nil,
                                      geometry: geometry, previous: recent,
                                      planarIndex: planarIndex, global: global, frame: frameNumber, filter: filter, walls: walls?.projection(for: frameNumber),
                                      vertexOffset: vertexCount, textureOffset: textureCount, material: name,
                                      visibility: visibilityQuery, isCancelled: isCancelled)
                    }
                }
                var mesh: (obj: String, vertices: Int, coordinates: Int, coverage: Coverage)?
                if let global {
                    try global.collectFrame { mesh = try constructMesh() }
                } else {
                    mesh = try constructMesh()
                }
                guard let mesh else { return }
                if mesh.coverage.faces.contains(where: { $0 != 0 }) {
                    if recent.count == 3 { recent.removeFirst() }
                    var localCoverage = mesh.coverage
                    localCoverage.planarFaces = []
                    recent.append(localCoverage)
                }
                if mesh.coverage.planarMinimum.x.isFinite {
                    try planarIndex?.insert(mesh.coverage, metadata: metadata)
                }
                if mesh.vertices > 0 {
                    try geometryFile.write(contentsOf: Data(mesh.obj.utf8))
                    vertexCount += mesh.vertices
                    textureCount += mesh.coordinates
                }
                let needsMaterial = try global?.frameNeedsMaterial(frameNumber) ?? false
                if needsMaterial {
                    try global?.rememberTextureGeometry(metadata, frame: frameNumber)
                    if preferSharpTextures { textureViews[frameNumber] = view(geometry) }
                }
                if mesh.coordinates > 0 || needsMaterial {
                    if isCancelled() { throw CancellationError() }
                    let image = staging.appendingPathComponent(name + ".jpg")
                    let adjustment = exposureAdjustments.indices.contains(frameNumber) ? exposureAdjustments[frameNumber] : .unchanged
                    try writeTexture(frame, adjustment: adjustment, filter: filter, using: images, to: image)
                    try materialFile.write(contentsOf: Data("newmtl \(name)\nKd 1 1 1\nmap_Kd \(image.lastPathComponent)\n\n".utf8))
                    attachments.append(image)
                }
            }
        }
        if isCancelled() { throw CancellationError() }
        if let global {
            try global.forEachTexturedFrame { number, metadata in
                if isCancelled() { throw CancellationError() }
                let geometry = metadata.geometry
                let visibilityQuery = visibility?.query(from: geometry.cameraToWorld, capturedAt: metadata.timestamp)
                let written = try writeResolvedSurfaces(global, frame: number, projection: view(geometry),
                                                        textureViews: textureViews,
                                                        vertexOffset: vertexCount, textureOffset: textureCount,
                                                        to: geometryFile, visibility: visibilityQuery,
                                                        isCancelled: isCancelled)
                vertexCount += written.vertices
                textureCount += written.coordinates
            }
        }
        if isCancelled() { throw CancellationError() }
        guard textureCount > 0 else {
            throw NSError(domain: "Beam.NativeOBJ", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("No measured surface with usable color and depth.", comment: "")])
        }
        try geometryFile.close()
        try materialFile.close()
        if let global {
            let boundaries = staging.appendingPathComponent("planes.json")
            if try global.writeBoundaries(to: boundaries, isCancelled: isCancelled) {
                attachments.append(boundaries)
            }
        }
        progress(.packaging)
        let archive = staging.appendingPathComponent("model.zip")
        try BeamZIP.write(attachments, to: archive, isCancelled: isCancelled)
        try poses.validate(reader: reader, while: { !isCancelled() })
        if isCancelled() { throw CancellationError() }
        guard rename(archive.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func triangles(in depth: BeamDepthPixels, photo: BeamCameraPixels?, geometry: BeamLiDARGeometry, previous: [Coverage],
                                  planarIndex: PlanarCoverageIndex?, global: BeamGlobalPlanarSurface?, frame: Int,
                                  filter: BeamDepthFilter, walls: BeamMultiviewPlanes.Projection?,
                                  vertexOffset: Int, textureOffset: Int, material: String,
                                  visibility: BeamSurfaceVisibility.Query?,
                                  isCancelled: () -> Bool) throws -> (obj: String, vertices: Int, coordinates: Int, coverage: Coverage)? {
        guard let measurements = readGeometry(depth, geometry: geometry, filter: filter, recordPlanar: planarIndex != nil,
                                              walls: nil, isCancelled: isCancelled) else { return nil }
        var samples = measurements.samples
        var coverage = measurements.coverage
        let w = coverage.columns, h = coverage.rows
        var shared: [Int: BeamGlobalPlanarSurface.Patch] = [:]
        if let global, let walls {
            for (id, footprint) in try wallFootprints(walls, samples: samples, surface: global) {
                shared[id] = try global.tiles(in: footprint)
            }
            // A region fit can extend into a part visible from only one viewpoint.
            // Keep original coordinates there, including the silhouette around missing depth.
            for i in samples.indices {
                guard let sample = samples[i], let plane = walls.plane(at: i), let patch = shared[plane.group],
                      let projected = walls.projected(sample.position, depth: sample.depth, at: i) else { continue }
                let xy = patch.plane.project(projected.position)
                let tile = BeamGlobalPlanarSurface.Tile(x: Int(floor(xy.x)), y: Int(floor(xy.y)))
                guard patch.tiles.contains(tile) else { continue }
                samples[i] = Sample(position: projected.position, uv: sample.uv, depth: projected.depth)
                coverage.depths[i] = projected.depth
            }
        }
        let patches = try global?.patches(frame: frame) { origin in
            patchCorners(samples, origin: origin, columns: w)
        } ?? [:]

        var vertexText = "", faceText = "usemtl \(material)\n"
        var indices = [Int](repeating: 0, count: samples.count)
        var count = 0
        var coordinateCount = 0
        var coordinateIndices = [Int](repeating: 0, count: samples.count)
        var faces: [Face] = []
        var smoothedBoundary: [Int: SIMD3<Float>] = [:]
        let blockSize: Float = 0.5
        var planarBlocks: [SIMD3<Float>: [(index: Int, triangle: PlanarTriangle)]] = [:]
        func index(_ i: Int, _ sample: Sample) -> Int {
            if indices[i] != 0 { return indices[i] }
            count += 1
            coordinateCount += 1
            indices[i] = vertexOffset + count
            coordinateIndices[i] = textureOffset + coordinateCount
            // Use measured positions for ownership, visibility and face topology.
            // A photo can adjust the coordinates only after the face is accepted.
            var position = sample.position
            var uv = sample.uv
            let x = i % w, y = i / w
            if x > 0, y > 0, x + 1 < w, y + 1 < h {
                if walls?.plane(at: i) == nil, let photo, let confidence = depth.confidence,
                   let corrected = refinedContour(x: x, y: y, sample: sample, coverage: coverage,
                                                  confidence: confidence, photo: photo),
                   let candidate = geometry.worldPoint(uv: corrected, depth: sample.depth),
                   visibility?.supports(candidate) != false {
                    position = candidate
                    uv = corrected
                } else if let candidate = smoothedBoundary[i], visibility?.rejects(candidate) != true {
                    position = candidate
                } else if walls?.plane(at: i) == nil, photo != nil, let confidence = depth.confidence,
                          let smoothedDepth = smoothedSurfaceDepth(x: x, y: y, coverage: coverage, confidence: confidence),
                          let candidate = geometry.worldPoint(uv: uv, depth: smoothedDepth),
                          visibility?.supports(candidate) != false {
                    position = candidate
                }
            }
            vertexText += "v \(position.x) \(position.y) \(position.z)\nvt \(uv.x) \(1-uv.y)\n"
            return indices[i]
        }
        func supportsPlane(_ triangle: PlanarTriangle, at cell: Int) -> Bool {
            let x = cell % w, y = cell / w
            // Stay away from view boundaries, missing samples and changes in depth.
            // Use a neighborhood wider than the triangle to preserve small curved details.
            guard x >= 2, y >= 2, x + 3 < w, y + 3 < h else { return false }
            for row in (y - 2)...(y + 3) {
                for column in (x - 2)...(x + 3) {
                    guard let sample = samples[row * w + column], triangle.isNear(sample.position) else { return false }
                }
            }
            return true
        }

        let camera = geometry.cameraToWorld.columns.3
        let cameraOrigin = SIMD3(camera.x, camera.y, camera.z)
        func append(_ i: Int, _ j: Int, _ k: Int, cell: Int, mask: UInt8) {
            guard let a = samples[i], let b = samples[j], let c = samples[k] else { return }
            let near = min(a.depth, b.depth, c.depth), far = max(a.depth, b.depth, c.depth)
            guard far - near <= max(0.035, near * 0.025) else { return }
            let center = (a.position + b.position + c.position) / 3
            let normal = simd_cross(b.position - a.position, c.position - a.position)
            let areaSquared = simd_length_squared(normal)
            guard areaSquared.isFinite, areaSquared > 0 else { return }
            if previous.reversed().contains(where: {
                // Test just inside each edge. A shared vertex can round to an adjacent empty cell.
                $0.isOnSameSide(of: center, as: cameraOrigin - center, normal: normal) &&
                    $0.contains(center) && $0.contains(a.position + (center-a.position)*0.001)
                    && $0.contains(b.position + (center-b.position)*0.001)
                    && $0.contains(c.position + (center-c.position)*0.001)
            }) { return }
            if planarIndex != nil, let triangle = PlanarTriangle(a.position, b.position, c.position),
               supportsPlane(triangle, at: cell) {
                let scaledCenter = center / blockSize
                let block = SIMD3(scaledCenter.x.rounded(.down), scaledCenter.y.rounded(.down),
                                  scaledCenter.z.rounded(.down))
                planarBlocks[block, default: []].append((faces.count, triangle))
            }
            faces.append(Face(indices: SIMD3(i, j, k), cell: cell, mask: mask))
        }
        for y in 0..<h-1 {
            if isCancelled() { return nil }
            for x in 0..<w-1 {
                let i = y*w+x
                append(i, i+w, i+1, cell: i, mask: 1)
                append(i+1, i+w, i+w+1, cell: i, mask: 2)
            }
        }

        var removed = [Bool](repeating: false, count: faces.count)
        if let planarIndex, !planarBlocks.isEmpty {
            var blocks = planarBlocks.map { block, candidates in
                let minimum = block * blockSize
                return (minimum: minimum, maximum: minimum + SIMD3(repeating: blockSize), candidates: candidates)
            }
            planarBlocks.removeAll()
            let minimum = blocks.reduce(SIMD3<Float>(repeating: .infinity)) { simd_min($0, $1.minimum) }
            let maximum = blocks.reduce(SIMD3<Float>(repeating: -.infinity)) { simd_max($0, $1.maximum) }
            var activeBlocks = blocks.count
            var overlapping: [Int] = []
            // Retain the original per-block intersection predicate. Reading each grid just once
            // does not change whether any old observation covers a candidate triangle.
            try planarIndex.visit(minimum: minimum, maximum: maximum) { low, high, readCoverage in
                if isCancelled() { throw CancellationError() }
                overlapping.removeAll(keepingCapacity: true)
                for i in blocks.indices where !blocks[i].candidates.isEmpty
                    && all(high .>= blocks[i].minimum) && all(low .<= blocks[i].maximum) {
                    overlapping.append(i)
                }
                if overlapping.isEmpty { return true }
                let old = try readCoverage()
                for i in overlapping {
                    if isCancelled() { throw CancellationError() }
                    blocks[i].candidates.removeAll { candidate in
                        guard old.covers(candidate.triangle) else { return false }
                        removed[candidate.index] = true
                        return true
                    }
                    if blocks[i].candidates.isEmpty { activeBlocks -= 1 }
                }
                return activeBlocks > 0
            }
            for block in blocks {
                for candidate in block.candidates {
                    let face = faces[candidate.index]
                    coverage.recordPlanarFace(candidate.triangle, cell: face.cell, mask: face.mask)
                }
            }
        }
        if photo != nil, let confidence = depth.confidence {
            smoothedBoundary = try contourAdjustments(faces, removed: removed, samples: samples,
                                                      coverage: coverage, confidence: confidence,
                                                      isSharedSurface: { index in
                                                          walls?.plane(at: index).map { shared[$0.group] != nil } ?? false
                                                      }, isCancelled: isCancelled)
        }
        func emitFace(_ i: Int, _ j: Int, _ k: Int) {
            let a = samples[i]!, b = samples[j]!, c = samples[k]!
            let center = (a.position + b.position + c.position) / 3
            guard visibility?.rejects(center) != true else { return }
            let v0 = index(i, a), v1 = index(j, b), v2 = index(k, c)
            faceText += "f \(v0)/\(coordinateIndices[i]) \(v1)/\(coordinateIndices[j]) \(v2)/\(coordinateIndices[k])\n"
        }
        var simplified = [Bool](repeating: false, count: w * h)
        if planarIndex != nil {
            try forEachPlanarPatch(samples: samples, coverage: coverage, isCancelled: isCancelled) {
                perimeter, center, origin, span in
                guard patches[origin] == nil else { return }
                if let walls, !shared.isEmpty {
                    for row in 0...span {
                        for column in 0...span {
                            if let plane = walls.plane(at: origin + row * w + column), shared[plane.group] != nil { return }
                        }
                    }
                }
                for i in perimeter.indices {
                    emitFace(center, perimeter[i], perimeter[(i + 1) % perimeter.count])
                }
                for row in 0..<span {
                    for column in 0..<span { simplified[origin + row * w + column] = true }
                }
            }
        }
        for (number, face) in faces.enumerated() where !removed[number] {
            if number.isMultiple(of: 1024), isCancelled() { throw CancellationError() }
            coverage.faces[face.cell] |= face.mask
            guard !simplified[face.cell] else { continue }
            let x = face.cell % w, y = face.cell / w
            var patch: BeamGlobalPlanarSurface.Patch?
            if let walls, !shared.isEmpty {
                for index in [face.indices.x, face.indices.y, face.indices.z] {
                    if let plane = walls.plane(at: index), let owned = shared[plane.group] { patch = owned; break }
                }
            }
            if patch == nil, x >= 2, y >= 2 {
                let origin = (y - (y - 2) % patchSpan) * w + x - (x - 2) % patchSpan
                patch = patches[origin]
            }
            if let global, let patch {
                let polygon = [samples[face.indices.x]!, samples[face.indices.y]!, samples[face.indices.z]!]
                if try stageDetailOutsideTiles(polygon, patch: patch, coverage: coverage, frame: frame,
                                               in: global, append: { p in
                    count += 1
                    vertexText += "v \(p.x) \(p.y) \(p.z)\n"
                    return vertexOffset + count
                }) { continue }
            }
            emitFace(face.indices.x, face.indices.y, face.indices.z)
        }
        return (vertexText + (coordinateCount > 0 ? faceText : ""), count, coordinateCount, coverage)
    }

    private static func writePlanarVertices(_ surface: BeamGlobalPlanarSurface?, to file: FileHandle,
                                            isCancelled: () -> Bool) throws -> Int {
        guard let surface else { return 0 }
        var text = ""
        var count = 0
        try surface.forEachVertex(isCancelled: isCancelled) { position in
            text += "v \(position.x) \(position.y) \(position.z)\n"
            count += 1
            if text.utf8.count >= 64 * 1024 {
                try file.write(contentsOf: Data(text.utf8))
                text.removeAll(keepingCapacity: true)
            }
        }
        if !text.isEmpty { try file.write(contentsOf: Data(text.utf8)) }
        return count
    }

    /// Write both sides only after all frames have contributed seam vertices.
    private static func writeResolvedSurfaces(_ surface: BeamGlobalPlanarSurface, frame: Int, projection: Coverage,
                                              textureViews: [Int: Coverage],
                                              vertexOffset: Int, textureOffset: Int, to file: FileHandle,
                                              visibility: BeamSurfaceVisibility.Query?,
                                              isCancelled: () -> Bool) throws -> (vertices: Int, coordinates: Int) {
        var text = ""
        var vertices = 0
        var coordinates = 0
        var material = frame, previousMaterial: Int?
        var textureView = projection

        struct Reference {
            let position: SIMD3<Float>
            let index: String
        }
        func reference(_ position: SIMD3<Float>, shared: Int? = nil, uv: SIMD2<Float>? = nil) throws -> Reference {
            guard let uv = uv ?? projectedSample(position, coverage: textureView)?.uv else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if previousMaterial != material {
                text += "usemtl frame-\(material)\n"
                previousMaterial = material
            }
            let index: Int
            if let shared {
                index = shared
            } else {
                vertices += 1
                index = vertexOffset + vertices
                text += "v \(position.x) \(position.y) \(position.z)\n"
            }
            coordinates += 1
            text += "vt \(uv.x) \(1 - uv.y)\n"
            return Reference(position: position, index: "\(index)/\(textureOffset + coordinates)")
        }
        func face(_ a: Reference, _ b: Reference, _ c: Reference, normal: SIMD3<Float>) {
            let cross = simd_cross(b.position - a.position, c.position - a.position)
            let center = (a.position + b.position + c.position) / 3
            if simd_dot(cross, normal) > 0, visibility?.rejects(center) != true {
                text += "f \(a.index) \(b.index) \(c.index)\n"
            }
        }
        func flush() throws {
            try file.write(contentsOf: Data(text.utf8))
            text.removeAll(keepingCapacity: true)
        }
        func fan(center: Reference, ring: [Reference], normal: SIMD3<Float>) {
            for i in ring.indices {
                face(center, ring[i], ring[(i + 1) % ring.count], normal: normal)
            }
        }

        try surface.fragments(frame: frame) { plane, fragment in
            if isCancelled() { throw CancellationError() }
            let samples = fragment.vertices
            var ring: [Reference] = []
            for i in samples.indices {
                let a = samples[i], b = samples[(i + 1) % samples.count]
                ring.append(try reference(a.position, shared: a.seam, uv: a.uv))
                if let axis = fragment.edges[i] {
                    try surface.seamVertices(from: a.point, to: b.point, varying: axis, plane: plane.id) { seam in
                        ring.append(try reference(plane.position(seam.point), shared: seam.index))
                    }
                }
            }
            if ring.count == 3 {
                face(ring[0], ring[1], ring[2], normal: fragment.normal)
            } else {
                let center = samples.reduce(SIMD3<Float>.zero) { $0 + $1.position } / Float(samples.count)
                try fan(center: reference(center), ring: ring, normal: fragment.normal)
            }
            if text.utf8.count >= 64 * 1024 { try flush() }
        }

        try surface.texturedTiles(frame: frame) { plane, tile, indices, preferred in
            if isCancelled() { throw CancellationError() }
            // Only the texture UV and material change. Keep visibility, triangle
            // ordering and every 3D coordinate tied to the original owner.
            if material != preferred {
                guard let view = textureViews[preferred] else { throw CocoaError(.fileReadCorruptFile) }
                material = preferred
                textureView = view
            }
            let corners = tile.corners
            var ring: [Reference] = []
            for i in corners.indices {
                let a = corners[i], b = corners[(i + 1) % corners.count]
                ring.append(try reference(plane.position(a), shared: indices[i]))
                try surface.seamVertices(from: a, to: b, varying: i % 2, plane: plane.id) { seam in
                    ring.append(try reference(plane.position(seam.point), shared: seam.index))
                }
            }
            if ring.count == 4 {
                face(ring[0], ring[1], ring[2], normal: plane.normal)
                face(ring[0], ring[2], ring[3], normal: plane.normal)
            } else {
                let center = plane.position((corners[0] + corners[2]) * 0.5)
                try fan(center: reference(center), ring: ring, normal: plane.normal)
            }
            if text.utf8.count >= 64 * 1024 { try flush() }
        }
        if !text.isEmpty { try flush() }
        return (vertices, coordinates)
    }

    private static let patchSpan = 8

    /// Remove the grid stair-step from an open depth contour. Face membership,
    /// local surface planes, UVs, and the material of every face are preserved.
    private static func contourAdjustments(_ faces: [Face], removed: [Bool], samples: [Sample?],
                                           coverage: Coverage, confidence: BeamPixelPlane,
                                           isSharedSurface: (Int) -> Bool,
                                           isCancelled: () -> Bool) throws -> [Int: SIMD3<Float>] {
        let width = coverage.columns, height = coverage.rows, step = coverage.step
        guard width >= 5, height >= 5 else { return [:] }
        let offsets = [1, width, width - 1, -1, -width, 1 - width]
        var boundary = [UInt8](repeating: 0, count: samples.count)
        for (number, face) in faces.enumerated() where !removed[number] {
            if number.isMultiple(of: 2048), isCancelled() { throw CancellationError() }
            // These are the only edge directions in the two triangles of a depth-grid cell.
            let i = face.indices
            if face.mask == 1 {
                boundary[i.x] ^= (1 << 0) | (1 << 1)
                boundary[i.y] ^= (1 << 4) | (1 << 5)
                boundary[i.z] ^= (1 << 2) | (1 << 3)
            } else {
                boundary[i.x] ^= (1 << 1) | (1 << 2)
                boundary[i.y] ^= (1 << 0) | (1 << 5)
                boundary[i.z] ^= (1 << 3) | (1 << 4)
            }
        }
        func otherNeighbor(of index: Int, excluding previous: Int) -> Int? {
            let mask = boundary[index]
            guard mask.nonzeroBitCount == 2 else { return nil }
            for (slot, offset) in offsets.enumerated() where mask & (1 << slot) != 0 {
                let neighbor = index + offset
                if neighbor != previous { return neighbor }
            }
            return nil
        }
        func xy(_ index: Int) -> SIMD2<Float> {
            SIMD2(Float(index % width), Float(index / width))
        }

        let geometry = coverage.geometry
        let pitch = Float(step) / SIMD2<Float>(geometry.depthSize)
        let focal = SIMD2(geometry.intrinsics[0].x, geometry.intrinsics[1].y)
        let rayScale = pitch * SIMD2<Float>(geometry.imageSize) / focal
        let origin = geometry.cameraToWorld.columns.3
        let camera = SIMD3(origin.x, origin.y, origin.z)
        var adjustments: [Int: SIMD3<Float>] = [:]
        for index in samples.indices where boundary[index].nonzeroBitCount == 2 {
            if index.isMultiple(of: 1024), isCancelled() { throw CancellationError() }
            let x = index % width, y = index / width
            guard x >= 2, y >= 2, x + 2 < width, y + 2 < height,
                  !isSharedSurface(index), let sample = samples[index],
                  (0.30...4).contains(sample.depth),
                  confidence.row(y * step).load(fromByteOffset: x * step, as: UInt8.self) >= 2,
                  let first = otherNeighbor(of: index, excluding: index),
                  let second = otherNeighbor(of: index, excluding: first),
                  let fartherFirst = otherNeighbor(of: first, excluding: index),
                  let fartherSecond = otherNeighbor(of: second, excluding: index),
                  fartherFirst != second, fartherSecond != first, fartherFirst != fartherSecond else { continue }
            let depth = sample.depth
            // A cut caused only by overlapping frames is a material seam, not a depth boundary.
            guard [index - 1, index + 1, index - width, index + width,
                   index - width - 1, index + width + 1, index - width + 1, index + width - 1].contains(where: {
                !coverage.depths[$0].isFinite || abs(coverage.depths[$0] - depth) > max(0.045, 0.025 * depth)
            }) else { continue }
            guard [first, second, fartherFirst, fartherSecond].allSatisfy({
                abs(coverage.depths[$0] - depth) <= max(0.035, 0.035 * depth)
            }) else { continue }
            let center = xy(index)
            let a = xy(fartherFirst) - center, b = xy(fartherSecond) - center
            // A real corner keeps its direction change over several samples.
            guard simd_dot(simd_normalize(a), simd_normalize(b)) < -0.42 else { continue }
            let tangent = simd_normalize(b - a)
            let midpoint = (xy(first) + xy(second)) * 0.5 - center
            let normalOffset = midpoint - simd_dot(midpoint, tangent) * tangent
            let length = simd_length(normalOffset)
            let meters = simd_length(rayScale * normalOffset) * depth
            guard length > 0.08, meters.isFinite, meters > 0 else { continue }
            let amount = min(0.84, 0.36 / length, 0.012 / meters)
            let uv = sample.uv + pitch * normalOffset * amount
            guard let firstSample = samples[first], let secondSample = samples[second],
                  let unit = geometry.worldPoint(uv: uv, depth: 1) else { continue }
            let normal = simd_cross(firstSample.position - sample.position, secondSample.position - sample.position)
            let ray = unit - camera
            let incidence = simd_dot(normal, ray)
            guard abs(incidence) > max(1e-7, 0.15 * simd_length(normal) * simd_length(ray)) else { continue }
            let projectedDepth = simd_dot(normal, sample.position - camera) / incidence
            let projected = camera + ray * projectedDepth
            guard abs(projectedDepth - depth) <= 0.009, simd_distance(projected, sample.position) <= 0.014 else { continue }
            adjustments[index] = projected
        }
        // An edge can bound a thin triangle on a fold. Reject all candidate
        // moves on an affected face if any combination can fold that face over.
        for (number, face) in faces.enumerated() where !removed[number] {
            if number.isMultiple(of: 2048), isCancelled() { throw CancellationError() }
            let x = adjustments[face.indices.x], y = adjustments[face.indices.y], z = adjustments[face.indices.z]
            guard x != nil || y != nil || z != nil else { continue }
            let indices = [face.indices.x, face.indices.y, face.indices.z]
            let original = indices.map { samples[$0]!.position }
            let normal = simd_cross(original[1] - original[0], original[2] - original[0])
            let minimum = simd_length_squared(normal) * 0.10
            for mask in 1...7 {
                let a = mask & 1 != 0 ? x ?? original[0] : original[0]
                let b = mask & 2 != 0 ? y ?? original[1] : original[1]
                let c = mask & 4 != 0 ? z ?? original[2] : original[2]
                if simd_dot(simd_cross(b - a, c - a), normal) <= minimum {
                    for index in indices { adjustments.removeValue(forKey: index) }
                    break
                }
            }
        }
        return adjustments
    }

    /// Smooth only a coherent, fully measured neighborhood. Preserve the boundary
    /// at a gap or depth step, and cap any display-mesh displacement along the ray.
    private static func smoothedSurfaceDepth(x: Int, y: Int, coverage: Coverage, confidence: BeamPixelPlane) -> Float? {
        let w = coverage.columns, step = coverage.step
        func trustedDepth(_ x: Int, _ y: Int) -> Float {
            let level = confidence.row(y * step).load(fromByteOffset: x * step, as: UInt8.self)
            return level >= 2 ? coverage.depths[y * w + x] : .nan
        }

        let center = trustedDepth(x, y)
        guard (0.30...4).contains(center) else { return nil }
        let left = trustedDepth(x - 1, y), right = trustedDepth(x + 1, y)
        let above = trustedDepth(x, y - 1), below = trustedDepth(x, y + 1)
        let tolerance = max(0.012, center * 0.012)
        guard [left, right, above, below].allSatisfy({ abs($0 - center) <= tolerance }),
              abs(left + right - above - below) < tolerance else { return nil }
        let correction = (left + right + above + below - 4 * center) / 8
        guard abs(correction) >= 0.001 else { return nil }
        return center + max(-0.005, min(0.005, correction))
    }

    /// The color edge can refine a silhouette only between a supported foreground
    /// and measured background. Keep optical depth and limit the lateral correction.
    private static func refinedContour(x: Int, y: Int, sample: Sample, coverage: Coverage,
                                       confidence: BeamPixelPlane, photo: BeamCameraPixels) -> SIMD2<Float>? {
        let w = coverage.columns
        let step = coverage.step
        let z = sample.depth
        guard (0.30...4).contains(z) else { return nil }
        let pitch = Float(step) / SIMD2<Float>(coverage.geometry.depthSize)
        let near = max(0.012, 0.012 * z)
        let gap = max(0.06, 0.035 * z)

        func trustedDepth(_ x: Int, _ y: Int) -> Float {
            let level = confidence.row(y * step).load(fromByteOffset: x * step, as: UInt8.self)
            return level >= 2 ? coverage.depths[y * w + x] : .nan
        }

        guard trustedDepth(x, y).isFinite else { return nil }
        var refined: SIMD2<Float>?
        for d in [SIMD2(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1)] {
            let across = SIMD2(-d.y, d.x)
            guard abs(trustedDepth(x - d.x, y - d.y) - z) <= near else { continue }
            let p = SIMD2(x, y)
            let bg = trustedDepth(x + d.x, y + d.y)
            let unmeasuredBackground = !bg.isFinite
            let sideA = p &+ across, sideB = p &- across
            guard abs(trustedDepth(sideA.x, sideA.y) - z) <= near,
                  abs(trustedDepth(sideB.x, sideB.y) - z) <= near else { continue }
            let backgroundA = trustedDepth(sideA.x + d.x, sideA.y + d.y)
            let backgroundB = trustedDepth(sideB.x + d.x, sideB.y + d.y)
            if unmeasuredBackground {
                guard !backgroundA.isFinite, !backgroundB.isFinite else { continue }
            } else {
                let tolerance = max(0.025, 0.02 * bg)
                guard bg - z > gap, abs(backgroundA - bg) <= tolerance,
                      abs(backgroundB - bg) <= tolerance else { continue }
            }
            let direction = SIMD2<Float>(d) * pitch
            let tangent = SIMD2<Float>(across) * pitch * 0.7
            guard let center = photo.strongColorEdge(from: sample.uv, across: direction) else { continue }
            let sides = [photo.strongColorEdge(from: sample.uv - tangent, across: direction),
                         photo.strongColorEdge(from: sample.uv + tangent, across: direction)].compactMap { $0 }
            guard sides.count >= (unmeasuredBackground ? 2 : 1),
                  sides.allSatisfy({ abs($0 - center) <= (unmeasuredBackground ? 0.14 : 0.19) }) else { continue }
            // At a corner the two 1D contours do not establish a unique adjustment.
            if refined != nil { return nil }
            let focal = coverage.geometry.intrinsics
            let ray = direction * SIMD2<Float>(coverage.geometry.imageSize) / SIMD2(focal[0].x, focal[1].y)
            let pitchMeters = z * simd_length(ray)
            guard pitchMeters.isFinite, pitchMeters > 0 else { continue }
            let limit: Float = unmeasuredBackground ? 0.48 : 0.75
            let offset = min(sides.reduce(center, +) / Float(sides.count + 1), limit, 0.012 / pitchMeters)
            refined = sample.uv + direction * offset
        }
        return refined
    }

    private static func readGeometry(_ depth: BeamDepthPixels, geometry: BeamLiDARGeometry, filter: BeamDepthFilter,
                                     recordPlanar: Bool, walls: BeamMultiviewPlanes.Projection?,
                                     isCancelled: () -> Bool) -> (samples: [Sample?], coverage: Coverage)? {
        // Bound per-frame memory independently of camera image resolution.
        let step = samplingStep(width: depth.width, height: depth.height)
        let w = (depth.width + step - 1) / step, h = (depth.height + step - 1) / step
        guard w >= 2, h >= 2 else { return nil }
        var samples = [Sample?](repeating: nil, count: w * h)
        var coverage = Coverage(toCamera: geometry.cameraToWorld.inverse, geometry: geometry, step: step, columns: w, rows: h,
                                depths: Array(repeating: .nan, count: w*h), faces: Array(repeating: 0, count: w*h),
                                planarFaces: Array(repeating: 0, count: recordPlanar ? w*h : 0))
        for y in 0..<h {
            if isCancelled() { return nil }
            let sy = y * step
            let depths = depth.samples.row(sy)
            let confidence = depth.confidence?.row(sy)
            for x in 0..<w {
                let sx = x * step
                let z = depths.loadUnaligned(fromByteOffset: sx * MemoryLayout<Float>.size, as: Float.self)
                guard filter.accepts(z, confidence: confidence?.load(fromByteOffset: sx, as: UInt8.self)),
                      let p = geometry.worldPoint(x: sx, y: sy, depth: z),
                      p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
                let index = y * w + x
                // Leave the silhouette and depth discontinuities at their original measured coordinates.
                let corrected = walls?.projected(p, depth: z, at: index)
                samples[index] = Sample(position: corrected?.position ?? p, uv: geometry.imageUV(x: sx, y: sy),
                                        depth: corrected?.depth ?? z)
                coverage.depths[index] = corrected?.depth ?? z
            }
        }

        return (samples, coverage)
    }

    private static func patchCorners(_ samples: [Sample?], origin: Int, columns: Int) -> [SIMD3<Float>] {
        let lower = origin + patchSpan * columns
        return [origin, lower, lower + patchSpan, origin + patchSpan].compactMap { samples[$0]?.position }
    }

    private static func wallFootprints(_ walls: BeamMultiviewPlanes.Projection, samples: [Sample?],
                                       surface: BeamGlobalPlanarSurface) throws -> [Int: BeamGlobalPlanarSurface.Footprint] {
        var footprints: [Int: BeamGlobalPlanarSurface.Footprint] = [:]
        for (index, sample) in samples.enumerated() {
            guard let p = sample?.position, let wall = walls.plane(at: index), simd_length(p) < 100_000 else { continue }
            if var region = footprints[wall.group] {
                let xy = region.plane.project(p)
                region.low = simd_min(region.low, xy)
                region.high = simd_max(region.high, xy)
                footprints[wall.group] = region
            } else {
                footprints[wall.group] = try surface.footprint(for: wall, point: p)
            }
        }
        return footprints
    }

    private static func collectPlanarObservations(in surface: BeamGlobalPlanarSurface, frame: Int,
                                                  color: BeamCameraPixels, depth: BeamDepthPixels,
                                                  geometry: BeamLiDARGeometry, filter: BeamDepthFilter, walls: BeamMultiviewPlanes.Projection?,
                                                  isCancelled: () -> Bool) throws {
        guard let data = readGeometry(depth, geometry: geometry, filter: filter, recordPlanar: false, walls: walls,
                                      isCancelled: isCancelled) else { return }
        let coverage = data.coverage
        let w = coverage.columns, h = coverage.rows
        if let walls {
            let footprints = try wallFootprints(walls, samples: data.samples, surface: surface)
            for (group, footprint) in footprints.sorted(by: { $0.key < $1.key }) {
                try surface.observe(footprint, frame: frame) { points, normal in
                    if isCancelled() { throw CancellationError() }
                    return textureQuality(for: points, normal: normal, coverage: coverage, color: color,
                                          depth: depth, filter: filter,
                                          preferSharpTextures: surface.preferSharpTextures,
                                          allowed: { walls.plane(at: $0)?.group == group })
                }
            }
        }
        guard w >= patchSpan + 5, h >= patchSpan + 5 else { return }
        for y in stride(from: 2, to: h - patchSpan - 2, by: patchSpan) {
            if isCancelled() { throw CancellationError() }
            for x in stride(from: 2, to: w - patchSpan - 2, by: patchSpan) {
                let origin = y * w + x
                if let walls, (y...y + patchSpan).contains(where: { row in
                    (x...x + patchSpan).contains { column in walls.plane(at: row * w + column) != nil }
                }) { continue }
                let corners = patchCorners(data.samples, origin: origin, columns: w)
                guard corners.count == 4, let plane = PlanarTriangle(corners[0], corners[1], corners[3]) else { continue }
                // Include a two-sample margin to keep discontinuities and tiny objects in detail.
                let flat = (y - 2...y + patchSpan + 2).allSatisfy { row in
                    (x - 2...x + patchSpan + 2).allSatisfy { column in
                        guard let sample = data.samples[row * w + column] else { return false }
                        return plane.isNear(sample.position, tolerance: 0.002)
                    }
                }
                guard flat else { continue }
                try surface.observe(frame: frame, origin: origin, corners: corners, normal: plane.normal) { points, normal in
                    textureQuality(for: points, normal: normal, coverage: coverage, color: color,
                                   depth: depth, filter: filter,
                                   preferSharpTextures: surface.preferSharpTextures)
                }
            }
        }
    }

    private static func projectedSample(_ position: SIMD3<Float>, coverage: Coverage) -> Sample? {
        guard let (coord, depth) = coverage.projectedGridPoint(position),
              coord.x.isFinite, coord.y.isFinite else { return nil }
        let uv = (coord * Float(coverage.step) + SIMD2(repeating: 0.5)) / SIMD2<Float>(coverage.geometry.depthSize)
        return Sample(position: position, uv: uv, depth: depth)
    }

    private static func textureQuality(for points: [SIMD3<Float>], normal: SIMD3<Float>,
                                       coverage: Coverage, color: BeamCameraPixels,
                                       depth: BeamDepthPixels, filter: BeamDepthFilter, preferSharpTextures: Bool,
                                       allowed: ((Int) -> Bool)? = nil) -> BeamGlobalPlanarSurface.TextureRank? {
        let center = points.reduce(.zero, +) / 4
        let camera = coverage.geometry.cameraToWorld.columns.3
        let direction = SIMD3(camera.x, camera.y, camera.z) - center
        let facing = simd_dot(normal, direction) / simd_length(direction)
        guard facing > 0.4 else { return nil }

        let projected = points.compactMap { coverage.projectedGridPoint($0)?.0 }
        guard projected.count == 4 else { return nil }
        let minimum = projected.reduce(projected[0], simd_min)
        let maximum = projected.reduce(projected[0], simd_max)
        guard minimum.x >= 0, minimum.y >= 0, maximum.x <= Float(coverage.columns - 1),
              maximum.y <= Float(coverage.rows - 1) else { return nil }
        let x0 = Int(floor(minimum.x)), y0 = Int(floor(minimum.y))
        let x1 = Int(ceil(maximum.x)), y1 = Int(ceil(maximum.y))
        // Check every measured sample in the projected bounding box, including
        // occluders smaller than a tile. The box is conservative at oblique angles.
        var maxResidual: Float = 0
        for y in y0...y1 {
            for x in x0...x1 {
                let index = y * coverage.columns + x
                guard allowed?(index) != false else { return nil }
                let z = coverage.depths[index]
                guard let measured = coverage.geometry.worldPoint(x: x * coverage.step, y: y * coverage.step,
                                                                  depth: z) else { return nil }
                let residual = abs(simd_dot(normal, measured - points[0]))
                guard residual <= PlanarTriangle.tolerance else { return nil }
                maxResidual = max(maxResidual, residual)
            }
        }

        guard let sample = projectedSample(center, coverage: coverage),
              sample.uv.x >= 0, sample.uv.x < 1, sample.uv.y >= 0, sample.uv.y < 1 else { return nil }
        let x = Int(sample.uv.x * Float(color.width)), y = Int(sample.uv.y * Float(color.height))
        var laplacian = 0, strongEdges = 0, clipped = 0
        if x >= 3, y >= 3, x + 3 < color.width, y + 3 < color.height {
            for dy in -2...2 {
                let before = color.luma.row(y + dy - 1)
                let row = color.luma.row(y + dy)
                let after = color.luma.row(y + dy + 1)
                for dx in -2...2 {
                    let i = x + dx
                    let pixel = Int(row.load(fromByteOffset: i, as: UInt8.self))
                    let horizontal = Int(row.load(fromByteOffset: i - 1, as: UInt8.self))
                        + Int(row.load(fromByteOffset: i + 1, as: UInt8.self))
                    let vertical = Int(before.load(fromByteOffset: i, as: UInt8.self))
                        + Int(after.load(fromByteOffset: i, as: UInt8.self))
                    laplacian += abs(4 * pixel - horizontal - vertical)
                    if preferSharpTextures {
                        if pixel <= 8 || pixel >= 247 { clipped += 1 }
                        let dx = Int(row.load(fromByteOffset: i + 1, as: UInt8.self)) - pixel
                        let dy = Int(after.load(fromByteOffset: i, as: UInt8.self)) - pixel
                        if max(abs(dx), abs(dy)) >= 48 { strongEdges += 1 }
                    }
                }
            }
        }
        let sharpness = min(1, Float(laplacian) / 1200)
        let density = 1 / (1 + 0.15 * sample.depth * sample.depth)
        let original = facing * density * (1 + 0.3 * sharpness) / (1 + 40 * maxResidual)
        guard preferSharpTextures else { return .init(original: original, detail: 0) }
        if coverage.step > 1 {
            // A sharp foreground edge can fall between the regular mesh samples.
            // Check the omitted sensor pixels before borrowing any texture.
            let step = coverage.step
            for y in (y0 * step)...(y1 * step) {
                let samples = depth.samples.row(y), confidence = depth.confidence?.row(y)
                for x in (x0 * step)...(x1 * step) {
                    if y.isMultiple(of: step) && x.isMultiple(of: step) { continue }
                    let z = samples.loadUnaligned(fromByteOffset: x * MemoryLayout<Float>.stride, as: Float.self)
                    guard filter.accepts(z, confidence: confidence?.load(fromByteOffset: x, as: UInt8.self)),
                          let measured = coverage.geometry.worldPoint(x: x, y: y, depth: z),
                          abs(simd_dot(normal, measured - points[0])) <= PlanarTriangle.tolerance else {
                        return .init(original: original, detail: 0)
                    }
                }
            }
        }
        // Experimental only. Reward high-contrast strokes without rewarding
        // saturation. Score neighboring support together on multiview planes.
        let detail = min(1, Float(strongEdges) / 5)
        let saturation = min(1, Float(clipped) / 8)
        let preferred = facing * density * (1 + 4 * detail) * (1 - 0.95 * saturation) / (1 + 40 * maxResidual)
        return .init(original: original, detail: preferred)
    }

    private static func stageDetailOutsideTiles(_ samples: [Sample], patch: BeamGlobalPlanarSurface.Patch,
                                                coverage: Coverage, frame: Int, in surface: BeamGlobalPlanarSurface,
                                                append: (SIMD3<Float>) -> Int) throws -> Bool {
        let plane = patch.plane
        let normal = simd_cross(samples[1].position - samples[0].position, samples[2].position - samples[0].position)
        guard simd_dot(normal, plane.normal) > 0,
              samples.allSatisfy({
                  abs(simd_dot(plane.normal, $0.position) - plane.distance) <= PlanarTriangle.tolerance
              }) else {
            return false
        }
        let points = samples.map { plane.project($0.position) }
        let minimum = points.reduce(points[0], simd_min)
        let maximum = points.reduce(points[0], simd_max)
        let x0 = Int(floor(minimum.x)), x1 = Int(ceil(maximum.x))
        let y0 = Int(floor(minimum.y)), y1 = Int(ceil(maximum.y))
        guard x0 < x1, y0 < y1 else { return false }
        func covered(_ x: Int, _ y: Int) -> Bool { patch.tiles.contains(.init(x: x, y: y)) }
        if x1 - x0 == 1, y1 - y0 == 1 {
            if covered(x0, y0) { return true }
            if points.allSatisfy({ p in
                abs(p.x - p.x.rounded()) > 0.0001 && abs(p.y - p.y.rounded()) > 0.0001
            }) { return false }
        }
        let needsClipping = (y0..<y1).contains { y in
            (x0..<x1).contains { x in
                covered(x, y) || covered(x - 1, y) || covered(x + 1, y)
                    || covered(x, y - 1) || covered(x, y + 1)
            }
        }
        guard needsClipping else { return false }

        struct Vertex {
            var point: SIMD2<Float>
            var position: SIMD3<Float>
        }
        let polygon = zip(points, samples).map { Vertex(point: $0.0, position: $0.1.position) }
        func cut(_ vertices: [Vertex], axis: Int, boundary: Float, sign: Float) -> [Vertex] {
            guard var previous = vertices.last else { return [] }
            var result: [Vertex] = []
            var last = (previous.point[axis] - boundary) * sign
            for vertex in vertices {
                let distance = (vertex.point[axis] - boundary) * sign
                if (last < 0 && distance > 0) || (last > 0 && distance < 0) {
                    let t = last / (last - distance)
                    var clipped = previous.point + (vertex.point - previous.point) * t
                    clipped[axis] = boundary
                    let measured = previous.position + (vertex.position - previous.position) * t
                    result.append(Vertex(point: clipped, position: measured))
                }
                if distance >= 0 { result.append(vertex) }
                previous = vertex
                last = distance
            }
            return result
        }

        for y in y0..<y1 {
            for x in x0..<x1 where !covered(x, y) {
                let left = covered(x - 1, y), right = covered(x + 1, y)
                let bottom = covered(x, y - 1), top = covered(x, y + 1)
                func seamAxes(_ point: SIMD2<Float>) -> (horizontal: Bool, vertical: Bool) {
                    ((bottom && point.y == Float(y)) || (top && point.y == Float(y + 1)),
                     (left && point.x == Float(x)) || (right && point.x == Float(x + 1)))
                }

                var clipped = cut(polygon, axis: 0, boundary: Float(x), sign: 1)
                clipped = cut(clipped, axis: 0, boundary: Float(x + 1), sign: -1)
                clipped = cut(clipped, axis: 1, boundary: Float(y), sign: 1)
                clipped = cut(clipped, axis: 1, boundary: Float(y + 1), sign: -1)
                var part: [Vertex] = []
                for var vertex in clipped {
                    let axes = seamAxes(vertex.point)
                    if axes.horizontal || axes.vertical {
                        vertex.point = surface.canonicalSeam(vertex.point)
                        vertex.position = plane.position(vertex.point)
                    }
                    if part.last?.point != vertex.point { part.append(vertex) }
                }
                if part.count > 1, part.last?.point == part.first?.point { part.removeLast() }
                guard part.count >= 3 else { continue }
                let a = part[0].point
                let twiceArea = (1..<(part.count - 1)).reduce(Float(0)) { area, i in
                    let b = part[i].point - a, c = part[i+1].point - a
                    return area + b.x * c.y - b.y * c.x
                }
                guard twiceArea > 0 else { continue }

                var vertices: [BeamGlobalPlanarSurface.FragmentVertex] = []
                var edges: [Int?] = []
                for i in part.indices {
                    let a = part[i], b = part[(i + 1) % part.count]
                    let axes = seamAxes(a.point)
                    let index = axes.horizontal || axes.vertical
                        ? try surface.registerSeam(a.point, on: plane, append: append) : nil
                    guard let sample = projectedSample(a.position, coverage: coverage) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    vertices.append(.init(position: a.position, uv: sample.uv, point: a.point, seam: index))
                    if axes.horizontal && a.point.y == b.point.y {
                        edges.append(0)
                    } else if axes.vertical && a.point.x == b.point.x {
                        edges.append(1)
                    } else {
                        edges.append(nil)
                    }
                }
                try surface.stage(.init(vertices: vertices, edges: edges, normal: plane.normal), frame: frame, plane: plane.id)
            }
        }
        return true
    }

    /// Replace the interior of a fully measured planar patch with a fan. Keep every
    /// boundary vertex so neighboring patches, openings and detailed cells share edges.
    private static func forEachPlanarPatch(samples: [Sample?], coverage: Coverage,
                                          isCancelled: () -> Bool,
                                          _ emit: ([Int], Int, Int, Int) -> Void) throws {
        let strideLength = patchSpan
        let columns = coverage.columns, rows = coverage.rows
        guard columns > strideLength + 2, rows > strideLength + 2 else { return }
        let camera = coverage.geometry.cameraToWorld.columns.3
        let cameraOrigin = SIMD3(camera.x, camera.y, camera.z)
        for y in stride(from: 2, to: rows - strideLength, by: strideLength) {
            if isCancelled() { throw CancellationError() }
            for x in stride(from: 2, to: columns - strideLength, by: strideLength) {
                let origin = y * columns + x
                // Eligibility already accounts for missing samples, discontinuities and
                // overlap removal. Every cell in the patch must have both faces.
                let fullyMeasured = (0..<strideLength).allSatisfy { row in
                    (0..<strideLength).allSatisfy { column in
                        coverage.planarFaces[origin + row * columns + column] == 3
                    }
                }
                guard fullyMeasured else { continue }
                let bottomLeft = origin + strideLength * columns
                let topRight = origin + strideLength
                let bottomRight = bottomLeft + strideLength
                let center = origin + (strideLength / 2) * (columns + 1)
                guard let plane = PlanarTriangle(samples[origin]!.position, samples[bottomLeft]!.position,
                                                 samples[topRight]!.position) else { continue }
                let viewDirection = cameraOrigin - samples[center]!.position
                guard simd_dot(plane.normal, viewDirection) > 0.4 * simd_length(viewDirection) else { continue }
                let flat = (0...strideLength).allSatisfy { row in
                    (0...strideLength).allSatisfy { column in
                        plane.isNear(samples[origin + row * columns + column]!.position, tolerance: 0.002)
                    }
                }
                guard flat else { continue }

                var perimeter: [Int] = []
                perimeter.reserveCapacity(4 * strideLength)
                for offset in 0..<strideLength { perimeter.append(origin + offset * columns) }
                for offset in 0..<strideLength { perimeter.append(bottomLeft + offset) }
                for offset in 0..<strideLength { perimeter.append(bottomRight - offset * columns) }
                for offset in 0..<strideLength { perimeter.append(topRight - offset) }
                let centerPoint = samples[center]!.position
                let consistentWinding = perimeter.indices.allSatisfy { i in
                    let a = samples[perimeter[i]]!.position - centerPoint
                    let b = samples[perimeter[(i + 1) % perimeter.count]]!.position - centerPoint
                    return simd_dot(plane.normal, simd_cross(a, b)) > 0
                }
                guard consistentWinding else { continue }
                emit(perimeter, center, origin, strideLength)
            }
        }
    }

    private static func writeTexture(_ frame: BeamScanStore.Frame, adjustment: BeamTextureExposure.Adjustment, filter: BeamDepthFilter,
                                     using context: CIContext, to url: URL) throws {
        let camera = try frame.cameraImage()
        var support: CIImage?
        if adjustment.field != nil {
            support = frame.withPixels { _, depth in
                BeamTextureGainField.measuredSupport(depth: depth, filter: filter, extent: camera.extent)
            }
        }
        let image = BeamTextureExposure.adjustedImage(camera, adjustment: adjustment, support: support)
        try context.writeJPEGRepresentation(of: image, to: url,
                                            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}
