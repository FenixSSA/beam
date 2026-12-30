// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import simd

/// Optional measured outlines kept separate from the saved mesh.
struct BeamSavedContours {
    private static let maximumBytes = 8 * 1024 * 1024
    private static let maximumSegments = 9_000
    private static let maximumHoleSegments = 2_000
    private static let maximumJunctionSegments = 1_000

    let marks: [BeamMetalMark]
    let isReduced: Bool

    static func load(from url: URL, isCancelled: () -> Bool = { false }) -> BeamSavedContours? {
        try? autoreleasepool {
            try read(url, isCancelled: isCancelled)
        }
    }

    private static func read(_ url: URL, isCancelled: () -> Bool) throws -> BeamSavedContours {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink == false,
              let size = properties.fileSize, (1...maximumBytes).contains(size) else { throw InvalidSidecar.data }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        data.reserveCapacity(size)
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            if isCancelled() { throw CancellationError() }
            guard chunk.count <= maximumBytes - data.count else { throw InvalidSidecar.data }
            data.append(chunk)
        }
        guard data.count == size else { throw InvalidSidecar.data }
        if isCancelled() { throw CancellationError() }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1 else { throw InvalidSidecar.data }
        return try makeOverlay(document, isCancelled: isCancelled)
    }

    private static func makeOverlay(_ document: Document, isCancelled: () -> Bool) throws -> BeamSavedContours {
        var ids: Set<Int64> = []
        for plane in document.planes {
            if isCancelled() { throw CancellationError() }
            guard plane.id > 0, ids.insert(plane.id).inserted,
                  abs(simd_length_squared(plane.normal.value) - 1) < 0.01,
                  plane.distance.isFinite else { throw InvalidSidecar.data }
        }

        var junctions: [SIMD4<Float>] = []
        var reduced = false
        for segment in document.junctions {
            if isCancelled() { throw CancellationError() }
            guard segment.planes.count == 2,
                  segment.planes[0] != segment.planes[1],
                  segment.planes.allSatisfy(ids.contains),
                  segment.start.value != segment.end.value else { throw InvalidSidecar.data }
            if junctions.count / 2 < maximumJunctionSegments {
                junctions.append(world(segment.start.value))
                junctions.append(world(segment.end.value))
            } else {
                reduced = true
            }
        }

        var outer: [SIMD4<Float>] = []
        var holes: [SIMD4<Float>] = []
        for hole in [true, false] {
            for plane in document.planes {
                for contour in plane.contours where contour.hole == hole {
                    if isCancelled() { throw CancellationError() }
                    let remaining = maximumSegments - (junctions.count + outer.count + holes.count) / 2
                    let available = hole ? min(maximumHoleSegments - holes.count / 2, remaining) : remaining
                    let ring = try simplifiedRing(contour.vertices, limit: available, isCancelled: isCancelled)
                    guard let ring else { reduced = true; continue }
                    if hole {
                        appendLines(ring, to: &holes)
                    } else {
                        appendLines(ring, to: &outer)
                    }
                }
            }
        }
        let batches: [([SIMD4<Float>], SIMD4<Float>)] = [
            (outer, SIMD4(0.35, 0.88, 1, 1)),
            (holes, SIMD4(1, 0.47, 0.71, 1)),
            (junctions, SIMD4(0.96, 0.90, 0.53, 1))
        ]
        return BeamSavedContours(marks: batches.compactMap { vertices, color in
            vertices.isEmpty ? nil : BeamMetalMark(vertices: vertices, color: color, isLine: true)
        }, isReduced: reduced)
    }

    /// A contour is an all-or-nothing display unit. Dropping arbitrary vertices
    /// would close a missing stretch with a line across measured open space.
    private static func simplifiedRing(_ vertices: [Coordinate], limit: Int,
                                       isCancelled: () -> Bool) throws -> [SIMD3<Float>]? {
        guard vertices.count >= 4, vertices.first?.value == vertices.last?.value else { throw InvalidSidecar.data }
        let count = vertices.count - 1
        var ring: [SIMD3<Float>] = []
        ring.reserveCapacity(min(count, limit))
        var turns = 0
        for i in 0..<count {
            if i.isMultiple(of: 256), isCancelled() { throw CancellationError() }
            let a = vertices[(i + count - 1) % count].value
            let b = vertices[i].value
            let c = vertices[(i + 1) % count].value
            let incoming = b - a, outgoing = c - b
            let scale = simd_length_squared(incoming) * simd_length_squared(outgoing)
            guard scale > 0 else { throw InvalidSidecar.data }
            let cross = simd_length_squared(simd_cross(incoming, outgoing))
            if simd_dot(incoming, outgoing) > 0, cross <= scale * 0.000001 { continue }
            turns += 1
            if ring.count < limit { ring.append(b) }
        }
        guard turns >= 3 else { throw InvalidSidecar.data }
        return turns <= limit ? ring : nil
    }

    private static func appendLines(_ ring: [SIMD3<Float>], to vertices: inout [SIMD4<Float>]) {
        for i in ring.indices {
            vertices.append(world(ring[i]))
            vertices.append(world(ring[(i + 1) % ring.count]))
        }
    }

    private static func world(_ point: SIMD3<Float>) -> SIMD4<Float> {
        SIMD4(point.x, point.y, point.z, 1)
    }

    private enum InvalidSidecar: Error {
        case data
    }

    private struct Document: Decodable {
        let version: Int
        let planes: [Plane]
        let junctions: [Junction]
    }

    private struct Plane: Decodable {
        let id: Int64
        let normal: Coordinate
        let distance: Float
        let contours: [Contour]
    }

    private struct Contour: Decodable {
        let vertices: [Coordinate]
        let hole: Bool
    }

    private struct Junction: Decodable {
        let planes: [Int64]
        let start: Coordinate
        let end: Coordinate
    }

    private struct Coordinate: Decodable {
        let value: SIMD3<Float>

        init(from decoder: Decoder) throws {
            var components = try decoder.unkeyedContainer()
            guard components.count == 3 else { throw InvalidSidecar.data }
            value = try SIMD3(components.decode(Float.self), components.decode(Float.self), components.decode(Float.self))
            guard abs(value.x) <= 200_000, abs(value.y) <= 200_000, abs(value.z) <= 200_000 else {
                throw InvalidSidecar.data
            }
        }
    }
}
