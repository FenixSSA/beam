// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

@main
enum IndexedViewTests {
    static let width = 320, height = 220
    static let scale: Float = 1 / 128
    static let headroom = 20 * 1024 * 1024
    static let geometryBudget = headroom / 5

    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let url = root.appendingPathComponent("grid.zip")
        let expected = try makeModel(in: root, archive: url)
        let device = MTLCreateSystemDefaultDevice()!
        let model = try BeamNativeModel.read(url, device: device, availableBytes: headroom, isCancelled: { false })
        print("Metric wall with an opening, 4 MiB geometry budget. Displayed \(model.displayedTriangleCount)/\(model.fullTriangleCount) faces")
        guard model.fullTriangleCount == expected.count, model.displayedTriangleCount == expected.count else {
            throw constraint("The ordinary measured view skipped faces and exposed gaps in the wall")
        }

        var next = 0, bytes = 0
        for surface in model.scene.surfaces {
            let indexBuffer = surface.triangles!
            bytes += surface.vertices.length + indexBuffer.length
            let positions = surface.vertices.contents().bindMemory(to: BeamTexturedVertex.self, capacity: surface.vertexCount)
            let indices = indexBuffer.contents().bindMemory(to: UInt32.self, capacity: surface.indexCount)
            for face in 0..<surface.indexCount / 3 {
                let test = expected[next]
                for corner in 0..<3 {
                    let index = Int(indices[face * 3 + corner])
                    precondition(index < surface.vertexCount)
                    let actual = positions[index]
                    let reference = test[corners: corner]
                    guard actual.position == reference.position, actual.uv == reference.uv else {
                        throw constraint("Vertex coordinates, winding, or UV changed at face \(next)")
                    }
                }
                next += 1
            }
        }
        guard next == expected.count, bytes <= geometryBudget else {
            throw constraint("Full view exceeded its geometry budget")
        }
        print("All positions, texture coordinates and face winding match the source. \(bytes) geometry bytes.")
        if CommandLine.arguments.count > 1 {
            let shader = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
            try verifyRuler(model, device: device, shader: shader)
        }
    }

    private struct Face {
        let indices: SIMD3<Int>
        var differentTextureCoordinates = false

        subscript(corners index: Int) -> BeamTexturedVertex {
            let vertex = indices[index] - 1
            let x = Float(vertex % (width + 1)), y = Float(vertex / (width + 1))
            let uv = differentTextureCoordinates ? SIMD2<Float>(0.25, 0.75) : SIMD2(x / 512, 1 - y / 256)
            return BeamTexturedVertex(position: SIMD4(x * scale, y * scale, -2, 1), uv: uv)
        }
    }

    private static func makeModel(in root: URL, archive: URL) throws -> [Face] {
        let obj = root.appendingPathComponent("mesh.obj")
        let mtl = root.appendingPathComponent("mesh.mtl")
        let jpg = root.appendingPathComponent("color.jpg")
        let second = root.appendingPathComponent("second.jpg")
        var text = "mtllib mesh.mtl\n"
        for y in 0...height {
            for x in 0...width { text += "v \(Float(x)*scale) \(Float(y)*scale) -2\n" }
        }
        for y in 0...height {
            for x in 0...width { text += "vt \(Float(x)/512) \(Float(y)/256)\n" }
        }
        text += "vt 0.25 0.25\nvn 0 0 1\nvn 0 0 -1\nusemtl wall\n"
        var faces: [Face] = []
        for y in 0..<height {
            for x in 0..<width {
                if (117..<188).contains(x), (74..<148).contains(y) { continue }
                let i = y * (width + 1) + x + 1
                let right = i + 1, above = i + width + 1
                let a = SIMD3(i, right, above)
                let b = SIMD3(right, above + 1, above)
                for face in [a,b] {
                    text += "f \(face.x)/\(face.x)/1 \(face.y)/\(face.y)/1 \(face.z)/\(face.z)/1\n"
                    faces.append(Face(indices: face))
                }
            }
        }
        let totalVertices = (width + 1) * (height + 1)
        let otherCoordinate = totalVertices + 1
        text += "usemtl other\n"
        // Negative OBJ indices, different UV at the same positions, and opposite winding.
        let opposite = SIMD3(1, width + 2, 2)
        let a = opposite.x - totalVertices - 1, b = opposite.y - totalVertices - 1, c = opposite.z - totalVertices - 1
        text += "f \(a)/\(otherCoordinate)/-1 \(b)/\(otherCoordinate)/-1 \(c)/\(otherCoordinate)/-1\n"
        faces.append(Face(indices: opposite, differentTextureCoordinates: true))
        try Data(text.utf8).write(to: obj)
        try Data("newmtl wall\nmap_Kd color.jpg\nnewmtl other\nmap_Kd second.jpg\n".utf8).write(to: mtl)
        try jpeg(jpg, red: 0.2)
        try jpeg(second, red: 0.8)
        try BeamZIP.write([obj,mtl,jpg,second], to: archive, isCancelled: { false })
        return faces
    }

    private static func jpeg(_ path: URL, red: CGFloat) throws {
        let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: red, green: 0.42, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let writer = CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(writer) else { throw constraint("Could not write test JPEG") }
    }

    private static func verifyRuler(_ model: BeamNativeModel.ViewModel, device: MTLDevice, shader: String) throws {
        let renderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm,
                                                        library: device.makeLibrary(source: shader, options: nil))
        let queue = device.makeCommandQueue()!
        let w = Float(width)*scale, h = Float(height)*scale
        let projection = simd_float4x4(columns: (SIMD4(2/w,0,0,0), SIMD4(0,2/h,0,0), SIMD4(0,0,-0.25,0), SIMD4(-1,-1,0,1)))
        let frame = BeamMetalFrame(projection: projection, view: matrix_identity_float4x4, viewZ: SIMD3(0,0,1))
        let viewport = SIMD2<Float>(1024, 768)
        func picked(_ x: Float, _ y: Float) throws -> SIMD3<Float>? {
            let at = SIMD2(x/w, 1-y/h)
            let command = queue.makeCommandBuffer()!
            guard let target = renderer.encodePick(scene: model.scene, frame: frame, options: BeamMetalViewOptions(mode: 2),
                                                     at: at, viewport: viewport, commandBuffer: command) else {
                throw constraint("Native renderer did not encode the depth pick")
            }
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw constraint("Native Metal pick did not complete") }
            return BeamMetalSavedSceneRenderer.pickedPosition(from: target, at: at, viewport: viewport, frame: frame)
        }
        let first = try picked(0.3,0.36)
        let last = try picked(1.3,0.36)
        let opening = try picked(1.2,0.86)
        guard let a = first, let b = last, abs(simd_distance(a,b)-1) < 1e-5,
              abs(a.z + 2)<1e-5, abs(b.z + 2)<1e-5, opening == nil else {
            throw constraint("The ruler missed the one-meter span, changed its depth, or hit the opening")
        }
        print("Native Metal depth picks retain the one-meter metric distance and the genuine opening.")
    }

    private static func constraint(_ reason: String) -> NSError {
        NSError(domain:"IndexedViewTests",code:1,userInfo:[NSLocalizedDescriptionKey:reason])
    }
}
