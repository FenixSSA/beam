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

import CoreGraphics
import Metal
import simd

enum BeamMeasurementLoupeLayout {
    static let zoom: CGFloat = 2.8

    static func frame(near finger: CGPoint, in bounds: CGRect, diameter: CGFloat) -> CGRect {
        let radius = diameter / 2
        let distance = radius + 34
        let centers = [CGPoint(x: finger.x, y: finger.y - distance),
                       CGPoint(x: finger.x, y: finger.y + distance),
                       CGPoint(x: finger.x - distance, y: finger.y),
                       CGPoint(x: finger.x + distance, y: finger.y)]
        let usable = bounds.insetBy(dx: radius, dy: radius)
        func clamp(_ center: CGPoint) -> CGPoint {
            CGPoint(x: min(usable.maxX, max(usable.minX, center.x)),
                    y: min(usable.maxY, max(usable.minY, center.y)))
        }
        let clamped = centers.map(clamp)
        let clear = zip(centers, clamped).first { intended, actual in
            let separation = (actual.x - finger.x) * (intended.x - finger.x)
                + (actual.y - finger.y) * (intended.y - finger.y)
            return separation >= distance * (radius + 24)
        }
        let center = clear?.1 ?? clamped.max {
            hypot($0.x - finger.x, $0.y - finger.y) < hypot($1.x - finger.x, $1.y - finger.y)
        } ?? finger
        return CGRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter)
    }

    static func crop(aim: CGPoint, viewport: CGSize, lens: CGSize) -> simd_float4x4 {
        let x = Float(viewport.width * zoom / lens.width)
        let y = Float(viewport.height * zoom / lens.height)
        var crop = matrix_identity_float4x4
        crop.columns.0.x = x
        crop.columns.1.y = y
        crop.columns.3.x = -x * Float(2 * aim.x / viewport.width - 1)
        crop.columns.3.y = -y * Float(1 - 2 * aim.y / viewport.height)
        return crop
    }
}

struct BeamLoupeOptics {
    private let pipeline: MTLRenderPipelineState

