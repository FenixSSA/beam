// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import AppKit
import ModelIO
import SceneKit.ModelIO
import simd

// Run on macOS against the extracted mesh.obj exported from make_ruler_scan.py.
@main
enum BeamReferenceOBJRenderTests {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard (2...3).contains(arguments.count) else {
            throw failure("Usage: BeamReferenceOBJRenderTests mesh.obj [render.png]")
        }
        let asset = MDLAsset(url: URL(fileURLWithPath: arguments[1]))
        let bounds = asset.boundingBox
        guard abs(bounds.minBounds.z + 2) < 0.001, abs(bounds.maxBounds.z + 2) < 0.001 else {
            throw failure("Expected the reference wall two meters in front of the camera.")
        }
        asset.loadTextures()
        let scene = SCNScene(mdlAsset: asset)
        scene.rootNode.enumerateChildNodes { node, _ in
            // Keep the imported textures, UVs and material bindings, with uniform lighting.
            node.geometry?.materials.forEach { $0.lightingModel = .constant }
        }
        guard let device = MTLCreateSystemDefaultDevice() else { throw failure("Metal device unavailable.") }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1
        camera.camera?.zNear = 0.1
        camera.camera?.zFar = 8
        scene.rootNode.addChildNode(camera)
        scene.background.contents = NSColor.black
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let size = NSSize(width: 640, height: 480)
        let snapshot = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .none)
        guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw failure("The independent viewer produced no image.")
        }
        if arguments.count == 3 {
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw failure("Could not encode screenshot.")
            }
            try png.write(to: URL(fileURLWithPath: arguments[2]))
        }

        let origin = renderer.projectPoint(SCNVector3(0, 0, -2))
        let unit = renderer.projectPoint(SCNVector3(1, 1, -2))
        let scale = SIMD2<Double>(Double(unit.x - origin.x), Double(unit.y - origin.y))
        guard scale.x > 0, scale.y > 0 else { throw failure("Unexpected scene camera projection.") }
        let centers = try colorCenters(in: image)
        let targets = [SIMD2<Double>(-0.5, 0.25), SIMD2(0.5, 0.25), SIMD2(-0.5, -0.25)]
        let measured = centers.map { point in
            SIMD2(point.x / Double(image.width) * size.width - Double(origin.x),
                  (1 - point.y / Double(image.height)) * size.height - Double(origin.y)) / scale
        }
        for (observed, expected) in zip(measured, targets) {
            guard simd_distance(observed, expected) < 0.01 else {
                throw failure("Texture target at " + String(describing: observed) + " instead of " + String(describing: expected))
            }
        }
        print(String(format: "Rendered OBJ target spacing: horizontal %.4f m, vertical %.4f m",
                     simd_distance(measured[0], measured[1]), simd_distance(measured[0], measured[2])))
    }

    private static func colorCenters(in image: CGImage) throws -> [SIMD2<Double>] {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return try pixels.withUnsafeMutableBytes { raw in
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else {
                throw failure("Could not read the rendered pixels.")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var sums = Array(repeating: SIMD2<Double>.zero, count: 3)
            var counts = [0, 0, 0]
            for pixel in 0..<(width * height) {
                let i = pixel * 4
                for channel in 0..<3 where raw[i + channel] > 180 &&
                    raw[i + (channel + 1) % 3] < 80 && raw[i + (channel + 2) % 3] < 80 {
                    sums[channel] += SIMD2(Double(pixel % width) + 0.5, Double(pixel / width) + 0.5)
                    counts[channel] += 1
                }
            }
            guard counts.allSatisfy({ $0 > 100 }) else { throw failure("Missing colored target in rendered OBJ.") }
            return zip(sums, counts).map { $0 / Double($1) }
        }
    }

    private static func failure(_ description: String) -> NSError {
        NSError(domain: "BeamReferenceOBJRenderTests", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
