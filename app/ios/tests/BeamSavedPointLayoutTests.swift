// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation
import Metal
import simd

@main
enum BeamSavedPointLayoutTests {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2, "Pass BeamMetalPointCloud.metal")
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let source = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        let library = try device.makeLibrary(source: source, options: nil)
        let renderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm, library: library)
        let center = SIMD3<Float>(0.004, 0, 0.62)
        let side = SIMD3<Float>(-0.5, 0, 0.4)
        let points = [
            BeamMetalPoint(position: center, color: SIMD3(1, 0, 0)),
            BeamMetalPoint(position: SIMD3(0.012, 0, 0.30), color: SIMD3(0, 1, 0)),
            BeamMetalPoint(position: side, color: SIMD3(0, 0, 1)),
            BeamMetalPoint(position: SIMD3(2, 0, 0.4), color: SIMD3(repeating: 1))
        ]
        func buffer<T>(_ vertices: [T]) -> MTLBuffer {
            vertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)! }
        }
        let expanded = points.map { BeamSurfaceVertex(position: $0.position, color: $0.color, normal: .zero, uv: .zero) }
        func cloud(_ vertices: MTLBuffer, layout: BeamSurfaceVertexLayout) -> BeamMetalSurface {
            BeamMetalSurface(vertices: vertices, vertexCount: points.count, triangles: nil, indexCount: 0,
                             texture: nil, gains: SIMD3(repeating: 1), vertexLayout: layout)
        }

        let pointBuffer = buffer(points)
        precondition(BeamSurfaceVertexLayout.point.stride == 32 && pointBuffer.length == 32 * points.count)
        let reference = cloud(buffer(expanded), layout: .expanded)
        let measured = cloud(pointBuffer, layout: .point)
        let triangle = [SIMD4<Float>(0, -0.8, 0.8, 1), SIMD4(0.8, -0.8, 0.8, 1), SIMD4(0.4, 0.8, 0.8, 1)]
        let textured = BeamMetalSurface(
            vertices: buffer(triangle.map { BeamTexturedVertex(position: $0, uv: SIMD2(0.5, 0.5)) }),
            vertexCount: triangle.count, triangles: buffer([0, 1, 2] as [UInt32]), indexCount: 3,
            texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .textured)

        let viewport = SIMD2<Float>(64, 64)
        let perspective = simd_float4x4(columns: (
            SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0),
            SIMD4(0, 0, -100 / 99, -1), SIMD4(0, 0, -10 / 99, 0)
        ))
        func render(_ surface: BeamMetalSurface?, options: BeamMetalViewOptions = BeamMetalViewOptions(),
                    cloudOnly: Bool = false, projection: simd_float4x4 = matrix_identity_float4x4,
                    screenEffects: Bool = true) throws -> [UInt8] {
            let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 64, mipmapped: false)
            colorDescriptor.storageMode = .shared
            colorDescriptor.usage = .renderTarget
            let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 64, height: 64, mipmapped: false)
            depthDescriptor.storageMode = .private
            depthDescriptor.usage = .renderTarget
            let target = device.makeTexture(descriptor: colorDescriptor)!
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.depthAttachment.texture = device.makeTexture(descriptor: depthDescriptor)!
            pass.depthAttachment.clearDepth = 1
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare

            let command = queue.makeCommandBuffer()!
            var frame = BeamMetalFrame()
            frame.projection = projection
            frame.pointSize = cloudOnly ? 1 : 5
            let scene = BeamMetalScene(surfaces: surface.map { cloudOnly ? [$0] : [$0, textured] } ?? [])
            try renderer.encode(scene: scene, frame: frame, options: options, screenEffects: screenEffects,
                                pass: pass, commandBuffer: command)
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed)
            var color = [UInt8](repeating: 0, count: 64 * 64 * 4)
            target.getBytes(&color, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
            return color
        }

        let referencePixels = try render(reference)
        let pointPixels = try render(measured)
        let emptyPixels = try render(nil)
        precondition(pointPixels == referencePixels && pointPixels != emptyPixels,
                     "Both point layouts must produce the same pixels alongside textured geometry")

        func pick(_ location: SIMD2<Float>, from surface: BeamMetalSurface, shaded: Bool = false) -> SIMD3<Float>? {
            let frame = BeamMetalFrame()
            let scene = BeamMetalScene(surfaces: [surface])
            let command = queue.makeCommandBuffer()!
            let hit = renderer.encodePick(scene: scene, frame: frame, options: BeamMetalViewOptions(mode: 0, eyeDomeLighting: shaded),
                                          at: location, viewport: viewport, radius: 0, commandBuffer: command)!
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed)
            return BeamMetalSavedSceneRenderer.pickedPosition(from: hit, at: location, viewport: viewport, frame: frame)
        }
        for (location, expected) in [(SIMD2<Float>(0.5, 0.5), center), (SIMD2(0.25, 0.5), side)] {
            precondition(pick(location, from: measured) == expected && pick(location, from: reference) == expected,
                         "Both layouts must select the same measured XYZ")
        }
        let miss = SIMD2<Float>(0.1, 0.1)
        precondition(pick(miss, from: measured) == nil)
        func verifyShadingDoesNotChangePick() throws {
            let mixed = try render(measured, options: BeamMetalViewOptions(eyeDomeLighting: true))
            precondition(mixed == pointPixels, "Mesh rendering must ignore cloud shading")
            var fixture: [BeamMetalPoint] = []
            func point(_ x: Int, _ y: Int, _ z: Float) {
                let p = SIMD3((Float(x) + 0.5) / 32 - 1, 1 - (Float(y) + 0.5) / 32, z)
                fixture.append(BeamMetalPoint(position: p, color: SIMD3(repeating: 0.8)))
            }
            for y in 6...28 {
                for x in 6...28 {
                    if (10...13).contains(x) && (14...17).contains(y) { continue }
                    point(x, y, x < 18 ? 0.2 : 0.7)
                }
            }
            for y in 19...57 { for x in 45...50 { point(x, y, 0.75) } }
            for y in 31...37 { for x in 38...60 { point(x, y, 0.25) } }
            // A single empty pixel must separate the two layers without a halo.
            for y in 42...52 { point(10, y, 0.2); point(12, y, 0.8) }
            let storage = buffer(fixture)
            let original = Data(bytes: storage.contents(), count: storage.length)
            let surface = BeamMetalSurface(vertices: storage, vertexCount: fixture.count, triangles: nil, indexCount: 0,
                                           texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
            let off = BeamMetalViewOptions(mode: 0)
            let on = BeamMetalViewOptions(mode: 0, eyeDomeLighting: true)
            let plain = try render(surface, options: off, cloudOnly: true)
            let shaded = try render(surface, options: on, cloudOnly: true)
            let preview = try render(surface, options: on, cloudOnly: true, screenEffects: false)
            let restored = try render(surface, options: off, cloudOnly: true)
            precondition(plain == preview && plain == restored && plain != shaded)
            precondition(Data(bytes: storage.contents(), count: storage.length) == original)
            func offset(_ x: Int, _ y: Int) -> Int { (64 * y + x) * 4 }
            for i in stride(from: 0, to: plain.count, by: 4) {
                precondition(shaded[i + 3] == plain[i + 3])
                if plain[i] == 0 { precondition(plain[i...i+3] == shaded[i...i+3]) }
            }
            for (x, y) in [(18, 17), (47, 30), (48, 38)] {
                let i = offset(x, y)
                precondition(shaded[i] < plain[i], "Back edge did not darken")
            }
            for (x, y) in [(17, 17), (47, 31), (13, 16), (14, 16), (11, 46), (12, 46)] {
                let i = offset(x, y)
                precondition(shaded[i] == plain[i], "A front edge, opening or isolated pixel changed")
            }
            let projected = fixture.map { point -> BeamMetalPoint in
                let p = point.position, distance = 1 + p.z
                return BeamMetalPoint(position: SIMD3(p.x, p.y, -1) * distance, color: SIMD3(repeating: 0.8))
            }
            let cameraCloud = BeamMetalSurface(vertices: buffer(projected), vertexCount: projected.count, triangles: nil,
                                               indexCount: 0, texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
            let camera = try render(cameraCloud, options: on, cloudOnly: true, projection: perspective)
            precondition(camera[offset(18, 17)] < plain[offset(18, 17)])
            precondition(camera[offset(17, 17)] == plain[offset(17, 17)])
            precondition(camera[offset(12, 46)] == plain[offset(12, 46)])
            for (x, y, z) in [(17, 17, 0.2 as Float), (18, 17, 0.7), (47, 30, 0.75), (47, 32, 0.25),
                              (12, 16, -1), (11, 46, -1), (2, 2, -1)] {
                let location = SIMD2((Float(x) + 0.5) / 64, (Float(y) + 0.5) / 64)
                let a = pick(location, from: surface), b = pick(location, from: surface, shaded: true)
                if z < 0 {
                    precondition(a == nil && b == nil)
                } else {
                    precondition(a?.z == z && b?.z == z)
                    for axis in 0..<3 { precondition(a![axis].bitPattern == b![axis].bitPattern) }
                }
            }
            print("G07 step, crossed pipes, holes and unchanged picks passed")
        }
        try verifyShadingDoesNotChangePick()
        if ProcessInfo.processInfo.environment["BEAM_EDL_BENCHMARK"] == "1" {
            try measureShading(device: device, renderer: renderer, queue: queue, perspective: perspective)
        }
        print("Saved point layout: 32-byte stride, color and picking match the expanded layout")
    }

    private static func measureShading(device: MTLDevice, renderer: BeamMetalSavedSceneRenderer, queue: MTLCommandQueue,
                                       perspective: simd_float4x4) throws {
        let width = 1920, height = 1080
        func texture(_ format: MTLPixelFormat) -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height,
                                                                      mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = .renderTarget
            return device.makeTexture(descriptor: descriptor)!
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture(.rgba8Unorm)
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = texture(.depth32Float)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        var points: [BeamMetalPoint] = []
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let direction = SIMD3(2 * Float(x) / Float(width) - 1, 1 - 2 * Float(y) / Float(height), -1)
                let distance: Float = (x / 64).isMultiple(of: 2) ? 2 : 1.75
                points.append(BeamMetalPoint(position: direction * distance, color: SIMD3(repeating: 0.8)))
            }
        }
        let storage = points.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let surface = BeamMetalSurface(vertices: storage, vertexCount: points.count, triangles: nil, indexCount: 0,
                                       texture: nil, gains: SIMD3(repeating: 1), vertexLayout: .point)
        let frame = BeamMetalFrame(projection: perspective, pointSize: 5)
        let scene = BeamMetalScene(surfaces: [surface])
        var times: [Bool: [Double]] = [:]
        for i in 0..<44 {
            for enabled in i.isMultiple(of: 2) ? [false, true] : [true, false] {
                let command = queue.makeCommandBuffer()!
                let options = BeamMetalViewOptions(mode: 0, eyeDomeLighting: enabled)
                try renderer.encode(scene: scene, frame: frame, options: options, pass: pass, commandBuffer: command)
                command.commit()
                command.waitUntilCompleted()
                precondition(command.status == .completed)
                if i >= 4 { times[enabled, default: []].append((command.gpuEndTime - command.gpuStartTime) * 1000) }
            }
        }
        for enabled in [false, true] {
            let ms = times[enabled]!.sorted()
            print("G07 \(device.name) 1920x1080 points=\(points.count) EDL=\(enabled) " +
                  "n=\(ms.count) GPU p50=\(ms[19])ms p95=\(ms[37])ms")
        }
    }
}