    init(device: MTLDevice, library: MTLLibrary, pixelFormat: MTLPixelFormat) throws {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "beamLoupeOpticsVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "beamLoupeOpticsFragment")
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func encode(source: MTLTexture, target: MTLTexture, command: MTLCommandBuffer) throws {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw BeamMetalRendererError.resourceCreation
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}

struct BeamSurfaceVertex {
    var position: SIMD4<Float>
    var color: SIMD4<Float>
    var normal: SIMD4<Float>
    var uv: SIMD4<Float>
}

/// A refined model vertex has an implicit white color and no lighting normal.
struct BeamTexturedVertex {
    let x, y, z, w, u, v: Float

    init(position: SIMD4<Float>, uv: SIMD2<Float>) {
        (x, y, z, w) = (position.x, position.y, position.z, position.w)
        (u, v) = (uv.x, uv.y)
    }

    var position: SIMD4<Float> { SIMD4(x, y, z, w) }
    var uv: SIMD2<Float> { SIMD2(u, v) }
}

enum BeamSurfaceVertexLayout: UInt32 {
    case expanded = 0
    case textured = 1
    case point = 2

    var stride: Int {
        switch self {
        case .expanded: return MemoryLayout<BeamSurfaceVertex>.stride
        case .textured: return MemoryLayout<BeamTexturedVertex>.stride
        case .point: return MemoryLayout<BeamMetalPoint>.stride
        }
    }
}

struct BeamMetalSurface {
    let vertices: MTLBuffer
    let vertexCount: Int
    let triangles: MTLBuffer?
    let indexCount: Int
    let texture: MTLTexture?
    var gains: SIMD3<Float>
    var vertexLayout: BeamSurfaceVertexLayout = .expanded
    var id: Int32 = 0
    var model = matrix_identity_float4x4
    var geometryRevision: UInt64 = 0
}

enum BeamMetalPathLayer: Int32, CaseIterable {
    case neighbors = 1, loopClosures, trace

    var color: SIMD4<Float> {
        switch self {
        case .neighbors: return SIMD4(1, 0, 0, 1)
        case .loopClosures: return SIMD4(0, 0, 1, 1)
        case .trace: return SIMD4(0.66, 0.66, 0.66, 1)
        }
    }
}

struct BeamMetalScene {
    var surfaces: [BeamMetalSurface] = []
    var grid: MTLBuffer?
    var gridCount = 0
    var paths: [BeamMetalPathLayer: (buffer: MTLBuffer, vertexCount: Int)] = [:]
}

struct BeamMetalFrame {
    var projection = matrix_identity_float4x4
    var gridModel = matrix_identity_float4x4
    var view = matrix_identity_float4x4
    var viewZ = SIMD3<Float>(0, 0, 1)
    var gridColor = SIMD3<Float>(1, 1, 1)
    var background = MTLClearColorMake(0, 0, 0, 1)
    var pointSize: Float = 1
    var showGrid = false
    var showGraph = false
    var showTrace = false
    var cameraUVs: [SIMD2<Float>] = []
}

struct BeamMetalMark {
    let vertices: [SIMD4<Float>]
    let color: SIMD4<Float>
    let isLine: Bool
}

struct BeamMetalLabel {
    let position: SIMD4<Float>
    let color: SIMD4<Float>
    let text: String
    var textHeightInMeters: Float?
    var accessibilityID: String? = nil
    var offsetY: Float = 0

    static func distanceText(_ meters: Float, metric: Bool) -> String {
        if metric {
            return String(format: NSLocalizedString("%.2f m", comment: ""), locale: .current, meters)
        }
        let inches = meters / 0.0254
        let feet = Int(inches / 12)
        return feet > 0
            ? String(format: "%d′ %.1f″", locale: .current, feet, inches - Float(feet * 12))
            : String(format: "%.1f″", locale: .current, inches)
    }
}

struct BeamMetalMarks {
    var model = matrix_identity_float4x4

    static func pipeTracks(_ snapshot: BeamLivePipeObservations.Snapshot) -> Self {
        let tracks = snapshot.tracks
        var marks = Self()
        func add(_ tracks: [BeamLivePipeTracker.Track], color: SIMD4<Float>) {
            guard !tracks.isEmpty else { return }
            let vertices = tracks.flatMap { track in
                let axis = snapshot.projectAxes[track.id] ?? BeamLivePipeAlignment.Axis(measured: track.fit)
                return [SIMD4(axis.start, 1), SIMD4(axis.end, 1)]
            }
            marks.shapes.append(BeamMetalMark(vertices: vertices, color: color, isLine: true))
        }
        add(tracks.filter(\.isConfirmed), color: SIMD4(0.48, 0.98, 0.90, 1))
        add(tracks.filter { !$0.isConfirmed }, color: SIMD4(1, 0.76, 0.31, 0.75))
        marks.shapes.append(contentsOf: equipmentShapes(snapshot.equipment))
        marks.shapes.append(contentsOf: topologyShapes(snapshot))
        return marks
    }

    static func topologyShapes(_ snapshot: BeamLivePipeObservations.Snapshot) -> [BeamMetalMark] {
        let confirmed = snapshot.tracks.filter(\.isConfirmed)
        guard !confirmed.isEmpty else { return [] }
        let occupied = BeamLivePipeTopology.equipmentPorts(snapshot.equipment).union(snapshot.joints.flatMap(\.ports))
        let circle = (0...8).map { index in
            let angle = Float(index) * Float.pi / 4
            return SIMD2(cos(angle), sin(angle))
        }
        var endpoints: [SIMD4<Float>] = []
        for track in confirmed {
            let axis = snapshot.projectAxes[track.id] ?? BeamLivePipeAlignment.Axis(measured: track.fit)
            let direction = simd_normalize(axis.end - axis.start)
            let seed = abs(direction.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let radius = min(0.035, max(0.015, track.fit.outsideDiameter * 0.30))
            let u = simd_normalize(simd_cross(direction, seed)) * radius
            let v = simd_cross(direction, u)
            let ports: [(BeamPipeNetwork.Port.Location, SIMD3<Float>)] = [(.start, axis.start), (.end, axis.end)]
            for (location, center) in ports where !occupied.contains(.init(trackID: track.id, location: location)) {
                let points = circle.map { SIMD4(center + $0.x * u + $0.y * v, 1) }
                for i in 1..<points.count {
                    endpoints.append(points[i - 1])
                    endpoints.append(points[i])
                }
            }
        }
        var connections: [SIMD4<Float>] = []
        let measured = Dictionary(uniqueKeysWithValues: confirmed.map { ($0.id, $0.fit) })
        for joint in snapshot.joints {
            guard let path = joint.path(in: measured) else { continue }
            for dash in 0..<6 {
                let start = Float(dash) / 6
                let end = min(1, start + 0.10)
                connections.append(SIMD4(path.station(start).center, 1))
                connections.append(SIMD4(path.station(end).center, 1))
            }
        }
        var shapes: [BeamMetalMark] = []
        if !endpoints.isEmpty {
            shapes.append(BeamMetalMark(vertices: endpoints, color: SIMD4(0.72, 0.59, 1, 0.85), isLine: true))
        }
        if !connections.isEmpty {
            shapes.append(BeamMetalMark(vertices: connections, color: SIMD4(1, 0.76, 0.31, 1), isLine: true))
        }
        return shapes
    }

    static func equipmentShapes(_ equipment: [BeamPipeEquipment],
                                color: SIMD4<Float> = SIMD4(1, 0.76, 0.31, 0.90)) -> [BeamMetalMark] {
        guard !equipment.isEmpty else { return [] }
        var outline: [SIMD4<Float>] = []
        var pipePorts: [SIMD4<Float>] = []
        for box in equipment {
            let corners = box.corners.map { SIMD4($0, 1) }
            for (index, corner) in corners.enumerated() {
                for bit in [1, 2, 4] where index & bit == 0 {
                    outline.append(corner)
                    outline.append(corners[index | bit])
                }
            }
            for port in box.ports {
                pipePorts.append(SIMD4(port.position, 1))
                pipePorts.append(SIMD4(port.position + 0.16 * port.outward, 1))
            }
        }
        return [BeamMetalMark(vertices: outline, color: color, isLine: true),
                BeamMetalMark(vertices: pipePorts, color: SIMD4(0.48, 0.98, 0.90, 1), isLine: true)]
    }

    var shapes: [BeamMetalMark] = []
    var labels: [Int32: BeamMetalLabel] = [:]
    var points: [SIMD4<Float>] = []
}

func beamDistanceSquaredToSegment(_ point: SIMD2<Float>, from start: SIMD2<Float>, to end: SIMD2<Float>) -> Float {
    let direction = end - start
    let lengthSquared = simd_length_squared(direction)
    guard lengthSquared > 0 else { return simd_distance_squared(point, start) }
    let fraction = min(1, max(0, simd_dot(point - start, direction) / lengthSquared))
    return simd_distance_squared(point, start + fraction * direction)
}

struct BeamMetalCamera {
    let luma: MTLTexture
    let chroma: MTLTexture
    let scanning: Bool
    var rgbMode: UInt32? = nil
}

struct BeamMetalLiDAROverlay {
    let renderer: BeamMetalPointCloudRenderer
    let buffers: [(vertices: MTLBuffer, count: Int)]
    let model: simd_float4x4

    init(renderer: BeamMetalPointCloudRenderer, buffers: [(vertices: MTLBuffer, count: Int)],
         model: simd_float4x4 = matrix_identity_float4x4) {
        self.renderer = renderer
        self.buffers = buffers
        self.model = model
    }

    init(renderer: BeamMetalPointCloudRenderer, vertices: MTLBuffer, count: Int) {
        self.init(renderer: renderer, buffers: [(vertices, count)])
    }
}

/// Test sides of the view frustum in map coordinates, allowing for expanded point sprites.
struct BeamMetalMapFrustum {
    private let planes: [SIMD4<Float>]

    init(projection: simd_float4x4, width: Int, height: Int) {
        let rows = projection.transpose
        let x = rows.columns.0, y = rows.columns.1, w = rows.columns.3
        // The coverage shader draws point sprites up to 48 pixels across.
        let horizontal = w * (1 + 64 / Float(width))
        let vertical = w * (1 + 64 / Float(height))
        planes = [horizontal + x, horizontal - x, vertical + y, vertical - y]
    }

    func intersects(_ block: SIMD3<Int32>) -> Bool {
        let size = BeamSpatialPointMap.blockSize
        let center = (SIMD3<Float>(block) + SIMD3(repeating: 0.5)) * size
        for plane in planes {
            let normal = SIMD3(plane.x, plane.y, plane.z)
            let axisLengths = simd_abs(normal)
            let radius = simd_dot(axisLengths, SIMD3(repeating: size * 0.5 + 0.001))
            let rounding = (simd_dot(axisLengths, simd_abs(center)) + abs(plane.w)) * 0.000_001
            if simd_dot(normal, center) + plane.w + radius < -rounding { return false }
        }
        return true
    }
}

struct BeamMetalCoverageOverlay {
    let buffers: [(vertices: MTLBuffer, count: Int)]
    let depth: MTLTexture
    let confidence: MTLTexture
    var filter = BeamDepthFilter()
    var model = matrix_identity_float4x4
    var showsUnrecordedCoverage = true
    var validatesLivePoints = false
    var coverageWindow: BeamSpatialPointMap.CoverageWindow?
    var archiveFromImageDepth = matrix_identity_float4x4

    var shaderFilter: SIMD3<Float> {
        let threshold = (Float(max(1, filter.confidence)) - 0.5) / 255
        return SIMD3(filter.minimum, filter.maximum, threshold)
    }
}

struct BeamMetalMeshPatch {
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let indexCount: Int
    let indexType: MTLIndexType
    let model: simd_float4x4

    var roughIndexCount: Int? = nil
    var segmentEdges: MTLBuffer? = nil
    var segmentEdgeVertexCount = 0

    var byteCount: Int { vertices.length + indices.length + (segmentEdges?.length ?? 0) }
}

struct BeamMetalViewOptions {
    var mode = 2
    var lighting = false
    var backfaces = true
    var wireframe = false
    var blendVertexColor = false
    var blendCameraWithMesh = true
    var eyeDomeLighting = false
}

final class BeamMetalSavedSceneRenderer {
    private let surfacePipeline: MTLRenderPipelineState
    private let makeEyeDomePipeline: () throws -> MTLRenderPipelineState
    private lazy var eyeDomePipeline = try? makeEyeDomePipeline()
    private var eyeDomeDepth: MTLTexture?
    private let pickPipeline: MTLRenderPipelineState
    private let gridPipeline: MTLRenderPipelineState
    private let liveMeshDepthPipeline: MTLRenderPipelineState
    private let pathPipeline: MTLRenderPipelineState
    private let cameraPipeline: MTLRenderPipelineState
    private let coverageMaskPipeline: MTLRenderPipelineState
    private let coverageTintPipeline: MTLRenderPipelineState
    private var coverageMask: MTLTexture?
    private let supportPipeline: MTLComputePipelineState?
    private var supportedDepth: MTLTexture?
    var precomputeCoverageSupport: Bool
    private(set) var usedPreparedCoverage = false
    var supportedDepthBytes: Int { supportedDepth?.allocatedSize ?? 0 }
    private let markPipeline: MTLRenderPipelineState
    private let markLinePipeline: MTLRenderPipelineState
    private let markPointPipeline: MTLRenderPipelineState
    private let whiteTexture: MTLTexture
    private let depth: MTLDepthStencilState
    private let overlayDepth: MTLDepthStencilState
    private let uncoveredDepth: MTLDepthStencilState
    private let coveredDepth: MTLDepthStencilState

    init(device: MTLDevice, colorFormat: MTLPixelFormat, library: MTLLibrary,
         precomputeCoverageSupport: Bool = false) throws {
        func pipeline(vertex: String, fragment: String, blend: Bool = false,
                      format: MTLPixelFormat? = nil, writesColor: Bool = true,
                      maximumMask: Bool = false) throws -> MTLRenderPipelineState {
            guard let vertex = library.makeFunction(name: vertex), let fragment = library.makeFunction(name: fragment) else {
                throw BeamMetalRendererError.missingShader
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = format ?? colorFormat
            if !writesColor { color.writeMask = [] }
            if blend {
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .sourceAlpha
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.sourceAlphaBlendFactor = .one
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            if maximumMask {
                color.isBlendingEnabled = true
                color.rgbBlendOperation = .max
                color.writeMask = .red
            }
            descriptor.depthAttachmentPixelFormat = maximumMask ? .invalid : .depth32Float
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        self.precomputeCoverageSupport = precomputeCoverageSupport
        if precomputeCoverageSupport, let function = library.makeFunction(name: "beamPrepareCoverageDepth") {
            supportPipeline = try? device.makeComputePipelineState(function: function)
        } else {
            supportPipeline = nil
        }
        surfacePipeline = try pipeline(vertex: "beamSurfaceVertex", fragment: "beamSurfaceFragment")
        makeEyeDomePipeline = {
            try pipeline(vertex: "beamCoverageScreenVertex", fragment: "beamSavedEyeDomeFragment", blend: true)
        }
        pickPipeline = try pipeline(vertex: "beamPickVertex", fragment: "beamPickFragment", format: .rgba32Float)
        gridPipeline = try pipeline(vertex: "beamGridVertex", fragment: "beamGridFragment")
        liveMeshDepthPipeline = try pipeline(vertex: "beamGridVertex", fragment: "beamGridFragment", writesColor: false)
        pathPipeline = try pipeline(vertex: "beamPathVertex", fragment: "beamGridFragment")
        cameraPipeline = try pipeline(vertex: "beamCameraVertex", fragment: "beamCameraFragment", blend: true)
        coverageMaskPipeline = try pipeline(vertex: "beamCoverageVertex", fragment: "beamCoverageFragment",
                                            format: .r8Unorm, maximumMask: true)
        coverageTintPipeline = try pipeline(vertex: "beamCoverageScreenVertex", fragment: "beamCoverageTint", blend: true)
        markPipeline = try pipeline(vertex: "beamGridVertex", fragment: "beamGridFragment", blend: true)
        markLinePipeline = try pipeline(vertex: "beamPathVertex", fragment: "beamGridFragment", blend: true)
        markPointPipeline = try pipeline(vertex: "beamMarkPointVertex", fragment: "beamMarkPointFragment", blend: true)
        func depthState(_ comparison: MTLCompareFunction, write: Bool = false) throws -> MTLDepthStencilState {
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = comparison
            descriptor.isDepthWriteEnabled = write
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else {
                throw BeamMetalRendererError.pipelineCreation
            }
            return state
        }
        depth = try depthState(.less, write: true)
        overlayDepth = try depthState(.always)
        uncoveredDepth = try depthState(.lessEqual)
        coveredDepth = try depthState(.greater)
        let whiteDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        guard let whiteTexture = device.makeTexture(descriptor: whiteDescriptor) else {
            throw BeamMetalRendererError.resourceCreation
        }
        var white: UInt32 = 0xffffffff
        whiteTexture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
        self.whiteTexture = whiteTexture
    }

    func encodePick(scene: BeamMetalScene, frame: BeamMetalFrame, options: BeamMetalViewOptions,
                    at location: SIMD2<Float>, viewport: SIMD2<Float>, easierPointCloudPicking: Bool = false,
                    radius: Int = 0, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard (0...8).contains(radius), viewport.x > 0, viewport.y > 0,
              (0...1).contains(location.x), (0...1).contains(location.y) else { return nil }
        let device = commandBuffer.device
        let side = 2 * radius + 1
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: side, height: side, mipmapped: false)
        colorDescriptor.usage = .renderTarget
        colorDescriptor.storageMode = .shared
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: side, height: side, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        guard let target = device.makeTexture(descriptor: colorDescriptor),
              let depthTarget = device.makeTexture(descriptor: depthDescriptor) else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 0)
        pass.depthAttachment.texture = depthTarget
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        defer { encoder.endEncoding() }
        encoder.setRenderPipelineState(pickPipeline)
        encoder.setDepthStencilState(depth)
        encoder.setFrontFacing(.counterClockwise)

        // One texel in the pick target covers one pixel in the displayed scene.
        let scale = viewport / Float(side)
        let ndc = Self.normalizedClipPosition(location)
        var crop = matrix_identity_float4x4
        crop.columns.0.x = scale.x
        crop.columns.1.y = scale.y
        crop.columns.3.x = -ndc.x * scale.x
        crop.columns.3.y = -ndc.y * scale.y
        let projection = crop * frame.projection
        let hasMesh = options.mode != 0 && scene.surfaces.contains { $0.triangles != nil }
        var settings = SIMD4<UInt32>(0, 0, hasMesh ? 0 : 1, 0)
        let pointDiameter = UInt32(max(1, min(180, frame.pointSize * (easierPointCloudPicking ? 10 : 1))))
        for surface in scene.surfaces {
            encoder.setVertexBuffer(surface.vertices, offset: 0, index: 0)
            var vertexLayout = surface.vertexLayout.rawValue
            encoder.setVertexBytes(&vertexLayout, length: MemoryLayout<UInt32>.stride, index: 4)
            var model = surface.model
            var transform = projection * model
            encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setVertexBytes(&model, length: MemoryLayout<simd_float4x4>.stride, index: 5)
            if options.mode != 0, let indices = surface.triangles {
                settings.w = 0
                encoder.setVertexBytes(&settings, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
                encoder.setCullMode(options.backfaces ? .none : .back)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: surface.indexCount, indexType: .uint32,
                                              indexBuffer: indices, indexBufferOffset: 0)
            } else {
                settings.w = pointDiameter
                encoder.setVertexBytes(&settings, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
                encoder.setCullMode(.none)
                encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: surface.vertexCount)
            }
        }
        return target
    }

    static func worldPoint(at location: SIMD2<Float>, in frame: BeamMetalFrame, depth: Float) -> SIMD3<Float>? {
        guard depth.isFinite, depth >= 0, depth < 1 else { return nil }
        let ndc = normalizedClipPosition(location)
        let point = simd_inverse(frame.projection) * SIMD4(ndc.x, ndc.y, depth, 1)
        guard abs(point.w) > .ulpOfOne else { return nil }
        let world = SIMD3(point.x, point.y, point.z) / point.w
        return world.x.isFinite && world.y.isFinite && world.z.isFinite ? world : nil
    }

    static func pickedPosition(from target: MTLTexture, at point: SIMD2<Float>, viewport: SIMD2<Float>,
                               frame: BeamMetalFrame) -> SIMD3<Float>? {
        let side = target.width
        let radius = side / 2
        var pixels = [SIMD4<Float>](repeating: SIMD4(0, 0, 1, 0), count: side * side)
        pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: side * MemoryLayout<SIMD4<Float>>.stride,
                            from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
        }
        func position(at index: Int, location: SIMD2<Float>) -> SIMD3<Float>? {
            let pixel = pixels[index]
            if pixel.w > 0.5 { return SIMD3(pixel.x, pixel.y, pixel.z) }
            return worldPoint(at: location, in: frame, depth: pixel.z)
        }
        let center = radius * side + radius
        if radius == 0 { return position(at: center, location: point) }

        struct Sample {
            let index: Int
            let offset: SIMD2<Int>
            let depth: Float
            var distanceSquared: Int { offset.x * offset.x + offset.y * offset.y }
        }
        func prefer(_ a: Sample, _ b: Sample) -> Bool {
            a.distanceSquared == b.distanceSquared ? a.depth < b.depth : a.distanceSquared < b.distanceSquared
        }
        var samples: [Sample] = []
        for (index, pixel) in pixels.enumerated() {
            var depth = pixel.z
            if pixel.w > 0.5 {
                let clip = frame.projection * pixel
                depth = clip.z / clip.w
            }
            guard depth >= 0, depth < 1 else { continue }
            let offset = SIMD2(index % side - radius, index / side - radius)
            let sample = Sample(index: index, offset: offset, depth: depth)
            let location = point + SIMD2<Float>(offset) / viewport
            if sample.distanceSquared <= radius * radius, (0...1).contains(location.x), (0...1).contains(location.y) {
                samples.append(sample)
            }
        }
        guard var selected = samples.min(by: prefer) else { return nil }

        // At a silhouette the tap can cover both the object and a wall behind it.
        // A separate foreground layer must cover adjacent texels to capture the tap.
        let ordered = samples.sorted { $0.depth < $1.depth }
        let toEye = frame.view * simd_inverse(frame.projection)
        let ndc = normalizedClipPosition(point)
        func eyeZ(_ depth: Float) -> Float {
            let p = toEye * SIMD4(ndc.x, ndc.y, depth, 1)
            return p.z / p.w
        }
        for i in ordered.indices.dropFirst() {
            let previous = ordered[i - 1]
            if previous.depth >= selected.depth { break }
            let z = eyeZ(previous.depth)
            guard abs(eyeZ(ordered[i].depth) - z) > max(0.05, 0.02 * abs(z)) else { continue }
            let front = ordered[..<i]
            let indices = Set(front.map(\.index))
            let supported = front.filter { sample in
                let x = sample.index % side, y = sample.index / side
                let across = (x > 0 && indices.contains(sample.index - 1)) || (x + 1 < side && indices.contains(sample.index + 1))
                let down = (y > 0 && indices.contains(sample.index - side)) || (y + 1 < side && indices.contains(sample.index + side))
                return across && down
            }
            if let foreground = supported.min(by: prefer) { selected = foreground }
            break
        }
        let location = point + SIMD2<Float>(selected.offset) / viewport
        return position(at: selected.index, location: location)
    }

    private static func normalizedClipPosition(_ point: SIMD2<Float>) -> SIMD2<Float> {
        SIMD2(point.x * 2 - 1, 1 - point.y * 2)
    }

    private func shadedDepth(matching target: MTLTexture) -> MTLTexture? {
        if let current = eyeDomeDepth, current.width == target.width, current.height == target.height {
            return current
        }
        eyeDomeDepth = nil
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
                                                                  width: target.width, height: target.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        eyeDomeDepth = target.device.makeTexture(descriptor: descriptor)
        return eyeDomeDepth
    }

    func encode(scene: BeamMetalScene, frame: BeamMetalFrame, options: BeamMetalViewOptions,
                camera: BeamMetalCamera? = nil, marks: BeamMetalMarks = BeamMetalMarks(),
                lidar: BeamMetalLiDAROverlay? = nil, liveMesh: [BeamMetalMeshPatch] = [],
                coverage: BeamMetalCoverageOverlay? = nil, screenEffects: Bool = true, pass: MTLRenderPassDescriptor,
                commandBuffer: MTLCommandBuffer) throws {
        var preparedDepth: MTLTexture?
        let mask: MTLTexture?
        let coverageTarget = frame.cameraUVs.count == 4 ? pass.colorAttachments[0].texture : nil
        if let coverage, coverage.showsUnrecordedCoverage, let coverageTarget {
            // Keep the camera and tools responsive if an optional coverage texture cannot be allocated.
            mask = try? encodeCoverageMask(coverage, frame: frame, target: coverageTarget, commandBuffer: commandBuffer)
            if mask != nil, precomputeCoverageSupport {
                preparedDepth = prepareCoverageDepth(coverage, commandBuffer: commandBuffer)
            }
        } else {
            mask = nil
        }
        usedPreparedCoverage = preparedDepth != nil
        pass.colorAttachments[0].clearColor = frame.background
        var scenePass = pass
        var shading: (MTLTexture, MTLRenderPipelineState)?
        if screenEffects && options.eyeDomeLighting && options.mode == 0,
           camera == nil, lidar == nil, coverage == nil, liveMesh.isEmpty, frame.cameraUVs.isEmpty,
           !frame.showTrace, !frame.showGrid, !frame.showGraph,
           !scene.surfaces.isEmpty, scene.surfaces.allSatisfy({ $0.triangles == nil }),
           let target = pass.colorAttachments[0].texture, target.sampleCount == 1,
           pass.depthAttachment.loadAction == .clear, pass.depthAttachment.storeAction == .dontCare,
           let pipeline = eyeDomePipeline, let readable = shadedDepth(matching: target),
           let copy = pass.copy() as? MTLRenderPassDescriptor {
            copy.colorAttachments[0].storeAction = .store
            copy.depthAttachment.texture = readable
            copy.depthAttachment.storeAction = .store
            scenePass = copy
            shading = (readable, pipeline)
        } else if screenEffects {
            eyeDomeDepth = nil
        }
        guard var encoder = commandBuffer.makeRenderCommandEncoder(descriptor: scenePass) else {
            throw BeamMetalRendererError.resourceCreation
        }
        let camera = frame.cameraUVs.count == 4 ? camera : nil
        let blendCameraWithMesh = camera != nil && options.blendCameraWithMesh && options.mode != 0 &&
            scene.surfaces.contains { $0.triangles != nil }

        func drawCamera(_ camera: BeamMetalCamera, depthState: MTLDepthStencilState, colorMode: UInt32) {
            var mode = colorMode
            encoder.setDepthStencilState(depthState)
            encoder.setRenderPipelineState(cameraPipeline)
            encoder.setCullMode(.none)
            encoder.setTriangleFillMode(.fill)
            frame.cameraUVs.withUnsafeBytes { bytes in
                encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            encoder.setFragmentTexture(camera.luma, index: 0)
            encoder.setFragmentTexture(camera.chroma, index: 1)
            encoder.setFragmentBytes(&mode, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        if let camera, !blendCameraWithMesh {
            drawCamera(camera, depthState: overlayDepth, colorMode: camera.rgbMode ?? (camera.scanning ? 1 : 0))
        }
        if !liveMesh.isEmpty {
            let target = pass.colorAttachments[0].texture
            let viewport = SIMD2(Float(target?.width ?? 1), Float(target?.height ?? 1))
            encodeLiveMesh(liveMesh, viewProjection: frame.projection, viewport: viewport, into: encoder)
        }
        if let lidar {
            let projection = frame.projection * lidar.model
            var livePointDepth: BeamMetalLivePointDepth?
            var mapOcclusion: BeamMetalMapOcclusion?
            if let coverage, let coverageTarget {
                if coverage.validatesLivePoints {
                    livePointDepth = BeamMetalLivePointDepth(depth: coverage.depth, confidence: coverage.confidence,
                                                             cameraUVs: frame.cameraUVs, filter: coverage.shaderFilter)
                } else {
                    // Stored map colors stay visible unless a reliable nearer surface occludes them.
                    mapOcclusion = BeamMetalMapOcclusion(depth: coverage.depth, confidence: coverage.confidence,
                                                         cameraUVs: frame.cameraUVs,
                                                         inverseViewport: 1 / SIMD2(Float(coverageTarget.width), Float(coverageTarget.height)),
                                                         confidenceThreshold: coverage.shaderFilter.z)
                }
            }
            for (vertices, count) in lidar.buffers {
                lidar.renderer.encode(buffer: vertices, count: count, viewProjection: projection,
                                      pointSize: coverage == nil ? 8 : 5, liveDepth: livePointDepth, mapOcclusion: mapOcclusion,
                                      into: encoder)
            }
        }
        encoder.setDepthStencilState(depth)

        if frame.showGrid, camera == nil, let grid = scene.grid {
            var transform = frame.projection * frame.gridModel
            var color = SIMD4(frame.gridColor.x, frame.gridColor.y, frame.gridColor.z, Float(1))
            encoder.setRenderPipelineState(gridPipeline)
            encoder.setVertexBuffer(grid, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: scene.gridCount)
        }

        let target = pass.colorAttachments[0].texture
        var inverseViewport = SIMD2(3 / Float(target?.width ?? 1), 3 / Float(target?.height ?? 1))
        var projection = frame.projection

        if frame.showTrace || frame.showGraph {
            encoder.setRenderPipelineState(pathPipeline)
            encoder.setVertexBytes(&projection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setVertexBytes(&inverseViewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
            for layer in [BeamMetalPathLayer.trace, .neighbors, .loopClosures] {
                guard (layer == .trace ? frame.showTrace : frame.showGraph), let path = scene.paths[layer] else { continue }
                var color = layer.color
                encoder.setVertexBuffer(path.buffer, offset: 0, index: 0)
                encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: path.vertexCount / 2 * 6)
            }
        }

        encoder.setRenderPipelineState(surfacePipeline)
        encoder.setFrontFacing(.counterClockwise)
        for surface in scene.surfaces {
            var surfaceProjection = projection * surface.model
            let viewZ = SIMD4(frame.viewZ.x, frame.viewZ.y, frame.viewZ.z, 0)
            var viewZAndPointSize = SIMD4(dot(viewZ, surface.model.columns.0),
                                          dot(viewZ, surface.model.columns.1),
                                          dot(viewZ, surface.model.columns.2), max(1, frame.pointSize))
            encoder.setVertexBytes(&surfaceProjection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setVertexBytes(&viewZAndPointSize, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            let useMesh = options.mode != 0 && surface.triangles != nil
            let texture = useMesh && options.mode == 2 ? surface.texture : nil
            var settings = SIMD4<UInt32>(texture != nil ? 1 : 0, options.lighting ? 1 : 0,
                                         options.blendVertexColor ? 1 : 0, 0)
            var gains = SIMD4(surface.gains.x, surface.gains.y, surface.gains.z, Float(1))
            encoder.setVertexBuffer(surface.vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&settings, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 3)
            var vertexLayout = surface.vertexLayout.rawValue
            encoder.setVertexBytes(&vertexLayout, length: MemoryLayout<UInt32>.stride, index: 4)
            encoder.setFragmentBytes(&settings, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
            encoder.setFragmentBytes(&gains, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setFragmentTexture(texture ?? whiteTexture, index: 0)
            if useMesh, let triangles = surface.triangles {
                encoder.setCullMode(options.backfaces ? .none : .back)
                encoder.setTriangleFillMode(options.wireframe ? .lines : .fill)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: surface.indexCount, indexType: .uint32,
                                              indexBuffer: triangles, indexBufferOffset: 0)
            } else {
                encoder.setCullMode(.none)
                encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: surface.vertexCount)
            }
        }

        if let camera, blendCameraWithMesh {
            // The camera quad is at the far plane. Compare it against scene depth to
            // color the mapped area and tint the area the mesh hasn't reached yet.
            drawCamera(camera, depthState: uncoveredDepth, colorMode: camera.scanning ? 1 : 0)
            if camera.scanning {
                drawCamera(camera, depthState: coveredDepth, colorMode: 2)
            }
        }

        if let mask, let coverage, let coverageTarget {
            encoder.setRenderPipelineState(coverageTintPipeline)
            encoder.setDepthStencilState(overlayDepth)
            encoder.setCullMode(.none)
            encoder.setTriangleFillMode(.fill)
            encoder.setFragmentTexture(mask, index: 0)
            var prepared: UInt32 = preparedDepth == nil ? 0 : 1
            encoder.setFragmentBytes(&prepared, length: MemoryLayout<UInt32>.stride, index: 6)
            encoder.setFragmentTexture(preparedDepth ?? coverage.depth, index: 1)
            encoder.setFragmentTexture(coverage.confidence, index: 2)
            frame.cameraUVs.withUnsafeBytes { bytes in
                encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
            }
            var inverseViewport = 1 / SIMD2(Float(coverageTarget.width), Float(coverageTarget.height))
            var filter = SIMD4(coverage.shaderFilter, 1 / BeamSpatialPointMap.blockSize)
            encoder.setFragmentBytes(&inverseViewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            encoder.setFragmentBytes(&filter, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            var bounds = coverage.coverageWindow?.originAndSide ?? .zero
            var archiveFromImageDepth = coverage.archiveFromImageDepth
            encoder.setFragmentBytes(&bounds, length: MemoryLayout<SIMD4<Int32>>.stride, index: 3)
            encoder.setFragmentBytes(&archiveFromImageDepth, length: MemoryLayout<simd_float4x4>.stride, index: 4)
            if let window = coverage.coverageWindow {
                window.omittedBlocks.withUnsafeBytes { bytes in
                    encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 5)
                }
            } else {
                var empty: UInt32 = 0
                encoder.setFragmentBytes(&empty, length: MemoryLayout<UInt32>.stride, index: 5)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }

        if let (readable, pipeline) = shading {
            // Store the original cloud once. Shade the color target before marks,
            // without binding the depth texture to the pick or measurement path.
            encoder.endEncoding()
            guard let overlay = pass.copy() as? MTLRenderPassDescriptor else {
                throw BeamMetalRendererError.resourceCreation
            }
            overlay.colorAttachments[0].loadAction = .load
            guard let next = commandBuffer.makeRenderCommandEncoder(descriptor: overlay) else {
                throw BeamMetalRendererError.resourceCreation
            }
            encoder = next
            let inverse = projection.inverse
            var coefficients = SIMD2(inverse.columns.2.w, inverse.columns.3.w)
            if !coefficients.x.isFinite || !coefficients.y.isFinite || coefficients.x >= 0 {
                coefficients = SIMD2(-1, 2) // Orthographic depth is linear.
            }
            encoder.setDepthStencilState(overlayDepth)
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(readable, index: 0)
            encoder.setFragmentBytes(&coefficients, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        defer { encoder.endEncoding() }
        encoder.setDepthStencilState(overlayDepth)
        encoder.setCullMode(.none)
        encoder.setTriangleFillMode(.fill)
        var markProjection = projection * marks.model
        for mark in marks.shapes {
            var color = mark.color
            encoder.setRenderPipelineState(mark.isLine ? markLinePipeline : markPipeline)
            encoder.setVertexBytes(&markProjection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            if mark.isLine {
                encoder.setVertexBytes(&inverseViewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
            }
            encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            try mark.vertices.withUnsafeBytes { bytes in
                guard let start = bytes.baseAddress, !bytes.isEmpty else { return }
                if bytes.count <= 4096 {
                    encoder.setVertexBytes(start, length: bytes.count, index: 0)
                } else {
                    guard let buffer = commandBuffer.device.makeBuffer(bytes: start, length: bytes.count) else {
                        throw BeamMetalRendererError.resourceCreation
                    }
                    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
                }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0,
                                       vertexCount: mark.isLine ? mark.vertices.count / 2 * 6 : mark.vertices.count)
            }
        }
        if !marks.points.isEmpty {
            guard let points = marks.points.withUnsafeBytes({
                commandBuffer.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)
            }) else { throw BeamMetalRendererError.resourceCreation }
            var pointSize: Float = Float(target?.width ?? 390) / 48
            encoder.setRenderPipelineState(markPointPipeline)
            encoder.setVertexBuffer(points, offset: 0, index: 0)
            encoder.setVertexBytes(&markProjection, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            encoder.setVertexBytes(&pointSize, length: MemoryLayout<Float>.stride, index: 2)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: marks.points.count)
        }
    }

    /// Reuse the allocation only. Recompute all sensor pixels for the current frame and filter.
    /// The full-size recorded mask, occlusion tests and camera coordinates stay unchanged.
    private func prepareCoverageDepth(_ coverage: BeamMetalCoverageOverlay,
                                      commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        let width = coverage.depth.width, height = coverage.depth.height
        guard let pipeline = supportPipeline,
              coverage.confidence.width == width, coverage.confidence.height == height else { return nil }
        if supportedDepth?.width != width || supportedDepth?.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float,
                                                                      width: width, height: height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            supportedDepth = commandBuffer.device.makeTexture(descriptor: descriptor)
        }
        // If the optional resources are unavailable, run the original per-fragment test.
        guard let output = supportedDepth, let encoder = commandBuffer.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(coverage.depth, index: 0)
        encoder.setTexture(coverage.confidence, index: 1)
        encoder.setTexture(output, index: 2)
        var filter = coverage.shaderFilter
        encoder.setBytes(&filter, length: MemoryLayout<SIMD3<Float>>.stride, index: 0)
        let w = pipeline.threadExecutionWidth
        let h = min(8, pipeline.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreadgroups(MTLSize(width: (width + w - 1) / w, height: (height + h - 1) / h, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        return output
    }

    private func encodeCoverageMask(_ coverage: BeamMetalCoverageOverlay, frame: BeamMetalFrame,
                                    target: MTLTexture, commandBuffer: MTLCommandBuffer) throws -> MTLTexture {
        if coverageMask?.width != target.width || coverageMask?.height != target.height {
            let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: target.width,
                                                                        height: target.height, mipmapped: false)
            description.storageMode = .private
            description.usage = [.renderTarget, .shaderRead]
            coverageMask = commandBuffer.device.makeTexture(descriptor: description)
        }
        guard let mask = coverageMask else { throw BeamMetalRendererError.resourceCreation }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = mask
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw BeamMetalRendererError.resourceCreation
        }
        defer { encoder.endEncoding() }
        let viewport = SIMD2(Float(target.width), Float(target.height))
        var transform = frame.projection * coverage.model
        // The projection's screen rows provide focal length in pixels even when the view rotates.
        let first = SIMD3(transform.columns.0.x, transform.columns.1.x, transform.columns.2.x)
        let second = SIMD3(transform.columns.0.y, transform.columns.1.y, transform.columns.2.y)
        // The feathered disks overlap at corners between neighboring 25 mm cells on a measured surface.
        var footprint = 0.045 * 0.5 * max(viewport.x * length(first), viewport.y * length(second))
        var inverseViewport = 1 / viewport
        var filter = coverage.shaderFilter
        encoder.setRenderPipelineState(coverageMaskPipeline)
        encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.setVertexBytes(&footprint, length: MemoryLayout<Float>.stride, index: 2)
        frame.cameraUVs.withUnsafeBytes { bytes in
            encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        }
        encoder.setFragmentBytes(&inverseViewport, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        encoder.setFragmentBytes(&filter, length: MemoryLayout<SIMD3<Float>>.stride, index: 2)
        encoder.setFragmentTexture(coverage.depth, index: 0)
        encoder.setFragmentTexture(coverage.confidence, index: 1)
        for (vertices, count) in coverage.buffers {
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
        }
        return mask
    }

    private func encodeLiveMesh(_ patches: [BeamMetalMeshPatch], viewProjection: simd_float4x4,
                                viewport: SIMD2<Float>, into encoder: MTLRenderCommandEncoder) {
        encoder.setCullMode(.none)

        func bind(_ patch: BeamMetalMeshPatch) {
            var transform = viewProjection * patch.model
            encoder.setVertexBuffer(patch.vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        }

        // The complete geometry still hides lines behind measured surfaces.
        var depthPassColor = SIMD4<Float>.zero
        encoder.setFragmentBytes(&depthPassColor, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setRenderPipelineState(liveMeshDepthPipeline)
        encoder.setDepthStencilState(depth)
        encoder.setTriangleFillMode(.fill)
        for patch in patches {
            bind(patch)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: patch.indexCount, indexType: patch.indexType,
                                          indexBuffer: patch.indices, indexBufferOffset: 0)
        }

        encoder.setDepthStencilState(uncoveredDepth)
        encoder.setDepthBias(-1, slopeScale: -1, clamp: 0)
        var outlineWidth = SIMD2<Float>(repeating: 2) / viewport
        for patch in patches {
            bind(patch)
            let roughCount = patch.roughIndexCount ?? patch.indexCount
            if roughCount > 0 {
                encoder.setRenderPipelineState(markPipeline)
                var color = SIMD4<Float>(0.9, 0.9, 0.9, patch.roughIndexCount == nil ? 0.65 : 0.26)
                encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.setTriangleFillMode(.lines)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: roughCount, indexType: patch.indexType,
                                              indexBuffer: patch.indices, indexBufferOffset: 0)
            }
            if let edges = patch.segmentEdges, patch.segmentEdgeVertexCount > 0 {
                var color = SIMD4<Float>(0.95, 0.95, 0.95, 0.82)
                encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                encoder.setRenderPipelineState(markLinePipeline)
                encoder.setTriangleFillMode(.fill)
                encoder.setVertexBuffer(edges, offset: 0, index: 0)
                encoder.setVertexBytes(&outlineWidth, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: patch.segmentEdgeVertexCount / 2 * 6)
            }
        }
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
        encoder.setTriangleFillMode(.fill)
    }
}

/// Commands already committed to this queue finish before the marker completes.
func beamAfterRenderCommands(on queue: MTLCommandQueue, _ completion: @escaping () -> Void) -> Bool {
    guard let marker = queue.makeCommandBuffer() else { return false }
    marker.addCompletedHandler { _ in completion() }
    marker.commit()
    return true
}

#if os(iOS)
import ARKit
import CoreVideo
import MetalKit

private struct BeamLivePlane {
    var origin: SIMD4<Float>
    var normal: SIMD4<Float>
    var tangent: SIMD4<Float>
    var bitangent: SIMD4<Float>
}

private extension BeamLivePlane {
    init?(anchor: ARPlaneAnchor) {
        let boundary = anchor.geometry.boundaryVertices
        guard let first = boundary.first else { return nil }
        var minimum = SIMD2(first.x, first.z)
        var maximum = minimum
        for vertex in boundary.dropFirst() {
            let point = SIMD2(vertex.x, vertex.z)
            minimum = simd_min(minimum, point)
            maximum = simd_max(maximum, point)
        }
        let size = maximum - minimum
        guard size.x >= 0.18, size.y >= 0.18, size.x * size.y >= 0.18 else { return nil }
        let center = (minimum + maximum) * 0.5
        let transform = anchor.transform
        self.init(origin: transform * SIMD4(center.x, 0, center.y, 1),
                  normal: transform.columns.1,
                  tangent: SIMD4(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z, size.x * 0.5),
                  bitangent: SIMD4(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z, size.y * 0.5))
    }
}

private struct BeamLiveMeshInput {
    private var vertices: [SIMD4<Float>]
    private var indices: [UInt32]

    init?(anchor: ARMeshAnchor, availableBytes: Int) {
        let source = anchor.geometry.vertices
        let faces = anchor.geometry.faces
        guard source.format == .float3, source.count > 0, faces.count > 0, faces.indexCountPerPrimitive == 3,
              faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4 else { return nil }
        let indexCount = faces.count * 3
        guard source.count * MemoryLayout<SIMD4<Float>>.stride + indexCount * 4 <= availableBytes,
              indexCount * faces.bytesPerIndex <= faces.buffer.length,
              source.offset + (source.count - 1) * source.stride + 12 <= source.buffer.length else { return nil }

        let transform = anchor.transform
        let positions = source.buffer.contents().advanced(by: source.offset)
        vertices = (0..<source.count).map { index in
            let bytes = positions.advanced(by: index * source.stride)
            return transform * SIMD4(bytes.loadUnaligned(as: Float.self),
                                     bytes.loadUnaligned(fromByteOffset: 4, as: Float.self),
                                     bytes.loadUnaligned(fromByteOffset: 8, as: Float.self), 1)
        }
        let indexBytes = faces.buffer.contents()
        if faces.bytesPerIndex == 2 {
            indices = (0..<indexCount).map { UInt32(indexBytes.load(fromByteOffset: $0 * 2, as: UInt16.self)) }
        } else {
            indices = Array(UnsafeBufferPointer(start: indexBytes.assumingMemoryBound(to: UInt32.self), count: indexCount))
        }
        guard indices.allSatisfy({ Int($0) < vertices.count }) else { return nil }
    }

    mutating func makePatch(device: MTLDevice, planes: [BeamLivePlane], availableBytes: Int) -> BeamMetalMeshPatch? {
        let indexCount = indices.count
        let outline = planarOutline(near: planes)
        let outlineCount = outline.edges.count
        let outlines = outline.edges
        let roughCount = outline.roughIndexCount
        let refinedCount = indexCount
        guard refinedCount > 0, refinedCount <= indexCount, roughCount <= refinedCount,
              outlineCount <= outlines.count,
              (vertices.count + outlineCount) * MemoryLayout<SIMD4<Float>>.stride + refinedCount * 4 <= availableBytes else {
            return nil
        }
        let positionBuffer = vertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }
        let indexBuffer = indices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: refinedCount * MemoryLayout<UInt32>.stride,
                              options: .storageModeShared)
        }
        guard let positionBuffer, let indexBuffer else { return nil }
        var patch = BeamMetalMeshPatch(vertices: positionBuffer, indices: indexBuffer, indexCount: refinedCount,
                                       indexType: .uint32, model: matrix_identity_float4x4, roughIndexCount: roughCount)
        if outlineCount > 0 {
            let endpoints = outlines.prefix(outlineCount).map { vertices[Int($0)] }
            patch.segmentEdges = endpoints.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
            guard patch.segmentEdges != nil else { return nil }
            patch.segmentEdgeVertexCount = outlineCount
        }
        return patch
    }
    /// Draw only the observed perimeter where ARKit has a stable planar fit.
    /// Retain all measured triangles for occlusion and keep wireframe for rough areas.
    private mutating func planarOutline(near planes: [BeamLivePlane]) -> (edges: [UInt32], roughIndexCount: Int) {
        struct Edge: Hashable {
            let low: UInt32
            let high: UInt32
            init(_ a: UInt32, _ b: UInt32) { low = min(a, b); high = max(a, b) }
        }
        var counts: [Edge: Int] = [:]
        var rough: [UInt32] = [], planar: [UInt32] = []
        for index in stride(from: 0, to: indices.count, by: 3) {
            let a = indices[index], b = indices[index + 1], c = indices[index + 2]
            let positions = [vertices[Int(a)], vertices[Int(b)], vertices[Int(c)]]
            let u = positions[1] - positions[0], v = positions[2] - positions[0]
            let cross = simd_cross(SIMD3(u.x, u.y, u.z), SIMD3(v.x, v.y, v.z))
            let length = simd_length(cross)
            let matches = length > 0 && planes.contains { plane in
                let normal = SIMD3(plane.normal.x, plane.normal.y, plane.normal.z)
                return abs(simd_dot(normal, cross)) >= 0.98 * length && positions.allSatisfy {
                    let delta = $0 - plane.origin
                    let tangent = SIMD4(plane.tangent.x, plane.tangent.y, plane.tangent.z, 0)
                    let bitangent = SIMD4(plane.bitangent.x, plane.bitangent.y, plane.bitangent.z, 0)
                    return abs(simd_dot(plane.normal, delta)) <= 0.025 &&
                        abs(simd_dot(tangent, delta)) <= plane.tangent.w + 0.05 &&
                        abs(simd_dot(bitangent, delta)) <= plane.bitangent.w + 0.05
                }
            }
            if matches {
                planar.append(contentsOf: [a, b, c])
                for edge in [Edge(a, b), Edge(b, c), Edge(c, a)] { counts[edge, default: 0] += 1 }
            } else {
                rough.append(contentsOf: [a, b, c])
            }
        }
        let roughCount = rough.count
        indices = rough + planar
        let edges = counts.filter { $0.value == 1 }.keys.flatMap { [$0.low, $0.high] }
        return (edges, roughCount)
    }

}

struct BeamScanPreview {
    let pixels: [UInt8]
    let size: Int
}

private final class BeamLoupeMetalView: MTKView {
    var drawContents: (() -> Void)?
    var optics: BeamLoupeOptics?
    private var targets: (color: MTLTexture, depth: MTLTexture)?

    func offscreenPass(matching drawable: MTLTexture) -> (MTLRenderPassDescriptor, MTLTexture)? {
        guard let device else { return nil }
        let width = drawable.width, height = drawable.height
        if targets?.color.width != width || targets?.color.height != height {
            let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorPixelFormat, width: width,
                                                                 height: height, mipmapped: false)
            color.storageMode = .private
            color.usage = [.renderTarget, .shaderRead]
            let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: depthStencilPixelFormat, width: width,
                                                                 height: height, mipmapped: false)
            depth.storageMode = .private
            depth.usage = .renderTarget
            guard let colorTarget = device.makeTexture(descriptor: color),
                  let depthTarget = device.makeTexture(descriptor: depth) else { return nil }
            targets = (colorTarget, depthTarget)
        }
        guard let targets else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        return (pass, targets.color)
    }

    override func draw(_ rect: CGRect) {
        drawContents?()
    }
}

final class BeamMetalSavedScanView: MTKView {
    private let renderer: BeamMetalSavedSceneRenderer
    private var lidarRenderer: BeamMetalPointCloudRenderer?
    private var lidarBuffer: (revision: UInt64, vertices: MTLBuffer)?
    private var lidarMapBuffers: [SIMD3<Int32>: (revision: Int64, vertices: MTLBuffer)] = [:]
    private var meshAnchors: [UUID: ARMeshAnchor] = [:]
    private var pendingMeshAnchors: [UUID: ARMeshAnchor] = [:]
    private var meshPlanes: [UUID: BeamLivePlane] = [:]
    private let meshQueue = DispatchQueue(label: "org.beam.live-mesh", qos: .userInitiated)
    private var meshWorkInFlight = false
    private var meshSession: UInt64 = 0
    private var liveMesh: [UUID: BeamMetalMeshPatch] = [:]
    private var liveMeshBytes = 0
    private let liveMeshByteLimit = 48 * 1024 * 1024
    private struct LiveLiDARFrame {
        let image: CVPixelBuffer
        let uvs: [SIMD2<Float>]
        let points: [BeamMetalPoint]
        let revision: UInt64
        let mapBlocks: [BeamSpatialPointMap.Block]?
        let mapToSession: simd_float4x4
        let viewProjection: simd_float4x4
        let showMesh: Bool
        let showMap: Bool
        let liveDepth: CVPixelBuffer?
        let liveConfidence: CVPixelBuffer?
        let coverageFilter: BeamDepthFilter
        let showsUnrecordedCoverage: Bool
        let coverageWindow: BeamSpatialPointMap.CoverageWindow?
        let archiveFromImageDepth: simd_float4x4
        let marks: BeamMetalMarks
    }
    private var liveLiDARFrame: LiveLiDARFrame?
    private let queue: MTLCommandQueue
    private var sceneFrame = BeamMetalFrame()
    private var options = BeamMetalViewOptions()
    private let cameraCache: CVMetalTextureCache
    private let inFlight = DispatchSemaphore(value: 2)
    private let loupeInFlight = DispatchSemaphore(value: 1)
    private var cameraImage: CVPixelBuffer?
    private var scanning = false
    private var marks = BeamMetalMarks()
    private var labelViews: [Int32: UILabel] = [:]
    private let crosshair = UIImageView(image: UIImage(systemName: "plus"))
    var scene: BeamMetalScene?
    var renderFailed: (() -> Void)?
    /// Optional zoom preview. The picking pass and measurement loupe always see the base scene.
    var zoomDetail: BeamMetalSurface?
    #if DEBUG || BEAM_DIAGNOSTICS
    var nextSavedRender: ((MTLCommandBufferStatus) -> Void)?
    var diagnosticFrame: BeamScanTelemetry.Draw?
    private static let compareSupport = ProcessInfo.processInfo.environment["BEAM_COVERAGE_GPU_COMPARE"] == "1"
    private var supportSample = 0
    var recordingToPresent: UUID?
    var sectionToPresent: (id: UUID, touchedAt: TimeInterval, readyAt: TimeInterval)?
    #endif

    #if DEBUG || BEAM_DIAGNOSTICS
    var diagnosticBuffers: BeamScanTelemetry.Buffers {
        var buffers = BeamScanTelemetry.Buffers()
        buffers.metalPointBufferBytes = (lidarBuffer?.vertices.length ?? 0)
            + lidarMapBuffers.values.reduce(0) { $0 + $1.vertices.length }
        buffers.metalPointBufferBytes += zoomDetail?.vertices.length ?? 0
        buffers.metalLiveMeshBytes = liveMeshBytes
        if let scene {
            var counted: Set<ObjectIdentifier> = []
            func bufferBytes(_ buffer: MTLBuffer?) -> Int {
                guard let buffer, counted.insert(ObjectIdentifier(buffer)).inserted else { return 0 }
                return buffer.length
            }
            buffers.metalSavedBufferBytes = bufferBytes(scene.grid)
            for path in scene.paths.values {
                buffers.metalSavedBufferBytes += bufferBytes(path.buffer)
            }
            for surface in scene.surfaces {
                buffers.metalSavedBufferBytes += bufferBytes(surface.vertices) + bufferBytes(surface.triangles)
                if let texture = surface.texture, counted.insert(ObjectIdentifier(texture)).inserted {
                    buffers.metalSavedTextureBytes += texture.allocatedSize
                }
            }
        }
        return buffers
    }
    #endif

    init(savedScanFrame frame: CGRect, liveCapture: Bool = false) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let library = device.makeDefaultLibrary(),
              let queue = device.makeCommandQueue() else {
            throw BeamMetalRendererError.resourceCreation
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw BeamMetalRendererError.resourceCreation
        }
        cameraCache = cache
        self.queue = queue
        renderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .bgra8Unorm, library: library,
                                                   precomputeCoverageSupport: liveCapture)
        super.init(frame: frame, device: device)
        colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .depth32Float
        isPaused = true
        enableSetNeedsDisplay = false
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        crosshair.frame.size = CGSize(width: 20, height: 20)
        crosshair.tintColor = .white
        crosshair.layer.shadowColor = UIColor.black.cgColor
        crosshair.layer.shadowOffset = .zero
        crosshair.layer.shadowRadius = 2
        crosshair.layer.shadowOpacity = 1
        crosshair.isHidden = true
        addSubview(crosshair)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Use init(savedScanFrame:)") }

    func draw(frame: BeamMetalFrame, options: BeamMetalViewOptions, cameraImage: CVPixelBuffer?,
              scanning: Bool, marks: BeamMetalMarks, showCrosshair: Bool) {
        sceneFrame = frame
        self.options = options
        self.cameraImage = cameraImage
        self.scanning = scanning
        self.marks = marks
        crosshair.center = CGPoint(x: bounds.midX, y: bounds.midY)
        crosshair.isHidden = !showCrosshair
        draw()
        self.cameraImage = nil
    }

    func discardPreview(afterSubmittedCommands completion: @escaping () -> Void) -> Bool {
        guard beamAfterRenderCommands(on: queue, completion) else { return false }
        scene = nil
        liveLiDARFrame = nil
        cameraImage = nil
        clearLiDARBuffer()
        clearLiveMesh()
        CVMetalTextureCacheFlush(cameraCache, 0)
        releaseDrawables()
        return true
    }

    func clearLiDARBuffer() {
        lidarBuffer = nil
        lidarMapBuffers.removeAll()
    }

    func updateLiveMesh(anchors: [ARAnchor]) {
        var planeChanged = false
        for anchor in anchors {
            if let mesh = anchor as? ARMeshAnchor {
                meshAnchors[mesh.identifier] = mesh
                pendingMeshAnchors[mesh.identifier] = mesh
            } else if let plane = anchor as? ARPlaneAnchor, let candidate = BeamLivePlane(anchor: plane) {
                if let current = meshPlanes[plane.identifier],
                   simd_distance(current.origin, candidate.origin) < 0.02,
                   simd_distance(current.tangent, candidate.tangent) < 0.04,
                   simd_distance(current.bitangent, candidate.bitangent) < 0.04 {
                    continue
                }
                meshPlanes[plane.identifier] = candidate
                planeChanged = true
            }
        }
        if planeChanged { pendingMeshAnchors = meshAnchors }
    }

    func removeLiveMesh(anchors: [ARAnchor]) {
        var planeRemoved = false
        for anchor in anchors {
            let id = anchor.identifier
            meshAnchors.removeValue(forKey: id)
            pendingMeshAnchors.removeValue(forKey: id)
            if let removed = liveMesh.removeValue(forKey: id) { liveMeshBytes -= removed.byteCount }
            if meshPlanes.removeValue(forKey: id) != nil { planeRemoved = true }
        }
        if planeRemoved { pendingMeshAnchors = meshAnchors }
    }

    func clearLiveMesh() {
        meshSession &+= 1
        meshAnchors.removeAll()
        pendingMeshAnchors.removeAll()
        meshPlanes.removeAll()
        liveMesh.removeAll()
        liveMeshBytes = 0
    }

    private func uploadLiveMesh(device: MTLDevice) {
        guard !meshWorkInFlight, let (id, anchor) = pendingMeshAnchors.popFirst() else { return }
        let available = liveMeshByteLimit - liveMeshBytes + (liveMesh[id]?.byteCount ?? 0)
        guard let input = BeamLiveMeshInput(anchor: anchor, availableBytes: available) else { return }
        let center = anchor.transform.columns.3
        let candidates = meshPlanes.values.sorted {
            simd_distance_squared($0.origin, center) < simd_distance_squared($1.origin, center)
        }.prefix(8)
        let planes = Array(candidates)
        let session = meshSession
        meshWorkInFlight = true
        meshQueue.async { [weak self] in
            var mesh = input
            let patch = mesh.makePatch(device: device, planes: planes, availableBytes: available)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.meshWorkInFlight = false
                guard self.meshSession == session, self.meshAnchors[id] != nil, let patch else { return }
                let previousBytes = self.liveMesh[id]?.byteCount ?? 0
                self.liveMesh[id] = patch
                self.liveMeshBytes += patch.byteCount - previousBytes
            }
        }
    }

    @discardableResult
    func drawLiDAR(image: CVPixelBuffer, uvs: [SIMD2<Float>], points: [BeamMetalPoint] = [],
                   revision: UInt64 = 0, mapBlocks: [BeamSpatialPointMap.Block]? = nil,
                   mapToSession: simd_float4x4 = matrix_identity_float4x4,
                   viewProjection: simd_float4x4 = matrix_identity_float4x4,
                   showMesh: Bool = false, showMap: Bool = false,
                   liveDepth: CVPixelBuffer? = nil, liveConfidence: CVPixelBuffer? = nil,
                   coverageFilter: BeamDepthFilter = BeamDepthFilter(), showsUnrecordedCoverage: Bool = false,
                   coverageWindow: BeamSpatialPointMap.CoverageWindow? = nil,
                   archiveFromImageDepth: simd_float4x4 = matrix_identity_float4x4,
                   marks: BeamMetalMarks = BeamMetalMarks()) -> Bool {
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return false }
        liveLiDARFrame = LiveLiDARFrame(image: image, uvs: uvs, points: points, revision: revision,
                                      mapBlocks: mapBlocks, mapToSession: mapToSession, viewProjection: viewProjection,
                                      showMesh: showMesh, showMap: showMap,
                                      liveDepth: liveDepth, liveConfidence: liveConfidence, coverageFilter: coverageFilter,
                                      showsUnrecordedCoverage: showsUnrecordedCoverage, coverageWindow: coverageWindow,
                                      archiveFromImageDepth: archiveFromImageDepth, marks: marks)
        defer { liveLiDARFrame = nil }
        draw()
        return true
    }

    private func drawLiDARFrame(_ input: LiveLiDARFrame) {
        guard let device, inFlight.wait(timeout: .now()) == .success else { return }
        guard let y = texturePlane(input.image, index: 0, format: .r8Unorm),
              let cbcr = texturePlane(input.image, index: 1, format: .rg8Unorm),
              let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(cbcr),
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }

        if input.showMesh { uploadLiveMesh(device: device) }
        let needsDepth = input.showsUnrecordedCoverage || input.showMap || !input.points.isEmpty
        let livePlanes = needsDepth ? coveragePlanes(input) : nil
        let blocks = input.mapBlocks ?? []
        let active = Set(blocks.map(\.id))
        lidarMapBuffers = lidarMapBuffers.filter { active.contains($0.key) }
        let frustum = blocks.isEmpty ? nil : pass.colorAttachments[0].texture.map {
            BeamMetalMapFrustum(projection: input.viewProjection * input.mapToSession, width: $0.width, height: $0.height)
        }
        let mapBuffers = blocks.compactMap { block -> (vertices: MTLBuffer, count: Int)? in
            guard input.showMap || livePlanes != nil, !block.points.isEmpty,
                  frustum?.intersects(block.id) != false else { return nil }
            if lidarMapBuffers[block.id]?.revision != block.revision {
                let vertices = block.points.withUnsafeBytes { bytes in
                    device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
                }
                lidarMapBuffers[block.id] = vertices.map { (block.revision, $0) }
            }
            return lidarMapBuffers[block.id].map { ($0.vertices, block.points.count) }
        }
        var overlay: BeamMetalLiDAROverlay?
        if lidarRenderer == nil, !input.points.isEmpty || (input.showMap && !mapBuffers.isEmpty) {
            lidarRenderer = try? BeamMetalPointCloudRenderer(device: device, pixelFormat: colorPixelFormat)
        }
        if input.showMap, let lidarRenderer, !mapBuffers.isEmpty {
            overlay = BeamMetalLiDAROverlay(renderer: lidarRenderer, buffers: mapBuffers, model: input.mapToSession)
        } else if !input.points.isEmpty {
            if lidarBuffer?.revision != input.revision {
                let vertices = input.points.withUnsafeBufferPointer {
                    device.makeBuffer(bytes: $0.baseAddress!, length: $0.count * MemoryLayout<BeamMetalPoint>.stride,
                                      options: .storageModeShared)
                }
                lidarBuffer = vertices.map { (input.revision, $0) }
            }
            if let lidarRenderer, let vertices = lidarBuffer?.vertices {
                overlay = BeamMetalLiDAROverlay(renderer: lidarRenderer, vertices: vertices, count: input.points.count)
            }
        }

        var coverage: BeamMetalCoverageOverlay?
        if let livePlanes,
           let depth = CVMetalTextureGetTexture(livePlanes.depth),
           let confidence = CVMetalTextureGetTexture(livePlanes.confidence) {
            coverage = BeamMetalCoverageOverlay(buffers: mapBuffers, depth: depth, confidence: confidence,
                                                filter: input.coverageFilter, model: input.mapToSession,
                                                showsUnrecordedCoverage: input.showsUnrecordedCoverage,
                                                validatesLivePoints: !input.showMap && !input.points.isEmpty,
                                                coverageWindow: input.coverageWindow,
                                                archiveFromImageDepth: input.archiveFromImageDepth)
        }

        #if DEBUG || BEAM_DIAGNOSTICS
        // Interleave equal numbers of both paths. Skip frames with no map to compare.
        let compare = Self.compareSupport && diagnosticFrame != nil && input.showsUnrecordedCoverage &&
            coverage != nil && !mapBuffers.isEmpty
        let sample = supportSample
        let requested = compare && (sample % 4 == 1 || sample % 4 == 2)
        if Self.compareSupport { renderer.precomputeCoverageSupport = requested }
        if compare { supportSample += 1 }
        #endif
        var frame = BeamMetalFrame()
        frame.cameraUVs = input.uvs
        frame.projection = input.viewProjection
        let videoRange = CVPixelBufferGetPixelFormatType(input.image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let camera = BeamMetalCamera(luma: luma, chroma: chroma, scanning: false, rgbMode: videoRange ? 4 : 3)
        do {
            try renderer.encode(scene: BeamMetalScene(), frame: frame, options: BeamMetalViewOptions(),
                                camera: camera, marks: input.marks, lidar: overlay, liveMesh: input.showMesh ? Array(liveMesh.values) : [],
                                coverage: coverage, pass: pass, commandBuffer: commandBuffer)
        } catch {
            inFlight.signal()
            return
        }

        crosshair.isHidden = true
        labelViews.values.forEach { $0.isHidden = true }
        #if DEBUG || BEAM_DIAGNOSTICS
        let telemetry = BeamScanTelemetry.shared
        let cameraBytes = telemetry.map { _ in BeamScanTelemetry.pixelBufferBytes(input.image) }
        telemetry?.submittedRender(cameraBytes: cameraBytes)
        let comparison = compare ? diagnosticFrame : nil
        let prepared = renderer.usedPreparedCoverage
        let supportBytes = renderer.supportedDepthBytes
        #if !targetEnvironment(simulator)
        if let telemetry, let draw = diagnosticFrame,
           let submission = telemetry.submit(draw, coverageVisible: coverage != nil && !mapBuffers.isEmpty,
                                             pointRevision: input.revision) {
            drawable.addPresentedHandler { [weak telemetry, recording = draw.recording] target in
                telemetry?.presented(recording: recording, submission: submission, at: target.presentedTime)
            }
        }
        #endif
        #endif
        commandBuffer.addCompletedHandler { [inFlight, y, cbcr, livePlanes] command in
            withExtendedLifetime((y, cbcr, livePlanes)) {}
            #if DEBUG || BEAM_DIAGNOSTICS
            telemetry?.completedRender(cameraBytes: cameraBytes)
            if let comparison, let telemetry {
                let gpu = command.gpuEndTime - command.gpuStartTime
                let valid = command.status == .completed && gpu.isFinite && gpu > 0 && command.gpuStartTime > 0
                telemetry.mark("coverage_gpu", [
                    "recording": comparison.recording.uuidString, "sample": sample, "requested": requested,
                    "prepared": prepared, "support_bytes": supportBytes, "gpu_ms": valid ? gpu * 1000 : 0
                ])
            }
            #endif
            inFlight.signal()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    func projectedLocation(of position: SIMD3<Float>) -> CGPoint? {
        let world = SIMD4(position.x, position.y, position.z, 1)
        return projectedLocation(of: world)
    }

    private func projectedLocation(of position: SIMD4<Float>) -> CGPoint? {
        let clip = sceneFrame.projection * position
        guard clip.w > 0, clip.z >= 0, clip.z <= clip.w else { return nil }
        let x = CGFloat((clip.x / clip.w + 1) * 0.5) * bounds.width
        let y = CGFloat((1 - clip.y / clip.w) * 0.5) * bounds.height
        return x.isFinite && y.isFinite ? CGPoint(x: x, y: y) : nil
    }

    func pick(at location: CGPoint, easierPointCloudPicking: Bool = false, nearbySurface: Bool = false, completion: @escaping (SIMD3<Float>?) -> Void) {
        pick(at: [location], easierPointCloudPicking: easierPointCloudPicking, nearbySurface: nearbySurface) { completion($0[0]) }
    }

    func pick(at locations: [CGPoint], easierPointCloudPicking: Bool = false, nearbySurface: Bool = false, completion: @escaping ([SIMD3<Float>?]) -> Void) {
        guard let scene, bounds.width > 0, bounds.height > 0,
              let commandBuffer = queue.makeCommandBuffer() else {
            completion(Array(repeating: nil, count: locations.count))
            return
        }
        let points = locations.map { SIMD2(Float($0.x / bounds.width), Float($0.y / bounds.height)) }
        let viewport = SIMD2(Float(drawableSize.width), Float(drawableSize.height))
        let frame = sceneFrame
        let radius = nearbySurface && options.mode != 0 ? min(8, Int(ceil(2 * drawableSize.width / bounds.width))) : 0
        let targets = points.map {
            renderer.encodePick(scene: scene, frame: frame, options: options, at: $0,
                                viewport: viewport, easierPointCloudPicking: easierPointCloudPicking, radius: radius, commandBuffer: commandBuffer)
        }
        commandBuffer.addCompletedHandler { buffer in
            let positions: [SIMD3<Float>?] = zip(points, targets).map { point, target in
                guard buffer.status == .completed, let target else { return nil }
                return BeamMetalSavedSceneRenderer.pickedPosition(from: target, at: point, viewport: viewport, frame: frame)
            }
            DispatchQueue.main.async { completion(positions) }
        }
        commandBuffer.commit()
    }

    func makeMeasurementLoupe() -> MTKView {
        let loupe = BeamLoupeMetalView(frame: .zero, device: device)
        loupe.colorPixelFormat = colorPixelFormat
        loupe.depthStencilPixelFormat = depthStencilPixelFormat
        if let device, let library = device.makeDefaultLibrary() {
            loupe.optics = try? BeamLoupeOptics(device: device, library: library, pixelFormat: colorPixelFormat)
        }
        loupe.autoResizeDrawable = true
        loupe.isPaused = true
        loupe.enableSetNeedsDisplay = false
        loupe.isUserInteractionEnabled = false
        loupe.accessibilityElementsHidden = true
        return loupe
    }

    @discardableResult
    func drawMeasurementLoupe(at aim: CGPoint, in loupe: MTKView, rendered: @escaping (Bool) -> Void) -> Bool {
        guard let loupe = loupe as? BeamLoupeMetalView else { return false }
        var submitted = false
        loupe.drawContents = {
            submitted = self.encodeMeasurementLoupe(at: aim, in: loupe, rendered: rendered)
        }
        loupe.draw()
        loupe.drawContents = nil
        return submitted
    }

    private func encodeMeasurementLoupe(at aim: CGPoint, in loupe: BeamLoupeMetalView, rendered: @escaping (Bool) -> Void) -> Bool {
        guard let scene, bounds.width > 0, bounds.height > 0, loupe.bounds.width > 0, loupe.bounds.height > 0,
              loupeInFlight.wait(timeout: .now()) == .success else { return false }
        guard let pass = loupe.currentRenderPassDescriptor, let drawable = loupe.currentDrawable,
              let command = queue.makeCommandBuffer() else {
            loupeInFlight.signal()
            return false
        }
        var frame = sceneFrame
        frame.projection = BeamMeasurementLoupeLayout.crop(aim: aim, viewport: bounds.size, lens: loupe.bounds.size)
            * frame.projection
        frame.pointSize *= Float(BeamMeasurementLoupeLayout.zoom * loupe.contentScaleFactor / contentScaleFactor)
        frame.cameraUVs = []
        do {
            if let optics = loupe.optics, let (offscreen, color) = loupe.offscreenPass(matching: drawable.texture) {
                try renderer.encode(scene: scene, frame: frame, options: options, screenEffects: false,
                                    pass: offscreen, commandBuffer: command)
                try optics.encode(source: color, target: drawable.texture, command: command)
            } else {
                try renderer.encode(scene: scene, frame: frame, options: options, screenEffects: false,
                                    pass: pass, commandBuffer: command)
            }
        } catch {
            loupeInFlight.signal()
            return false
        }
        command.addCompletedHandler { [loupeInFlight] buffer in
            loupeInFlight.signal()
            let completed = buffer.status == .completed
            DispatchQueue.main.async { rendered(completed) }
        }
        command.present(drawable)
        command.commit()
        return true
    }

    func capturePreview(completion: @escaping (BeamScanPreview?) -> Void) {
        guard let scene, !scene.surfaces.isEmpty, bounds.width > 0, bounds.height > 0,
              let device, let commandBuffer = queue.makeCommandBuffer() else {
            completion(nil)
            return
        }
        let size = 320
        let color = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: colorPixelFormat, width: size, height: size, mipmapped: false)
        color.usage = .renderTarget
        color.storageMode = .shared
        let depth = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: size, height: size, mipmapped: false)
        depth.usage = .renderTarget
        depth.storageMode = .private
        guard let target = device.makeTexture(descriptor: color), let depthTarget = device.makeTexture(descriptor: depth) else {
            completion(nil)
            return
        }
        var frame = sceneFrame
        let shortestSide = min(bounds.width, bounds.height)
        var crop = matrix_identity_float4x4
        crop.columns.0.x = Float(bounds.width / shortestSide)
        crop.columns.1.y = Float(bounds.height / shortestSide)
        frame.projection = crop * frame.projection
        frame.pointSize *= Float(size) / Float(shortestSide * contentScaleFactor)
        frame.cameraUVs = []
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depthTarget
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        do {
            try renderer.encode(scene: scene, frame: frame, options: options, screenEffects: false,
                                pass: pass, commandBuffer: commandBuffer)
        } catch {
            completion(nil)
            return
        }
        commandBuffer.addCompletedHandler { buffer in
            var preview: BeamScanPreview?
            if buffer.status == .completed {
                var pixels = [UInt8](repeating: 0, count: size * size * 4)
                target.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
                preview = BeamScanPreview(pixels: pixels, size: size)
            }
            let result = preview
            DispatchQueue.main.async { completion(result) }
        }
        commandBuffer.commit()
    }

    private func coveragePlanes(_ input: LiveLiDARFrame) -> (depth: CVMetalTexture, confidence: CVMetalTexture)? {
        guard let depth = input.liveDepth, let confidence = input.liveConfidence,
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferGetWidth(depth) == CVPixelBufferGetWidth(confidence),
              CVPixelBufferGetHeight(depth) == CVPixelBufferGetHeight(confidence),
              let depthTexture = texturePlane(depth, index: 0, format: .r32Float),
              let confidenceTexture = texturePlane(confidence, index: 0, format: .r8Unorm) else { return nil }
        return (depthTexture, confidenceTexture)
    }

    private func texturePlane(_ image: CVPixelBuffer, index: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        let planar = CVPixelBufferIsPlanar(image)
        let width = planar ? CVPixelBufferGetWidthOfPlane(image, index) : CVPixelBufferGetWidth(image)
        let height = planar ? CVPixelBufferGetHeightOfPlane(image, index) : CVPixelBufferGetHeight(image)
        var result: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cameraCache, image, nil, format, width, height, index, &result
        )
        return status == kCVReturnSuccess ? result : nil
    }

    private func updateLabels() {
        for id in labelViews.keys.filter({ marks.labels[$0] == nil }) {
            labelViews.removeValue(forKey: id)?.removeFromSuperview()
        }
        guard !marks.labels.isEmpty else { return }
        let up = simd_inverse(sceneFrame.view).columns.1
        for (id, mark) in marks.labels {
            let label: UILabel
            if let existingLabel = labelViews[id] {
                label = existingLabel
            } else {
                label = UILabel()
                label.accessibilityIdentifier = mark.accessibilityID ?? ("beam.viewer.measurement." + String(-id))
                label.backgroundColor = UIColor.black.withAlphaComponent(0.78)
                label.textAlignment = .center
                label.layer.cornerRadius = 7
                label.clipsToBounds = true
                addSubview(label)
                labelViews[id] = label
            }
            guard let location = projectedLocation(of: mark.position) else {
                label.isHidden = true
                continue
            }
            var fontSize: CGFloat = 15
            if let height = mark.textHeightInMeters,
               let top = projectedLocation(of: mark.position + up * height) {
                fontSize = min(32, max(12, abs(location.y - top.y)))
            }
            label.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
            label.text = mark.text
            label.textColor = UIColor(red: CGFloat(mark.color.x), green: CGFloat(mark.color.y),
                                      blue: CGFloat(mark.color.z), alpha: CGFloat(mark.color.w))
            label.sizeToFit()
            label.bounds.size.width += 12
            label.bounds.size.height += 6
            label.center = CGPoint(x: location.x, y: location.y + CGFloat(mark.offsetY))
            label.isHidden = false
        }
    }

    override func draw(_ rect: CGRect) {
        #if DEBUG || BEAM_DIAGNOSTICS
        // Bind the timing to this draw only. A failed submission must not
        // cause an unrelated later frame to complete a section measurement.
        let section = sectionToPresent
        sectionToPresent = nil
        #endif
        if let liveLiDARFrame {
            drawLiDARFrame(liveLiDARFrame)
            return
        }
        guard let scene, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let commandBuffer = queue.makeCommandBuffer() else { return }
        guard inFlight.wait(timeout: .now()) == .success else { return }
        var retainedPlanes: [CVMetalTexture] = []
        var camera: BeamMetalCamera?
        if let image = cameraImage, CVPixelBufferGetPlaneCount(image) == 2,
           let y = texturePlane(image, index: 0, format: .r8Unorm),
           let cbcr = texturePlane(image, index: 1, format: .rg8Unorm),
           let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(cbcr) {
            retainedPlanes = [y, cbcr]
            camera = BeamMetalCamera(luma: luma, chroma: chroma, scanning: scanning)
        }
        do {
            var display = scene
            if let zoomDetail, options.mode == 0, camera == nil { display.surfaces.append(zoomDetail) }
            try renderer.encode(scene: display, frame: sceneFrame, options: options, camera: camera,
                                marks: marks, pass: pass, commandBuffer: commandBuffer)
        } catch {
            inFlight.signal()
            renderFailed?()
            return
        }
        updateLabels()
        #if DEBUG || BEAM_DIAGNOSTICS
        let telemetry = BeamScanTelemetry.shared
        let cameraBytes = (telemetry != nil && camera != nil) ? cameraImage.map(BeamScanTelemetry.pixelBufferBytes) : nil
        telemetry?.submittedRender(cameraBytes: cameraBytes)
        let firstRender = nextSavedRender
        nextSavedRender = nil
        #if !targetEnvironment(simulator)
        if let section {
            drawable.addPresentedHandler { [weak telemetry] target in
                telemetry?.sectionPresented(section, at: target.presentedTime)
            }
        }
        if firstRender != nil, let recording = recordingToPresent {
            recordingToPresent = nil
            drawable.addPresentedHandler { [weak telemetry] target in
                telemetry?.viewerPresented(recording: recording, at: target.presentedTime)
            }
        }
        #endif
        #endif
        commandBuffer.addCompletedHandler { [weak self, inFlight, retainedPlanes] buffer in
            withExtendedLifetime(retainedPlanes) {}
            #if DEBUG || BEAM_DIAGNOSTICS
            telemetry?.completedRender(cameraBytes: cameraBytes)
            firstRender?(buffer.status)
            #endif
            inFlight.signal()
            if buffer.status == .error {
                DispatchQueue.main.async { self?.renderFailed?() }
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
#endif
