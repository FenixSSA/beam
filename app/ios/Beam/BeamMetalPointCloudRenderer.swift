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

import Metal
import simd


/// A color point in the coordinate system supplied by the caller.
struct BeamMetalPoint {
    let position: SIMD4<Float>
    let color: SIMD4<Float>

    init(position: SIMD3<Float>, color: SIMD3<Float>) {
        self.position = SIMD4(position.x, position.y, position.z, 1)
        self.color = SIMD4(color.x, color.y, color.z, 1)
    }
}

enum BeamMetalRendererError: Error {
    case missingLibrary
    case missingShader
    case pipelineCreation
    case incompatibleTarget
    case resourceCreation
    case invalidPointSize
}

struct BeamMetalLivePointDepth {
    let depth: MTLTexture
    let confidence: MTLTexture
    let cameraUVs: [SIMD2<Float>]
    let filter: SIMD3<Float>
}

struct BeamMetalMapOcclusion {
    let depth: MTLTexture
    let confidence: MTLTexture
    let cameraUVs: [SIMD2<Float>]
    let inverseViewport: SIMD2<Float>
    let confidenceThreshold: Float
}

/// Encodes an independent point-cloud pass; the caller owns presentation and synchronization.
final class BeamMetalPointCloudRenderer {
    private let device: MTLDevice
    private let pixelFormat: MTLPixelFormat
    private let pipeline: MTLRenderPipelineState
    private let livePointPipeline: MTLRenderPipelineState
    private let savedMapPipeline: MTLRenderPipelineState
    private let depthState: MTLDepthStencilState

    init(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm, shaderSource: String? = nil) throws {
        self.device = device
        self.pixelFormat = pixelFormat
        let library: MTLLibrary
        if let source = shaderSource {
            library = try device.makeLibrary(source: source, options: nil)
        } else if let defaultLibrary = device.makeDefaultLibrary() {
            library = defaultLibrary
        } else {
            throw BeamMetalRendererError.missingLibrary
        }
        guard let vertex = library.makeFunction(name: "beamPointVertex"),
              let liveVertex = library.makeFunction(name: "beamLivePointVertex"),
              let mapVertex = library.makeFunction(name: "beamSavedMapPointVertex") else {
            throw BeamMetalRendererError.missingShader
        }
        func makePipeline(vertex: MTLFunction, fragment name: String) throws -> MTLRenderPipelineState {
            guard let fragment = library.makeFunction(name: name) else { throw BeamMetalRendererError.missingShader }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            descriptor.depthAttachmentPixelFormat = .depth32Float
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        pipeline = try makePipeline(vertex: vertex, fragment: "beamPointFragment")
        livePointPipeline = try makePipeline(vertex: liveVertex, fragment: "beamPointFragment")
        savedMapPipeline = try makePipeline(vertex: mapVertex, fragment: "beamSavedMapPointFragment")
        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .less
        depthDescriptor.isDepthWriteEnabled = true
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw BeamMetalRendererError.pipelineCreation
        }
        self.depthState = depthState
    }

    func encode(points: [BeamMetalPoint], viewProjection: simd_float4x4, pointSize: Float,
                target: MTLTexture, commandBuffer: MTLCommandBuffer,
                background: MTLClearColor = MTLClearColorMake(0, 0, 0, 1)) throws {
        guard target.pixelFormat == pixelFormat, target.width > 0, target.height > 0 else {
            throw BeamMetalRendererError.incompatibleTarget
        }
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                        width: target.width, height: target.height,
                                                                        mipmapped: false)
        depthDescriptor.storageMode = .private
        depthDescriptor.usage = .renderTarget
        guard let depth = device.makeTexture(descriptor: depthDescriptor) else {
            throw BeamMetalRendererError.resourceCreation
        }
        let vertexBuffer: MTLBuffer?
        if points.isEmpty {
            vertexBuffer = nil
        } else {
            vertexBuffer = points.withUnsafeBufferPointer { buffer in
                device.makeBuffer(bytes: buffer.baseAddress!,
                                  length: buffer.count * MemoryLayout<BeamMetalPoint>.stride,
                                  options: .storageModeShared)
            }
            guard vertexBuffer != nil else { throw BeamMetalRendererError.resourceCreation }
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = background
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        try encode(buffer: vertexBuffer, count: points.count, viewProjection: viewProjection,
                   pointSize: pointSize, pass: pass, commandBuffer: commandBuffer)
    }

    func encode(buffer: MTLBuffer?, count: Int, viewProjection: simd_float4x4, pointSize: Float,
                pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) throws {
        guard pointSize.isFinite && pointSize > 0 else { throw BeamMetalRendererError.invalidPointSize }
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw BeamMetalRendererError.resourceCreation
        }
        if let buffer {
            encode(buffer: buffer, count: count, viewProjection: viewProjection, pointSize: pointSize, into: encoder)
        }
        encoder.endEncoding()
    }

    func encode(buffer: MTLBuffer, count: Int, viewProjection: simd_float4x4, pointSize: Float,
                liveDepth: BeamMetalLivePointDepth? = nil, mapOcclusion: BeamMetalMapOcclusion? = nil,
                into encoder: MTLRenderCommandEncoder) {
        var transform = viewProjection
        var size = pointSize
        if let liveDepth {
            encoder.setRenderPipelineState(livePointPipeline)
            encoder.setVertexTexture(liveDepth.depth, index: 0)
            encoder.setVertexTexture(liveDepth.confidence, index: 1)
            liveDepth.cameraUVs.withUnsafeBytes { bytes in
                encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 3)
            }
            var filter = liveDepth.filter
            encoder.setVertexBytes(&filter, length: MemoryLayout<SIMD3<Float>>.stride, index: 4)
        } else if let mapOcclusion {
            encoder.setRenderPipelineState(savedMapPipeline)
            encoder.setFragmentTexture(mapOcclusion.depth, index: 0)
            encoder.setFragmentTexture(mapOcclusion.confidence, index: 1)
            mapOcclusion.cameraUVs.withUnsafeBytes { bytes in
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            var inverseViewport = mapOcclusion.inverseViewport
            var confidenceThreshold = mapOcclusion.confidenceThreshold
            encoder.setFragmentBytes(&inverseViewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&confidenceThreshold, length: MemoryLayout<Float>.stride, index: 2)
        } else {
            encoder.setRenderPipelineState(pipeline)
        }
        encoder.setDepthStencilState(depthState)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.setVertexBytes(&size, length: MemoryLayout<Float>.stride, index: 2)
        encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
    }
}
