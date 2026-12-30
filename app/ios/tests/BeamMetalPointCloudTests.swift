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

import CoreVideo
import Foundation
import Metal
import simd

@main
struct BeamMetalPointCloudTests {
    static func main() throws {
        verifyCaptureGeometry()
        verifyPaddedRows()
        verifyLiveDepthSupport()
        verifyPointMap()
        guard CommandLine.arguments.count == 2,
              let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("Metal device, queue, and shader path are required")
        }
        let shader = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        let renderer = try BeamMetalPointCloudRenderer(device: device, pixelFormat: .rgba8Unorm, shaderSource: shader)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 64, height: 64, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { fatalError("texture unavailable") }
        func draw(_ points: [BeamMetalPoint], _ matrix: simd_float4x4 = matrix_identity_float4x4,
                  pointSize: Float = 9, background: MTLClearColor = MTLClearColorMake(0, 0, 0, 1)) throws -> [UInt8] {
            guard let buffer = queue.makeCommandBuffer() else { fatalError("command buffer unavailable") }
            try renderer.encode(points: points, viewProjection: matrix, pointSize: pointSize, target: texture, commandBuffer: buffer, background: background)
            buffer.commit()
            buffer.waitUntilCompleted()
            precondition(buffer.status == .completed, "GPU command failed: \(String(describing: buffer.error))")
            var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
            texture.getBytes(&pixels, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
            return pixels
        }
        func pixel(_ data: [UInt8], _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let i = (y * 64 + x) * 4
            return (data[i], data[i + 1], data[i + 2])
        }
        let points = [
            BeamMetalPoint(position: SIMD3(0, 0, 0.2), color: SIMD3(1, 0, 0)),
            BeamMetalPoint(position: SIMD3(0, 0, 0.8), color: SIMD3(0, 1, 0)),
            BeamMetalPoint(position: SIMD3(0.5, 0, 0.5), color: SIMD3(0, 0, 1))
        ]
        let image = try draw(points)
        let center = pixel(image, 32, 32)
        precondition(center.0 > 220 && center.1 < 20 && center.2 < 20, "nearest red point must occlude green: \(center)")
        let blue = pixel(image, 48, 32)
        precondition(blue.2 > 220 && blue.0 < 20, "blue point must appear in its projected position: \(blue)")
        let background = pixel(image, 2, 2)
        precondition(background.0 < 5 && background.1 < 5 && background.2 < 5, "background must be black")
        var translation = matrix_identity_float4x4
        translation.columns.3.x = -0.5
        let shifted = try draw([points[2]], translation)
        let shiftedCenter = pixel(shifted, 32, 32)
        precondition(shiftedCenter.2 > 220, "view-projection transform must move the point")
        let empty = try draw([])
        let cleared = pixel(empty, 32, 32)
        precondition(cleared.0 < 5 && cleared.1 < 5 && cleared.2 < 5, "empty scene must clear previous content")
        let small = try draw([points[0]], pointSize: 1, background: MTLClearColorMake(0.3, 0.3, 0.3, 1))
        let smallEdge = pixel(small, 35, 32)
        let largeEdge = pixel(image, 35, 32)
        precondition((75...78).contains(smallEdge.0) && smallEdge.0 == smallEdge.1 && smallEdge.1 == smallEdge.2,
                     "The smaller point must reveal the configured gray background")
        precondition(largeEdge.0 > 220 && largeEdge.1 < 20, "The larger point must cover the same pixel")
        let library = try device.makeLibrary(source: shader, options: nil)
        let sceneRenderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm, library: library)
        let triangle = [
            BeamSurfaceVertex(position: SIMD4(-0.6, -0.6, 0.3, 1), color: SIMD4(1, 0, 0, 1), normal: SIMD4(0, 0, -1, 1), uv: SIMD4(0.25, 0.25, 0, 0)),
            BeamSurfaceVertex(position: SIMD4(0.6, -0.6, 0.3, 1), color: SIMD4(1, 0, 0, 1), normal: SIMD4(0, 0, -1, 1), uv: SIMD4(0.25, 0.25, 0, 0)),
            BeamSurfaceVertex(position: SIMD4(0, 0.6, 0.3, 1), color: SIMD4(1, 0, 0, 1), normal: SIMD4(0, 0, -1, 1), uv: SIMD4(0.25, 0.25, 0, 0))
        ]
        let indices: [UInt32] = [0, 1, 2]
        // The line crosses behind the surface, then continues outside it.
        let line: [SIMD4<Float>] = [SIMD4(-0.9, 0, 0.6, 1), SIMD4(0.9, 0, 0.6, 1)]
        let surfaceBuffer = triangle.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let triangleBuffer = indices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let gridBuffer = line.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let atlasDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 2, height: 2, mipmapped: false)
        atlasDescriptor.storageMode = .shared
        let atlas = device.makeTexture(descriptor: atlasDescriptor)!
        let texels: [UInt8] = [0, 255, 0, 255, 0, 0, 255, 255, 255, 0, 255, 255, 255, 255, 0, 255]
        texels.withUnsafeBytes {
            atlas.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 8)
        }
        let scene = BeamMetalScene(
            surfaces: [BeamMetalSurface(vertices: surfaceBuffer, vertexCount: triangle.count, triangles: triangleBuffer,
                                        indexCount: indices.count, texture: atlas, gains: SIMD3(1, 1, 1))],
            grid: gridBuffer, gridCount: line.count, paths: [.neighbors: (gridBuffer, line.count)]
        )
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 64, height: 64, mipmapped: false)
        depthDescriptor.storageMode = .private
        depthDescriptor.usage = .renderTarget
        let depth = device.makeTexture(descriptor: depthDescriptor)!
        func drawScene(options: BeamMetalViewOptions = BeamMetalViewOptions(), showGrid: Bool = true,
                       showGraph: Bool = false, camera: BeamMetalCamera? = nil,
                       marks: BeamMetalMarks = BeamMetalMarks(), model: simd_float4x4 = matrix_identity_float4x4,
                       cameraOnly: Bool = false, lidar: BeamMetalLiDAROverlay? = nil,
                       liveMesh: [BeamMetalMeshPatch] = [], coverage: BeamMetalCoverageOverlay? = nil,
                       projection: simd_float4x4 = matrix_identity_float4x4,
                       cameraUVs: [SIMD2<Float>] = [SIMD2(0, 1), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 0)],
                       surface: BeamMetalSurface? = nil) throws -> [UInt8] {
            var frame = BeamMetalFrame()
            frame.projection = projection
            frame.showGrid = showGrid
            frame.showGraph = showGraph
            frame.gridColor = SIMD3(0, 0, 1)
            if camera != nil {
                frame.cameraUVs = cameraUVs
            }
            var scene = cameraOnly ? BeamMetalScene() : scene
            if !cameraOnly {
                if let surface { scene.surfaces[0] = surface }
                scene.surfaces[0].model = model
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = 1
            let buffer = queue.makeCommandBuffer()!
            try sceneRenderer.encode(scene: scene, frame: frame, options: options, camera: camera,
                                     marks: marks, lidar: lidar, liveMesh: liveMesh, coverage: coverage,
                                     pass: pass, commandBuffer: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            precondition(buffer.status == .completed, "Saved scan GPU command failed: \(String(describing: buffer.error))")
            var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
            texture.getBytes(&pixels, bytesPerRow: 64 * 4, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
            return pixels
        }
        let textured = try drawScene()
        let texturedCenter = pixel(textured, 32, 32)
        precondition(texturedCenter.1 > 240 && texturedCenter.0 < 5, "The triangle must pick the green texel and cover the grid")
        precondition((30...33).contains { pixel(textured, 7, $0).2 > 240 }, "The uncovered part of the grid must be visible")
        let noGrid = try drawScene(showGrid: false)
        precondition((30...33).allSatisfy { pixel(noGrid, 7, $0).2 < 5 }, "Grid visibility must apply immediately")
        let route = try drawScene(showGrid: false, showGraph: true)
        precondition((30...33).filter { pixel(route, 7, $0).0 > 240 }.count >= 2, "Graph path must be visible at its configured width")
        precondition(pixel(route, 32, 32).1 > 240, "The surface must occlude the path behind it")
        precondition((30...33).allSatisfy { pixel(noGrid, 7, $0).0 < 5 }, "Turning the graph off must hide the path")
        let flat = try drawScene(options: BeamMetalViewOptions(mode: 1))
        precondition(pixel(flat, 32, 32).0 > 240, "Solid mode must use vertex color")
        let lit = try drawScene(options: BeamMetalViewOptions(lighting: true))
        precondition((124...131).contains(pixel(lit, 32, 32).1), "Lighting must shade the surface")
        let wireframe = try drawScene(options: BeamMetalViewOptions(wireframe: true), showGrid: false)
        precondition(pixel(wireframe, 32, 32).1 < 5 && stride(from: 1, to: wireframe.count, by: 4).contains { wireframe[$0] > 240 }, "Wireframe must omit the filled center")
        let culled = try drawScene(options: BeamMetalViewOptions(backfaces: false), showGrid: false)
        precondition(pixel(culled, 32, 32).1 > 240, "Front-facing triangle must survive culling")
        var reverseWinding = matrix_identity_float4x4
        reverseWinding.columns.0.x = -1
        let back = try drawScene(showGrid: false, model: reverseWinding)
        let backCulled = try drawScene(options: BeamMetalViewOptions(backfaces: false), showGrid: false, model: reverseWinding)
        precondition(pixel(back, 32, 32).1 > 240 && pixel(backCulled, 32, 32).1 < 5,
                     "Back-facing triangles must disappear only when hiding back faces")
        let blended = try drawScene(options: BeamMetalViewOptions(blendVertexColor: true), showGrid: false)
        precondition(pixel(blended, 32, 32).1 < 5, "Texture color and vertex color must multiply when blending is enabled")
        var movedModel = matrix_identity_float4x4
        movedModel.columns.3.x = 0.7
        let moved = try drawScene(showGrid: false, model: movedModel)
        precondition(pixel(moved, 32, 32).1 == 0 && pixel(moved, 54, 32).1 > 240,
                     "A new pose must reposition the mesh using existing vertex buffers")

        func cameraPlane(format: MTLPixelFormat, texels: [UInt8]) -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 1, height: 1, mipmapped: false)
            descriptor.storageMode = .shared
            let plane = device.makeTexture(descriptor: descriptor)!
            texels.withUnsafeBytes {
                plane.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                              withBytes: $0.baseAddress!, bytesPerRow: $0.count)
            }
            return plane
        }
        let camera = BeamMetalCamera(luma: cameraPlane(format: .r8Unorm, texels: [200]),
                                     chroma: cameraPlane(format: .rg8Unorm, texels: [128, 128]), scanning: true)
        var liveLiDARCamera = camera
        liveLiDARCamera.rgbMode = 3
        let waitingForDepth = try drawScene(camera: liveLiDARCamera, cameraOnly: true)
        precondition(pixel(waitingForDepth, 32, 32).0 > 190, "The live camera must stay visible without depth")

        let wireVertices = triangle.map(\.position).withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
        }
        let wireIndices: [UInt16] = [0, 1, 2]
        let wireIndexBuffer = wireIndices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
        }
        let nearPatch = BeamMetalMeshPatch(vertices: wireVertices, indices: wireIndexBuffer,
                                          indexCount: 3, indexType: .uint16, model: matrix_identity_float4x4)
        let cameraWithMesh = try drawScene(camera: liveLiDARCamera, cameraOnly: true, liveMesh: [nearPatch])
        precondition(pixel(cameraWithMesh, 32, 32) == pixel(waitingForDepth, 32, 32),
                     "The depth pass must keep the camera visible inside triangles")
        let changedMeshPixels = stride(from: 0, to: cameraWithMesh.count, by: 4).filter {
            cameraWithMesh[$0] != waitingForDepth[$0]
        }
        precondition(!changedMeshPixels.isEmpty && changedMeshPixels.allSatisfy {
            abs(Int(cameraWithMesh[$0 + 2]) - Int(cameraWithMesh[$0 + 1])) < 5
        }, "Live mesh edges must be visible without using the coverage color")

        var farModel = matrix_identity_float4x4
        farModel.columns.0.x = 0.4
        farModel.columns.1.y = 0.4
        farModel.columns.3.z = 0.4
        let farPatch = BeamMetalMeshPatch(vertices: wireVertices, indices: wireIndexBuffer,
                                         indexCount: 3, indexType: .uint16, model: farModel)
        let occluded = try drawScene(camera: liveLiDARCamera, cameraOnly: true, liveMesh: [nearPatch, farPatch])
        precondition(occluded == cameraWithMesh, "A nearer surface must hide wireframe behind it")

        let square: [SIMD4<Float>] = [
            SIMD4(-0.5, -0.5, 0.3, 1), SIMD4(0.5, -0.5, 0.3, 1),
            SIMD4(0.5, 0.5, 0.3, 1), SIMD4(-0.5, 0.5, 0.3, 1)
        ]
        let fillIndices: [UInt32] = [0, 1, 2, 0, 2, 3]
        let outlineIndices: [UInt32] = [0, 1, 1, 2, 2, 3, 3, 0]
        let squareBuffer = square.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let fillBuffer = fillIndices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let outlinePoints = outlineIndices.map { square[Int($0)] }
        let outlineBuffer = outlinePoints.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let segment = BeamMetalMeshPatch(vertices: squareBuffer, indices: fillBuffer, indexCount: fillIndices.count,
                                         indexType: .uint32, model: matrix_identity_float4x4, roughIndexCount: 0,
                                         segmentEdges: outlineBuffer, segmentEdgeVertexCount: outlineIndices.count)
        let outlined = try drawScene(camera: liveLiDARCamera, cameraOnly: true, liveMesh: [segment])
        precondition((31...33).allSatisfy { y in
            (31...33).allSatisfy { x in pixel(outlined, x, y) == pixel(waitingForDepth, x, y) }
        }, "Merged surfaces must hide their triangulation diagonal")
        precondition((15...17).contains { pixel(outlined, $0, 32) != pixel(waitingForDepth, $0, 32) },
                     "The perimeter of a merged surface must remain visible")

        func lidarOverlay(at z: Float) -> BeamMetalLiDAROverlay {
            let points = [BeamMetalPoint(position: SIMD3(0, 0, z), color: SIMD3(1, 0, 0))]
            let vertices = points.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
            return BeamMetalLiDAROverlay(renderer: renderer, vertices: vertices, count: points.count)
        }
        let clippedLiDAR = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: lidarOverlay(at: -1))
        precondition(clippedLiDAR == waitingForDepth, "Clipped LiDAR points must not hide the camera")
        let visibleLiDAR = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: lidarOverlay(at: 0.5))
        precondition(pixel(visibleLiDAR, 32, 32).0 > 240 && pixel(visibleLiDAR, 32, 32).1 < 5)
        precondition(pixel(visibleLiDAR, 4, 4).0 > 190, "Points must leave the surrounding camera visible")
        let separateBlock = [BeamMetalPoint(position: SIMD3(0.5, 0, 0.5), color: SIMD3(0, 0, 1))]
        let separateBuffer = separateBlock.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
        }
        let map = BeamMetalLiDAROverlay(renderer: renderer,
                                        buffers: lidarOverlay(at: 0.5).buffers + [(separateBuffer, separateBlock.count)])
        let mapImage = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: map)
        precondition(pixel(mapImage, 32, 32).0 > 240 && pixel(mapImage, 48, 32).2 > 240,
                     "The live map must draw both independent point buffers")
        // Perspective projection with clip.w = -camera.z, the convention used by the live view.
        let projection = simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0),
                                                 SIMD4(0, 0, -1, -1), SIMD4(0, 0, -0.05, 0)))
        let savedDepths: [Float] = [1, 2, 2, 2, 1, 2, 2]
        let saved = savedDepths.enumerated().map { column, z in
            BeamMetalPoint(position: SIMD3((Float(column) / 4 - 0.625) * z, 0, -z), color: SIMD3(1, 0, 0))
        }
        let savedBuffer = saved.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        func coverageTexture<T>(_ format: MTLPixelFormat, _ values: [T], size: Int) -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            desc.storageMode = .shared
            let plane = device.makeTexture(descriptor: desc)!
            values.withUnsafeBytes {
                plane.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                              withBytes: $0.baseAddress!, bytesPerRow: size * MemoryLayout<T>.stride)
            }
            return plane
        }
        let depths: [Float] = [0, 1, 1, 0, 2, 2, 2, .nan]
        let confidence: [UInt8] = [0, 2, 2, 2, 0, 2, 1, 2]
        let smallSize = depths.count
        let unsupportedCoverage = BeamMetalCoverageOverlay(
            buffers: [],
            depth: coverageTexture(.r32Float, Array(repeating: depths, count: smallSize).flatMap { $0 }, size: smallSize),
            confidence: coverageTexture(.r8Unorm, Array(repeating: confidence, count: smallSize).flatMap { $0 }, size: smallSize))
        let unsupported = try drawScene(camera: liveLiDARCamera, cameraOnly: true, coverage: unsupportedCoverage,
                                        projection: projection)
        // At x=12 the small map has a valid sample and vertical support, but no horizontal neighbor two pixels away.
        precondition(pixel(unsupported, 12, 32) == pixel(waitingForDepth, 12, 32),
                     "A depth sample without horizontal support must leave the camera pixel natural")

        // Expand each cell to a 4×4 tile so samples can have neighbors two pixels away on both axes.
        let tileSize = 4
        let surfaceSize = smallSize * tileSize
        let depthRow = depths.flatMap { Array(repeating: $0, count: tileSize) }
        let confidenceRow = confidence.flatMap { Array(repeating: $0, count: tileSize) }
        let coverage = BeamMetalCoverageOverlay(buffers: [(savedBuffer, saved.count)],
                                                depth: coverageTexture(.r32Float, Array(repeating: depthRow, count: surfaceSize).flatMap { $0 },
                                                                       size: surfaceSize),
                                                confidence: coverageTexture(.r8Unorm, Array(repeating: confidenceRow, count: surfaceSize).flatMap { $0 },
                                                                            size: surfaceSize))
        let frameLayer = BeamMetalLiDAROverlay(renderer: renderer, vertices: savedBuffer, count: 1)
        let mapLayer = BeamMetalLiDAROverlay(renderer: renderer, vertices: savedBuffer, count: saved.count)
        let meshTransform = simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0),
                                                   SIMD4(0, 0, 1, 0), SIMD4(0, 0, -1, 1)))
        let meshLayer = BeamMetalMeshPatch(vertices: wireVertices, indices: wireIndexBuffer, indexCount: 3,
                                          indexType: .uint16, model: meshTransform)
        let tintRGB: [Float] = [0.68, 0.34, 1]
        let tintOpacity: Float = 0.32
        func isTinted(_ value: (UInt8, UInt8, UInt8), from plain: (UInt8, UInt8, UInt8)) -> Bool {
            let expected = zip([plain.0, plain.1, plain.2], tintRGB).map { source, tint in
                Float(source) * (1 - tintOpacity) + 255 * tint * tintOpacity
            }
            return zip([value.0, value.1, value.2], expected).allSatisfy { abs(Float($0.0) - $0.1) <= 1 }
        }
        for (mode, lidar, mesh) in [("camera", nil, []), ("frame", frameLayer, []), ("map", mapLayer, []),
                                    ("mesh", nil, [meshLayer])] {
            var active = coverage
            active.validatesLivePoints = mode == "frame"
            var disabled = active
            disabled.showsUnrecordedCoverage = false
            let noSavedBlocks = BeamMetalCoverageOverlay(buffers: [], depth: coverage.depth, confidence: coverage.confidence,
                                                        validatesLivePoints: active.validatesLivePoints)
            let plain = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: lidar, liveMesh: mesh,
                                      coverage: disabled, projection: projection)
            let firstObservation = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: lidar, liveMesh: mesh,
                                                 coverage: noSavedBlocks, projection: projection)
            let recorded = try drawScene(camera: liveLiDARCamera, cameraOnly: true, lidar: lidar, liveMesh: mesh,
                                         coverage: active, projection: projection)
            for x in [12, 52] {
                precondition(isTinted(pixel(firstObservation, x, 32), from: pixel(plain, x, 32)) &&
                             pixel(recorded, x, 32) == pixel(plain, x, 32),
                             "\(mode): reliable depth at \(x) stays tinted only until publication")
            }
            for x in [20, 44] {
                precondition(isTinted(pixel(recorded, x, 32), from: pixel(plain, x, 32)),
                             "\(mode): different depths at \(x) must keep reliable unsaved pixels tinted")
            }
            for x in [4, 28, 36, 60] {
                precondition(pixel(recorded, x, 32) == pixel(plain, x, 32) &&
                             pixel(firstObservation, x, 32) == pixel(plain, x, 32),
                             "\(mode): zero depth, NaN and low confidence must leave pixel \(x) natural")
            }
        }
        var filteredCoverage = coverage
        filteredCoverage.filter = BeamDepthFilter(minimum: 1.2, maximum: 2.1, confidence: 2)
        let filtered = try drawScene(camera: liveLiDARCamera, cameraOnly: true, coverage: filteredCoverage, projection: projection)
        precondition(isTinted(pixel(filtered, 44, 32), from: pixel(waitingForDepth, 44, 32)),
                     "An in-range measured gap is highlighted with a filtered depth range")
        for x in [4, 12, 20, 28, 36, 52, 60] {
            precondition(pixel(filtered, x, 32) == pixel(waitingForDepth, x, 32),
                         "The chosen range and confidence must gate tint at \(x)")
        }
        let uvRotated = [SIMD2<Float>(1, 1), SIMD2(1, 0), SIMD2(0, 1), SIMD2(0, 0)]
        let rotatedDepth = depthRow.reversed().flatMap { Array(repeating: $0, count: surfaceSize) }
        let rotatedConfidence = confidenceRow.reversed().flatMap { Array(repeating: $0, count: surfaceSize) }
        let rotatedCoverage = BeamMetalCoverageOverlay(buffers: coverage.buffers,
                                                       depth: coverageTexture(.r32Float, rotatedDepth, size: surfaceSize),
                                                       confidence: coverageTexture(.r8Unorm, rotatedConfidence, size: surfaceSize))
        let normalUVImage = try drawScene(camera: liveLiDARCamera, cameraOnly: true, coverage: coverage,
                                          projection: projection)
        let rotatedUVImage = try drawScene(camera: liveLiDARCamera, cameraOnly: true, coverage: rotatedCoverage,
                                           projection: projection, cameraUVs: uvRotated)
        precondition(normalUVImage == rotatedUVImage, "Depth must follow the live camera orientation")
        let live = try drawScene(camera: camera)
        let unknown = pixel(live, 4, 4)
        precondition((72...78).contains(unknown.0) && (42...48).contains(unknown.1) && (97...103).contains(unknown.2),
                     "Unscanned camera pixels must use the purple Beam tint")
        let mapped = pixel(live, 32, 34)
        precondition((97...103).contains(mapped.0) && (224...232).contains(mapped.1) && (97...103).contains(mapped.2),
                     "Scanned areas must blend the mesh with the camera without the purple tint")

        let cameraBehindMesh = try drawScene(options: BeamMetalViewOptions(blendCameraWithMesh: false), camera: camera)
        let opaqueMesh = pixel(cameraBehindMesh, 32, 34)
        precondition(opaqueMesh.1 > 240 && opaqueMesh.0 < 5 && opaqueMesh.2 < 5,
                     "Disabling blending must show the recorded texture through the scanning view")
        let measurement = BeamMetalMark(vertices: line, color: SIMD4(1, 1, 1, 1), isLine: true)
        let measuring = try drawScene(camera: camera, marks: BeamMetalMarks(shapes: [measurement]))
        precondition((30...33).contains { pixel(measuring, 32, $0).0 > 240 },
                     "The measurement line must remain visible in front of scene geometry")
        func pick(_ point: SIMD2<Float>, radius: Int = 0,
                  options: BeamMetalViewOptions = BeamMetalViewOptions(),
                  projection: simd_float4x4 = matrix_identity_float4x4,
                  surface: BeamMetalSurface? = nil) -> SIMD3<Float>? {
            var frame = BeamMetalFrame()
            frame.projection = projection
            let command = queue.makeCommandBuffer()!
            var pickScene = scene
            if let surface { pickScene.surfaces[0] = surface }
            guard let pick = sceneRenderer.encodePick(scene: pickScene, frame: frame, options: options,
                                                      at: point, viewport: SIMD2(64, 64), radius: radius, commandBuffer: command) else {
                fatalError("A pick pass must be available")
            }
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed, "Pick pass failed: \(String(describing: command.error))")
            return BeamMetalSavedSceneRenderer.pickedPosition(from: pick, at: point, viewport: SIMD2(64, 64), frame: frame)
        }
        let pickCenter = SIMD2<Float>(0.5, 0.5)
        precondition(pick(pickCenter, projection: reverseWinding) != nil)
        precondition(pick(pickCenter, options: BeamMetalViewOptions(backfaces: false), projection: reverseWinding) == nil,
                     "The ruler must ignore culled back faces")
        let first = pick(SIMD2(0.4, 0.5))!
        let second = pick(SIMD2(0.6, 0.5))!
        precondition(abs(first.z - 0.3) < 0.001 && abs(simd_distance(first, second) - 0.4) < 0.001,
                     "Picking must return actual model positions and metric distance")
        precondition(pick(SIMD2(0.99, 0.99)) == nil, "Empty pixels must not count as measurement points")
        let edge = SIMD2<Float>(0.5, 0.81) // just outside the horizontal edge at y = 0.80
        precondition(pick(edge) == nil)
        let edgeHit = pick(edge, radius: 2)!
        precondition(abs(edgeHit.x) < 0.001 && abs(edgeHit.y - (1 - 2 * (edge.y - 1 / 64))) < 0.001)
        precondition(abs(edgeHit.z - 0.3) < 0.001, "An edge pick must use the position of the covered texel.")
        precondition(pick(SIMD2(0.4, 0.5), radius: 2) == first, "An exact hit keeps its original location.")
        precondition(pick(SIMD2(0.5, 0.90), radius: 2) == nil, "Distant geometry must not fill a real gap.")
        precondition(BeamSurfaceVertexLayout.expanded.stride == 64 && BeamSurfaceVertexLayout.textured.stride == 24)
        let textureUVs: [SIMD2<Float>] = [SIMD2(0.25, 0.75), SIMD2(0.75, 0.75), SIMD2(0.5, 0.25)]
        let expanded = zip(triangle, textureUVs).map { vertex, uv in
            BeamSurfaceVertex(position: vertex.position, color: SIMD4(repeating: 1), normal: .zero,
                              uv: SIMD4(uv.x, uv.y, 0, 0))
        }
        let compact = zip(triangle, textureUVs).map { BeamTexturedVertex(position: $0.position, uv: $1) }
        let expandedBuffer = expanded.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let compactBuffer = compact.withUnsafeBytes { bytes -> MTLBuffer in
            for (index, vertex) in compact.enumerated() {
                let offset = index * BeamSurfaceVertexLayout.textured.stride
                precondition(bytes.loadUnaligned(fromByteOffset: offset, as: SIMD4<Float>.self) == vertex.position)
                precondition(bytes.loadUnaligned(fromByteOffset: offset + 16, as: SIMD2<Float>.self) == vertex.uv)
            }
            return device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count)!
        }
        let expandedSurface = BeamMetalSurface(vertices: expandedBuffer, vertexCount: expanded.count,
                                               triangles: triangleBuffer, indexCount: indices.count, texture: atlas,
                                               gains: SIMD3(repeating: 1))
        let compactSurface = BeamMetalSurface(vertices: compactBuffer, vertexCount: compact.count,
                                              triangles: triangleBuffer, indexCount: indices.count, texture: atlas,
                                              gains: SIMD3(repeating: 1), vertexLayout: .textured)
        for options in [BeamMetalViewOptions(), BeamMetalViewOptions(lighting: true, blendVertexColor: true),
                        BeamMetalViewOptions(backfaces: false)] {
            for transform in [matrix_identity_float4x4, reverseWinding] {
                let expandedImage = try drawScene(options: options, showGrid: false, model: transform, surface: expandedSurface)
                let compactImage = try drawScene(options: options, showGrid: false, model: transform, surface: compactSurface)
                precondition(compactImage == expandedImage,
                             "Compact and expanded texture draws must match, including lighting and culling")
                let expandedPick = pick(pickCenter, options: options, projection: transform, surface: expandedSurface)
                let compactPick = pick(pickCenter, options: options, projection: transform, surface: compactSurface)
                precondition(compactPick == expandedPick, "Both vertex layouts must pick the same visible surface")
            }
        }
        precondition(pick(pickCenter, surface: compactSurface) == SIMD3(0, 0, 0.3))
        precondition(pick(edge, radius: 2, surface: compactSurface) == edgeHit)

        let measuredPoint = SIMD3<Float>(0.004, 0, 0.62)
        let competingPoint = SIMD3<Float>(0.012, 0, 0.30)
        let pickPoints = [measuredPoint, competingPoint].map {
            BeamSurfaceVertex(position: SIMD4($0, 1), color: SIMD4(repeating: 1), normal: .zero, uv: .zero)
        }
        let pointBuffer = pickPoints.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
        let pointSurface = BeamMetalSurface(vertices: pointBuffer, vertexCount: pickPoints.count, triangles: nil,
                                           indexCount: 0, texture: nil, gains: SIMD3(repeating: 1))
        precondition(pick(pickCenter, options: BeamMetalViewOptions(mode: 0), surface: pointSurface) == measuredPoint,
                     "Point picking must return the nearest measured point's XYZ even when an off-reticle point is closer in depth")

        let testTarget = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 5, height: 5, mipmapped: false)
        testTarget.storageMode = .shared
        let hitTexture = device.makeTexture(descriptor: testTarget)!
        func centerPick(_ depths: [Float]) -> SIMD3<Float>? {
            let payloads = depths.map { SIMD4<Float>(0, 0, $0, 0) }
            payloads.withUnsafeBytes {
                hitTexture.replace(region: MTLRegionMake2D(0, 0, 5, 5), mipmapLevel: 0, withBytes: $0.baseAddress!,
                                   bytesPerRow: 5 * MemoryLayout<SIMD4<Float>>.stride)
            }
            return BeamMetalSavedSceneRenderer.pickedPosition(from: hitTexture, at: SIMD2(0.5, 0.5),
                                                             viewport: SIMD2(64, 64), frame: BeamMetalFrame())
        }
        var edgeDepths = [Float](repeating: 0.6, count: 25)
        edgeDepths[11] = 0.3
        precondition(centerPick(edgeDepths) == SIMD3(0, 0, 0.6), "One noisy pixel must not pull a hit off the surface.")
        for i in [6, 10, 16] { edgeDepths[i] = 0.3 }
        precondition(centerPick(edgeDepths) == SIMD3(-2.0 / 64, 0, 0.3), "A supported foreground edge must win over the background.")
        let slope = (0..<25).map { Float($0 % 5) * 0.01 + 0.3 }
        precondition(centerPick(slope) == SIMD3(0, 0, slope[12]), "Keep exact hits on a continuous slope.")
        let segmentStart = SIMD2<Float>(10, 10)
        let segmentEnd = SIMD2<Float>(110, 10)
        precondition(beamDistanceSquaredToSegment(SIMD2(50, 15), from: segmentStart, to: segmentEnd) == 25)
        precondition(beamDistanceSquaredToSegment(SIMD2(116, 18), from: segmentStart, to: segmentEnd) == 100)
        precondition(beamDistanceSquaredToSegment(SIMD2(20, 20), from: segmentStart, to: segmentStart) == 200)
        print("Metal GPU tests passed for point clouds, surfaces, live camera and measurement overlays")
    }

    private static func verifyCaptureGeometry() {
        let calibration = simd_float3x3(columns: (SIMD3(400, 0, 0), SIMD3(0, 300, 0), SIMD3(402, 302, 1)))
        let camera = simd_float4x4(columns: (SIMD4(0, 0, -1, 0), SIMD4(0, 1, 0, 0),
                                               SIMD4(1, 0, 0, 0), SIMD4(3, 4, 5, 1)))
        let geometry = BeamLiDARGeometry(intrinsics: calibration, imageSize: SIMD2(800, 600),
                                          depthSize: SIMD2(200, 150), cameraToWorld: camera)
        guard let center = geometry.worldPoint(x: 100, y: 75, depth: 2),
              let right = geometry.worldPoint(x: 125, y: 75, depth: 2),
              let above = geometry.worldPoint(x: 100, y: 60, depth: 2) else {
            fatalError("Valid depth was rejected")
        }
        precondition(simd_distance(center, SIMD3(1, 4, 5)) < 0.00001)
        precondition(simd_distance(right, SIMD3(1, 4, 4.5)) < 0.00001)
        precondition(simd_distance(above, SIMD3(1, 4.4, 5)) < 0.00001)
        precondition(abs(simd_distance(center, right) - 0.5) < 0.00001)
        precondition(geometry.worldPoint(x: 100, y: 75, depth: .nan) == nil)
        precondition(geometry.worldPoint(x: 100, y: 75, depth: 0) == nil)
    }

    private static func verifyPointMap() {
        let intrinsics = simd_float3x3(columns: (SIMD3(8, 0, 0), SIMD3(0, 8, 0), SIMD3(4.5, 4.5, 1)))
        var movedCamera = matrix_identity_float4x4
        movedCamera.columns.3.x = 0.25
        let first = BeamLiDARGeometry(intrinsics: intrinsics, imageSize: SIMD2(8, 8),
                                      depthSize: SIMD2(8, 8), cameraToWorld: matrix_identity_float4x4)
        let second = BeamLiDARGeometry(intrinsics: intrinsics, imageSize: SIMD2(8, 8),
                                       depthSize: SIMD2(8, 8), cameraToWorld: movedCamera)
        let fixed = first.worldPoint(x: 4, y: 4, depth: 2)!
        let observedAgain = second.worldPoint(x: 3, y: 4, depth: 2)!
        precondition(fixed == observedAgain, "The same surface must map to the same position after camera translation")

        let red = BeamMetalPoint(position: fixed, color: SIMD3(1, 0, 0))
        let blue = BeamMetalPoint(position: observedAgain + SIMD3(0.01, 0, 0), color: SIMD3(0, 0, 1))
        let left = BeamMetalPoint(position: fixed - SIMD3(0.01, 0, 0), color: SIMD3(0, 1, 0))
        let invalid = BeamMetalPoint(position: SIMD3(.nan, 0, 0), color: SIMD3(repeating: 1))
        var map = BeamPointMap(cellSize: 0.025, pointLimit: 2)
        precondition(map.insert([red]) == 1)
        precondition(map.insert([invalid, blue, left]) == 1)
        precondition(map.isFull)
        precondition(map.points[0].position == red.position && map.points[0].color == red.color)
        precondition(map.points[1].position == left.position)
        precondition(map.insert([BeamMetalPoint(position: SIMD3(5, 0, 0), color: .zero)]) == 0)
        map.reset()
        precondition(map.points.isEmpty && map.insert([blue]) == 1)

        var recording = BeamPointMap()
        recording.recordFrame(at: 0, isRecording: false) { fatalError("Camera preview must not start the map") }
        recording.recordFrame(at: 0, isRecording: true) { [red] }
        recording.recordFrame(at: 0.1, isRecording: true) { fatalError("Map sampling must be throttled") }
        let firstRevision = recording.revision
        recording.recordFrame(at: 0.25, isRecording: true) { [blue, left] }
        precondition(recording.points.count == 2 && recording.revision > firstRevision,
                     "A later frame must add the newly visible sample without needing a view selection")
        precondition(recording.points.first?.position == red.position)
        recording.reset()
        recording.recordFrame(at: 0, isRecording: true) { [blue] }
        precondition(recording.points.count == 1 && recording.points.first?.position == blue.position,
                     "A new recording must reset its map and sampling clock")
    }

    private static func verifyLiveDepthSupport() {
        let range = BeamDepthFilter(minimum: 0.3, maximum: 3, confidence: 2)
        precondition(range.accepts(0.3, confidence: 2) && range.accepts(3, confidence: 2))
        precondition(!range.accepts(0.29, confidence: 2) && !range.accepts(3.01, confidence: 2))
        precondition(!range.accepts(1, confidence: 1) && range.accepts(1, confidence: nil))
        let unrestricted = BeamDepthFilter(minimum: 0, maximum: 0, confidence: 0)
        precondition(unrestricted.accepts(5.2, confidence: 0))
        precondition(!unrestricted.accepts(.nan, confidence: 2) && !unrestricted.accepts(0, confidence: 2))
        let samples: [Float] = [
            2, 2, 2, 2, 2, .nan,
            2, 2, 2, 2, 2, .nan,
            2, 2, 0.4, 2, 2, .nan,
            2, 2, 2, 2, 2, .nan,
            2, 2, 0.42, 2, 2, .nan
        ]
        let confidence: [UInt8] = [
            2, 2, 2, 2, 2, 0,
            2, 2, 2, 2, 2, 0,
            2, 2, 1, 2, 2, 0,
            2, 2, 2, 2, 2, 0,
            2, 2, 0, 2, 2, 0
        ]
        samples.withUnsafeBytes { depths in
            confidence.withUnsafeBytes { confidence in
                let samples = BeamPixelPlane(address: depths.baseAddress!, rowBytes: 24, widthBytes: 20, height: 5)
                let confidence = BeamPixelPlane(address: confidence.baseAddress!, rowBytes: 6, widthBytes: 5, height: 5)
                let preview = BeamDepthPixels(samples: samples, confidence: confidence)
                precondition(preview.hasNearbyDepth(x: 0, y: 0, meters: 2, step: 2))
                precondition(!preview.hasNearbyDepth(x: 2, y: 2, meters: 0.4, step: 2))
                precondition(preview.hasNearbyDepth(x: 2, y: 2, meters: 0.4, step: 2, filter: unrestricted))
                precondition(!preview.hasNearbyDepth(x: 0, y: 0, meters: 2, step: 2,
                                                     filter: BeamDepthFilter(maximum: 1)))
                let previewWithoutConfidence = BeamDepthPixels(samples: samples, confidence: nil)
                precondition(previewWithoutConfidence.hasNearbyDepth(x: 2, y: 2, meters: 0.4, step: 2))
                let filter = BeamDepthFilter(confidence: 1)
                let geometry = BeamLiDARGeometry(
                    intrinsics: simd_float3x3(SIMD3(8, 0, 0), SIMD3(0, 7, 0), SIMD3(4, 3, 1)),
                    imageSize: SIMD2(8, 6), depthSize: SIMD2(5, 5), cameraToWorld: matrix_identity_float4x4)
                let luma = (0..<60).map { UInt8(67 + $0) }
                let chroma = (0..<30).map { UInt8(117 + $0) }
                luma.withUnsafeBytes { y in
                    chroma.withUnsafeBytes { uv in
                        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
                            let color = BeamCameraPixels(
                                luma: BeamPixelPlane(address: y.baseAddress!, rowBytes: 10, widthBytes: 8, height: 6),
                                chroma: BeamPixelPlane(address: uv.baseAddress!, rowBytes: 10, widthBytes: 8, height: 3),
                                width: 8, height: 6, format: format)
                            let map = preview.makePointCloud(geometry: geometry, color: color, filter: filter)
                            let display = preview.makePointCloud(geometry: geometry, color: color, filter: filter,
                                                                 hidingIsolatedPoints: true)
                            let combined = preview.makeMapAndPreviewPointClouds(geometry: geometry, color: color, filter: filter)
                            precondition(map.count == 8 && display.count == 7)
                            precondition(combined.map.count == map.count && combined.preview.count == display.count)
                            precondition(zip(combined.map, map).allSatisfy { $0.position == $1.position && $0.color == $1.color })
                            precondition(zip(combined.preview, display).allSatisfy { $0.position == $1.position && $0.color == $1.color })
                        }
                    }
                }
            }
        }
    }

    private static func verifyPaddedRows() {
        let depth: [UInt8] = [1, 2, 90, 91, 3, 4, 92, 93]
        depth.withUnsafeBytes { bytes in
            let plane = BeamPixelPlane(address: bytes.baseAddress!, rowBytes: 4, widthBytes: 2, height: 2)
            precondition(plane.row(1).load(as: UInt8.self) == 3)
            BeamPixelPlane.withPackedBytes(plane) { pointer, length in
                precondition(length == 4)
                precondition(Array(UnsafeRawBufferPointer(start: pointer, count: length)) == [1, 2, 3, 4])
            }
        }
    }

}
