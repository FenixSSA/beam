// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreVideo
import Foundation
import Metal
import simd

@main
enum BeamCoverageReplayTests {
    private static let sensor = 160
    private static let viewport = 640
    private static let wallDepth: Float = 2
    private static let shift: Float = 0.35
    private static let filter = BeamDepthFilter()

    static func main() throws {
        precondition(CommandLine.arguments.count == 2, "Pass the path to BeamMetalPointCloud.metal")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try verifyCoverageStopsBeforeSavingTail(in: root)
        try verifyRelocalizationAgainstSavedDepth()
        verifyMeasurementLoupeLayout()
        let archive = root.appendingPathComponent("motion-replay.beamscan")
        let model = BeamLivePointMap()
        let coverageQueue = DispatchQueue(label: "beam.coverage-replay")
        let started = ProcessInfo.processInfo.systemUptime
        var published = BeamSpatialPointMap.Snapshot()
        let store = try BeamScanStore(url: archive, framesPerBlock: 2, writingOn: coverageQueue, onWriteEvent: { event in
            switch event {
            case .appended(let frame): append(frame, to: model)
            case .published:
                model.publish()
                published = model.workingSnapshot
            }
        })
        func capture(_ timestamp: Double, translation: Float, hole: Bool, width: Int = sensor,
                     zTranslation: Float = 0) throws -> BeamScanStore.Frame {
            let frame = try storedFrame(timestamp, translation: translation, hole: hole,
                                        width: width, zTranslation: zTranslation)
            precondition(store.offer(at: timestamp) { frame })
            store.waitForPendingWrites()
            precondition(model.error == nil, "Spatial map rejected the observation")
            return frame
        }
        _ = try capture(1, translation: 0, hole: true)
        precondition(published.archivedPointCount == 0, "An unfinished block must not enter coverage")
        let firstFrame = try capture(2, translation: 0, hole: true)
        let initial = published
        precondition(initial.archivedPointCount > 0)

        let shader = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let library = try device.makeLibrary(source: shader, options: nil)
        let renderer = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm, library: library)
        let prepared = try BeamMetalSavedSceneRenderer(device: device, colorFormat: .rgba8Unorm,
                                                       library: library, precomputeCoverageSupport: true)
        try verifyLoupeOptics(device: device, library: library, queue: queue)
        func texture(_ format: MTLPixelFormat, width: Int, height: Int, bytes: UnsafeRawPointer,
                     bytesPerRow: Int) -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                 height: height, mipmapped: false)
            desc.storageMode = .shared
            let image = device.makeTexture(descriptor: desc)!
            image.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                          withBytes: bytes, bytesPerRow: bytesPerRow)
            return image
        }
        let pointRenderer = try BeamMetalPointCloudRenderer(device: device, pixelFormat: .rgba8Unorm, shaderSource: shader)
        let meshVertices: [SIMD4<Float>] = [SIMD4(-1, -1, -2, 1), SIMD4(1, -1, -2, 1),
                                             SIMD4(-1, 1, -2, 1), SIMD4(1, 1, -2, 1)]
        let meshIndices: [UInt32] = [0, 1, 2, 2, 1, 3]
        let liveMesh = BeamMetalMeshPatch(vertices: meshVertices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
        }, indices: meshIndices.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
        }, indexCount: meshIndices.count, indexType: .uint32, model: matrix_identity_float4x4)
        func draw(_ frame: BeamScanStore.Frame, snapshot: BeamSpatialPointMap.Snapshot, repetitions: Int = 1,
                  mapToSession: simd_float4x4 = matrix_identity_float4x4, showMap: Bool = false,
                  showLivePoints: Bool = false, showsCoverage: Bool = true,
                  pointsFrom: BeamScanStore.Frame? = nil, showMesh: Bool = false,
                  culling: Bool = false, depthFilter: BeamDepthFilter = BeamDepthFilter(),
                  hasCoverageDepth: Bool = true, pointColor: SIMD3<Float>? = nil,
                  renderSize: Int = viewport) throws -> [UInt8] {
            let viewport = renderSize
            return try frame.withPixels { color, depth in
                let pinhole = simd_float4x4(columns: (SIMD4(2, 0, 0, 0), SIMD4(0, 2, 0, 0),
                                                     SIMD4(0, 0, -1, -1), SIMD4(0, 0, -0.05, 0)))
                let projection = pinhole * (mapToSession * frame.metadata.geometry.cameraToWorld).inverse
                let frustum = BeamMetalMapFrustum(projection: projection * mapToSession, width: viewport, height: viewport)
                let blocks = culling ? snapshot.blocks.filter { frustum.intersects($0.id) } : snapshot.blocks
                let buffers = blocks.map { block in
                    (block.points.withUnsafeBytes {
                        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)!
                    }, block.points.count)
                }
                let depthTexture = texture(.r32Float, width: sensor, height: sensor, bytes: depth.samples.address,
                                           bytesPerRow: depth.samples.rowBytes)
                let confidenceTexture = texture(.r8Unorm, width: sensor, height: sensor, bytes: depth.confidence!.address,
                                                 bytesPerRow: depth.confidence!.rowBytes)
                let repeated = Array(repeating: buffers, count: repetitions).flatMap { $0 }
                let geometry = frame.metadata.geometry
                let archiveFromImageDepth = geometry.cameraToWorld
                    * BeamLiDARGeometry.cameraFromImageDepth(intrinsics: geometry.intrinsics, imageSize: geometry.imageSize)
                let coverage = BeamMetalCoverageOverlay(buffers: repeated, depth: depthTexture,
                                                        confidence: confidenceTexture, filter: depthFilter, model: mapToSession,
                                                        showsUnrecordedCoverage: showsCoverage, validatesLivePoints: showLivePoints,
                                                        coverageWindow: snapshot.coverageWindow, archiveFromImageDepth: archiveFromImageDepth)
                var overlay: BeamMetalLiDAROverlay?
                if showMap {
                    overlay = BeamMetalLiDAROverlay(renderer: pointRenderer, buffers: buffers, model: mapToSession)
                } else if showLivePoints {
                    let pointsFrame = pointsFrom ?? frame
                    var points = pointsFrame.withPixels { color, depth in
                        depth.makePointCloud(geometry: pointsFrame.metadata.geometry, color: color,
                                             filter: depthFilter, hidingIsolatedPoints: true)
                    }
                    if let pointColor {
                        points = points.map { BeamMetalPoint(position: SIMD3($0.position.x, $0.position.y, $0.position.z), color: pointColor) }
                    }
                    if !points.isEmpty {
                        let buffer = points.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count)! }
                        overlay = BeamMetalLiDAROverlay(renderer: pointRenderer, buffers: [(buffer, points.count)], model: mapToSession)
                    }
                }
                let camera = BeamMetalCamera(
                    luma: texture(.r8Unorm, width: sensor, height: sensor, bytes: color.luma.address, bytesPerRow: color.luma.rowBytes),
                    chroma: texture(.rg8Unorm, width: sensor / 2, height: sensor / 2,
                                    bytes: color.chroma.address, bytesPerRow: color.chroma.rowBytes),
                    scanning: false, rgbMode: 3
                )
                var frameState = BeamMetalFrame()
                frameState.projection = projection
                frameState.cameraUVs = [SIMD2(0, 1), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 0)]
                let colorDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: viewport,
                                                                         height: viewport, mipmapped: false)
                colorDesc.storageMode = .shared
                colorDesc.usage = .renderTarget
                let image = device.makeTexture(descriptor: colorDesc)!
                let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: viewport,
                                                                         height: viewport, mipmapped: false)
                depthDesc.storageMode = .private
                depthDesc.usage = .renderTarget
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = image
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.depthAttachment.texture = device.makeTexture(descriptor: depthDesc)!
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.clearDepth = 1
                func encode(_ renderer: BeamMetalSavedSceneRenderer) throws -> [UInt8] {
                    let command = queue.makeCommandBuffer()!
                    try renderer.encode(scene: BeamMetalScene(), frame: frameState, options: BeamMetalViewOptions(),
                                        camera: camera, lidar: overlay, liveMesh: showMesh ? [liveMesh] : [],
                                        coverage: hasCoverageDepth ? coverage : nil, pass: pass, commandBuffer: command)
                    command.commit()
                    command.waitUntilCompleted()
                    precondition(command.status == .completed, "GPU replay failed: \(String(describing: command.error))")
                    var pixels = [UInt8](repeating: 0, count: viewport * viewport * 4)
                    image.getBytes(&pixels, bytesPerRow: viewport * 4, from: MTLRegionMake2D(0, 0, viewport, viewport), mipmapLevel: 0)
                    return pixels
                }
                let original = try encode(renderer)
                let cached = try encode(prepared)
                if hasCoverageDepth && showsCoverage {
                    precondition(prepared.usedPreparedCoverage && prepared.supportedDepthBytes >= sensor * sensor * 4, "GPU depth preparation did not run")
                    precondition(renderer.supportedDepthBytes == 0)
                }
                precondition(original == cached, "Preparing LiDAR support altered a rendered pixel")
                return original
            }
        }

        let wallDistance: Float = 4
        let wall = try storedFrame(3, translation: 0, hole: false, surfaceDepth: wallDistance)
        let approached = try storedFrame(4, translation: 0, hole: false, zTranslation: -2)
        let noisyFarDepth = try storedFrame(5, translation: 0, hole: false, surfaceDepth: 4.07)
        let nearerDepth = try storedFrame(6, translation: 0, hole: false, surfaceDepth: 3.93)
        let distantForeground = try storedFrame(7, translation: 0, hole: false, surfaceDepth: 3.7)
        let normalMap = try BeamSpatialPointMap(url: root.appendingPathComponent("coverage-budget.sqlite"))
        var wallPoints: [BeamMetalPoint] = []
        for y in -50...50 {
            for x in -50...50 {
                let p = SIMD3(Float(x) * 0.025 + 0.0125, Float(y) * 0.025 + 0.0125, -wallDistance)
                wallPoints.append(BeamMetalPoint(position: p, color: SIMD3(repeating: 0.5)))
            }
        }
        let color = SIMD3<Float>(repeating: 0.5)
        var closeBlocks: [BeamMetalPoint] = []
        for x in -2...2 {
            for y in -2...2 {
                for z in 0...3 {
                    let block = SIMD3(Float(x), Float(y), Float(z))
                    let p = (block + SIMD3(repeating: 0.4)) * BeamSpatialPointMap.blockSize
                    closeBlocks.append(BeamMetalPoint(position: p, color: color))
                }
            }
        }
        let unoccluded = try normalMap.update(wallPoints, around: .zero)
        let far = try normalMap.update(closeBlocks, around: .zero)
        let near = try normalMap.snapshot(around: SIMD3(0, 0, -2))
        func distantTint(_ frame: BeamScanStore.Frame, _ map: BeamSpatialPointMap.Snapshot,
                         columns: Range<Int> = 280..<360) throws -> Int {
            let image = try draw(frame, snapshot: map, culling: true)
            return (280..<360).reduce(0) { number, y in
                number + columns.filter { x in
                    let p = (y * viewport + x) * 4
                    return isPurple(SIMD3(image[p], image[p + 1], image[p + 2]))
                }.count
            }
        }
        let wallBlock = BeamSpatialPointMap.blockID(SIMD3(0, 0, -wallDistance))!
        precondition(!far.blocks.contains { $0.id == wallBlock } && near.blocks.contains { $0.id == wallBlock })
        precondition(far.archivedPointCount == near.archivedPointCount)
        let farTint = try distantTint(wall, far)
        precondition(farTint == 0, "A recorded wall outside the point budget must remain neutral. Violet pixels: \(farTint)")
        let approachTint = try distantTint(approached, near)
        precondition(approachTint == 0, "Approaching a recorded wall must keep it neutral")
        for observation in [wall, noisyFarDepth, nearerDepth] {
            let tint = try distantTint(observation, unoccluded)
            precondition(tint == 0, "A small distant depth discrepancy must keep saved coverage neutral")
        }
        let recordedGapTint = try distantTint(wall, far, columns: 598..<625)
        precondition(recordedGapTint == 2160, "A distant gap outside the recorded area must still guide capture")
        let foregroundTint = try distantTint(distantForeground, unoccluded)
        precondition(foregroundTint == 6400, "A genuinely nearer new object must remain violet")
        let beyondWindow: Float = 5.2
        let distantWall = try storedFrame(8, translation: 0, hole: false, surfaceDepth: beyondWindow)
        let outside = try BeamSpatialPointMap(url: root.appendingPathComponent("coverage-range.sqlite"))
        let outsideSnapshot = try outside.update(wallPoints.map {
            BeamMetalPoint(position: SIMD3($0.position.x, $0.position.y, -beyondWindow), color: color)
        }, around: .zero)
        precondition(outsideSnapshot.blocks.isEmpty && outsideSnapshot.archivedPointCount == wallPoints.count)
        let outOfRangeTint = try distantTint(distantWall, outsideSnapshot)
        precondition(outOfRangeTint == 0, "Recorded surfaces beyond the detail radius must stay neutral")
        print("Distant coverage stays neutral at 4 m under the map budget and with ±7 cm depth noise. Far gaps and new foreground remain violet.")

        // The same 25 mm map must cover a measured surface at both low and iPhone pixel density.
        // Only the left half of the wall is recorded. The right half must still guide the next pass.
        let closeDepth: Float = 0.60
        let closeFrame = try storedFrame(1, translation: 0, hole: false, surfaceDepth: closeDepth)
        var closePoints: [BeamMetalPoint] = []
        for y in -12...12 {
            for x in -12...0 {
                let position = SIMD3(Float(x) * 0.025, Float(y) * 0.025, -closeDepth)
                closePoints.append(BeamMetalPoint(position: position, color: SIMD3(repeating: 0.5)))
            }
        }
        let closeBlock = BeamSpatialPointMap.Block(id: .zero, revision: 1, points: closePoints)
        let closeMap = BeamSpatialPointMap.Snapshot(blocks: [closeBlock], archivedPointCount: closePoints.count)
        for size in [640, 1179] {
            let result = try draw(closeFrame, snapshot: closeMap, renderSize: size)
            var falseTint = 0
            var missingTint = 0
            var samples = 0
            for y in (size * 3 / 10)..<(size * 7 / 10) {
                for x in (size / 5)..<(size * 2 / 5) {
                    let saved = (y * size + x) * 4
                    let gap = (y * size + size - 1 - x) * 4
                    if Int(result[saved + 2]) - Int(result[saved + 1]) > 8 { falseTint += 1 }
                    if Int(result[gap + 2]) - Int(result[gap + 1]) > 30 { missingTint += 1 }
                    samples += 1
                }
            }
            print("Close wall at \(size) px: false tint \(falseTint) / \(samples), real gap \(missingTint) / \(samples).")
            fflush(stdout)
            precondition(falseTint == 0 && missingTint == samples,
                         "A recorded wall must look continuous at device pixel density and keep the real gap.")
        }

        let styles = [("camera", false, false, false), ("frame", false, true, false),
                      ("map", true, false, false), ("mesh", false, false, true)]
        for (style, maps, points, meshes) in styles {
            let natural = try draw(firstFrame, snapshot: initial, showMap: maps, showLivePoints: points,
                                   showsCoverage: false, showMesh: meshes)
            let unsaved = try draw(firstFrame, snapshot: .init(), showMap: maps, showLivePoints: points,
                                   showMesh: meshes)
            let saved = try draw(firstFrame, snapshot: initial, showMap: maps, showLivePoints: points,
                                 showMesh: meshes)
            print("\(style) first reliable unsaved RGB \(pixel(unsaved, x: 450)), saved RGB \(pixel(saved, x: 450)).")
            fflush(stdout)
            precondition(isPurple(pixel(unsaved, x: 450)), "\(style) must show an unsaved measured surface before any block is published")
            precondition(pixel(saved, x: 450) == pixel(natural, x: 450) && !isPurple(pixel(saved, x: 450)),
                         "\(style) saved surface must use its natural color")
            precondition(pixel(unsaved, x: 322) == pixel(natural, x: 322),
                         "\(style) missing depth must use its natural color")
            let withoutDepth = try draw(firstFrame, snapshot: .init(), showMap: maps, showLivePoints: points,
                                        showMesh: meshes, hasCoverageDepth: false)
            let withoutDepthInactive = try draw(firstFrame, snapshot: .init(), showMap: maps, showLivePoints: points,
                                                showsCoverage: false, showMesh: meshes, hasCoverageDepth: false)
            precondition(withoutDepth == withoutDepthInactive, "\(style) missing depth and confidence must disable tint")
        }

        // The first block's center is outside the view, but its near edge contains a visible point.
        let edgePositions = [SIMD3<Float>(0.97, 0, -2), SIMD3<Float>(4, 0, -2), SIMD3<Float>(0, 0, 3)]
        let edgeBlocks = edgePositions.map { position in
            BeamSpatialPointMap.Block(id: BeamSpatialPointMap.blockID(position)!, revision: 1,
                                     points: [BeamMetalPoint(position: position, color: SIMD3(0.9, 0.1, 0.1))])
        }
        let edgeCase = BeamSpatialPointMap.Snapshot(blocks: edgeBlocks, archivedPointCount: edgeBlocks.count)
        let withEdge = try draw(firstFrame, snapshot: edgeCase)
        let noBlocks = try draw(firstFrame, snapshot: .init())
        precondition(withEdge != noBlocks, "The partially visible block must contribute coverage")
        for (showMap, showPoints, showMesh) in [(false,false,false), (true,false,false),
                                                (false,true,false), (false,false,true)] {
            let reference = try draw(firstFrame, snapshot: edgeCase, showMap: showMap, showLivePoints: showPoints,
                                     showMesh: showMesh)
            let pruned = try draw(firstFrame, snapshot: edgeCase, showMap: showMap, showLivePoints: showPoints,
                                  showMesh: showMesh, culling: true)
            precondition(pruned == reference, "Culling must preserve the partially visible block in each view")
        }

        let before = try draw(firstFrame, snapshot: initial)
        let realigned = simd_float4x4(columns: (SIMD4(0, 0, 1, 0), SIMD4(0, 1, 0, 0),
                                                SIMD4(-1, 0, 0, 0), SIMD4(3, 1, 2, 1)))
        let restoredMask = try draw(firstFrame, snapshot: initial, mapToSession: realigned)
        precondition(restoredMask == before, "Project saved coverage in the current AR coordinate frame")
        let oldMap = try draw(firstFrame, snapshot: initial, showMap: true)
        let realignedMap = try draw(firstFrame, snapshot: initial, mapToSession: realigned, showMap: true)
        precondition(realignedMap == oldMap, "Restored map points and coverage must share the same transform")
        let prunedRestoredMap = try draw(firstFrame, snapshot: initial, mapToSession: realigned, showMap: true, culling: true)
        precondition(prunedRestoredMap == realignedMap, "Culling must use the restored map's coordinate system")
        let dense = try draw(firstFrame, snapshot: initial, repetitions: 8)
        precondition(dense == before, "Repeated evidence must not change guidance")
        let visible = try pixel(draw(firstFrame, snapshot: .init()), x: 450)
        let cameraOnly = try draw(firstFrame, snapshot: .init(), showsCoverage: false)
        let ground = pixel(cameraOnly, x: 450)
        let opacity = Float(Int(visible.z) - Int(ground.z)) / Float(255 - Int(ground.z))
        precondition((0.22...0.34).contains(opacity), "Unsaved surface should have a soft, distinguishable tint")
        print(String(format: "Effective tint at full coverage: %.3f; 8 overlapping layers match byte for byte.", opacity))
        // A close unrecorded object can overlap a saved wall in the image.
        // Its nearer depth must hide the wall's tint only over the object.
        var foregroundPixels = firstFrame.packedPixels
        let depthOffset = sensor * sensor * 3 / 2
        let nearDepth = withUnsafeBytes(of: Float(0.8).bitPattern.littleEndian, Array.init)
        for y in 70...90 {
            for x in 104...124 {
                let index = depthOffset + (y * sensor + x) * nearDepth.count
                foregroundPixels.replaceSubrange(index..<(index + nearDepth.count), with: nearDepth)
            }
        }
        let foreground = try BeamScanStore.Frame(metadata: firstFrame.metadata, packedPixels: foregroundPixels)
        var isolatedPixels = firstFrame.packedPixels
        let singleDepth = depthOffset + (80 * sensor + 112) * nearDepth.count
        isolatedPixels.replaceSubrange(singleDepth..<(singleDepth + nearDepth.count), with: nearDepth)
        let isolated = try BeamScanStore.Frame(metadata: firstFrame.metadata, packedPixels: isolatedPixels)
        let noisy = try draw(isolated, snapshot: initial)
        let noisyNatural = try draw(isolated, snapshot: initial, showsCoverage: false)
        precondition(pixel(noisy, x: 450) == pixel(noisyNatural, x: 450),
                     "An isolated depth sample must not mark a surface as unrecorded.")
        print("Isolated high-confidence depth is untinted; coherent foreground remains eligible.")

        let occluded = try draw(foreground, snapshot: initial)
        precondition(isPurple(pixel(occluded, x: 450)), "The measured foreground is unsaved even with a recorded wall behind it")
        precondition(pixel(occluded, x: 520) == ground, "Adjacent saved wall must stay natural")
        let clearAgain = try draw(firstFrame, snapshot: initial)
        precondition(clearAgain == before, "The exposed saved wall must return to its natural color")
        print("Unsaved foreground at 0.8 m is tinted. The saved wall at 2 m stays natural when visible.")

        // Distinguish saved Map points from the violet measured-coverage overlay.
        let paintedMap = BeamSpatialPointMap.Snapshot(blocks: initial.blocks.map { block in
            BeamSpatialPointMap.Block(id: block.id, revision: block.revision, points: block.points.map {
                BeamMetalPoint(position: SIMD3($0.position.x, $0.position.y, $0.position.z), color: SIMD3(0.92, 0.08, 0.12))
            })
        }, archivedPointCount: initial.archivedPointCount)
        let oldMapBehindObject = try draw(foreground, snapshot: paintedMap, showMap: true, showsCoverage: false)
        let noMapBehindObject = try draw(foreground, snapshot: .init(), showMap: true, showsCoverage: false)
        func differentPixels(_ a: [UInt8], _ b: [UInt8], centerX: Int) -> Int {
            (centerX - 7...centerX + 7).reduce(into: 0) { count, x in
                for y in (viewport / 2 - 12)...(viewport / 2 + 12) {
                    let i = (y * viewport + x) * 4
                    if !a[i..<i+3].elementsEqual(b[i..<i+3]) { count += 1 }
                }
            }
        }
        let leakedPoints = differentPixels(oldMapBehindObject, noMapBehindObject, centerX: 450)
        let adjacentPoints = differentPixels(oldMapBehindObject, noMapBehindObject, centerX: 520)
        print("Map with 0.8 m object: \(leakedPoints) pixels of the 2 m wall drawn behind it, \(adjacentPoints) adjacent changed pixels.")
        fflush(stdout)
        precondition(leakedPoints == 0 && adjacentPoints > 15, "Saved Map points show through a nearer measured surface")
        let captureRange = BeamDepthFilter(minimum: 1, confidence: 2)
        let rangedMap = try draw(foreground, snapshot: paintedMap, showMap: true, showsCoverage: false, depthFilter: captureRange)
        let rangedCamera = try draw(foreground, snapshot: paintedMap, showsCoverage: false, depthFilter: captureRange)
        let hiddenByNear = differentPixels(rangedMap, rangedCamera, centerX: 450)
        let rangedAdjacent = differentPixels(rangedMap, rangedCamera, centerX: 520)
        print("With minimum 1 m: \(hiddenByNear) leaked Map pixels behind the 0.8 m object, \(rangedAdjacent) visible adjacent pixels.")
        fflush(stdout)
        precondition(hiddenByNear == 0 && rangedAdjacent > 15,
                     "The recording range must not make a reliable physical occluder transparent")
        let excludedWall = try draw(firstFrame, snapshot: initial, depthFilter: BeamDepthFilter(minimum: 2.1))
        precondition(excludedWall == cameraOnly, "A wall outside the recording range must never be tinted")
        let clearedMap = try draw(firstFrame, snapshot: paintedMap, showMap: true, showsCoverage: false)
        precondition(differentPixels(clearedMap, noMapBehindObject, centerX: 450) > 15,
                     "The saved map wall should return when the foreground moves away")
        var noDepth = foregroundPixels, lowConfidence = foregroundPixels
        let confidenceOffset = depthOffset + sensor * sensor * nearDepth.count
        for y in 70...90 {
            for x in 104...124 {
                let sample = y * sensor + x
                let index = depthOffset + sample * nearDepth.count
                noDepth.replaceSubrange(index..<(index + nearDepth.count), with: [0, 0, 0, 0])
                lowConfidence[confidenceOffset + sample] = 1
            }
        }
        let unavailable = try BeamScanStore.Frame(metadata: firstFrame.metadata, packedPixels: noDepth)
        let mapWithoutFreshDepth = try draw(unavailable, snapshot: paintedMap, showMap: true, showsCoverage: false)
        let redPixels = (443...457).reduce(into: 0) { count, x in
            for y in (viewport / 2 - 12)...(viewport / 2 + 12) {
                let i = (y * viewport + x) * 4
                if Int(mapWithoutFreshDepth[i]) - Int(mapWithoutFreshDepth[i + 2]) > 60 { count += 1 }
            }
        }
        precondition(redPixels > 15, "Missing fresh depth must not blank the visible saved point map")
        let uncertain = try BeamScanStore.Frame(metadata: firstFrame.metadata, packedPixels: lowConfidence)
        let uncertainMap = try draw(uncertain, snapshot: paintedMap, showMap: true, showsCoverage: false, depthFilter: captureRange)
        let uncertainCamera = try draw(uncertain, snapshot: paintedMap, showsCoverage: false, depthFilter: captureRange)
        let uncertainVisible = differentPixels(uncertainMap, uncertainCamera, centerX: 450)
        precondition(uncertainVisible > 15, "A low-confidence sample must not occlude reliable saved points")
        print("Map preserves \(redPixels) pixels with missing depth and \(uncertainVisible) with confidence below the selected threshold.")
        for (style, maps, points, meshes) in styles {
            let near = try draw(foreground, snapshot: initial, showMap: maps, showLivePoints: points, showMesh: meshes)
            precondition(isPurple(pixel(near, x: 450)) && !isPurple(pixel(near, x: 520)),
                         "\(style) must mark the unsaved nearer surface and leave the saved adjacent wall natural")
            let nearOutOfRange = try draw(foreground, snapshot: initial, showMap: maps, showLivePoints: points,
                                          showMesh: meshes, depthFilter: captureRange)
            let nearLowConfidence = try draw(uncertain, snapshot: initial, showMap: maps, showLivePoints: points,
                                             showMesh: meshes, depthFilter: BeamDepthFilter(confidence: 2))
            precondition(!isPurple(pixel(nearOutOfRange, x: 450)) && !isPurple(pixel(nearLowConfidence, x: 450)),
                         "\(style) cannot mark near depth outside recording range or below the confidence threshold")
            let beyondRange = try draw(firstFrame, snapshot: .init(), showMap: maps, showLivePoints: points,
                                       showMesh: meshes, depthFilter: BeamDepthFilter(maximum: 1.5))
            precondition(!isPurple(pixel(beyondRange, x: 450)), "\(style) cannot mark a surface beyond recording range")
            let noTint = try draw(foreground, snapshot: initial, showMap: maps, showLivePoints: points,
                                  showsCoverage: false, showMesh: meshes)
            precondition(!isPurple(pixel(noTint, x: 450)) && pixel(near, x: 450) != pixel(noTint, x: 450),
                         "\(style) must suppress violet outside the interactive capture state")
        }
        // Every distant observation enters the same RGB-D archive as the first wall.
        // Packed 256 × 256 frames use the default filter and the map observes every other depth sample.
        // Distinct synthetic surfaces are 7.5 cm apart, within range of the far search window.
        let farFrameCount = 14
        let farWidth = 256
        let farX: Float = 12.4
        precondition(BeamSpatialPointMap.blockID(SIMD3(farX, 0, 0)) !=
                     BeamSpatialPointMap.blockID(SIMD3(shift, 0, 0)))
        for index in 0..<farFrameCount {
            let z = Float(index) * 0.075
            _ = try capture(Double(index + 3), translation: farX, hole: false, width: farWidth,
                            zTranslation: z)
        }
        let lastFarTimestamp = Double(farFrameCount + 2)
        let preReturnFrameCount = farFrameCount + 2
        let distant = published
        let distantWorking = distant.blocks.reduce(0) { $0 + $1.points.count }
        let initialIDs = Set(initial.blocks.map(\.id))
        let distantPoints = farFrameCount * (farWidth / 2) * (farWidth / 2)
        precondition(distant.archivedPointCount == initial.archivedPointCount + distantPoints,
                     "Each distinct archived depth sample must enter its own voxel")
        precondition(distantPoints > 180_000 && distantWorking <= 180_000 && distantWorking < distantPoints)
        precondition(initialIDs.isDisjoint(with: distant.blocks.map(\.id)),
                     "The first wall must be evicted from the working window")
        print("Far end: archived \(distant.archivedPointCount), window \(distantWorking), initial wall blocks \(initialIDs.count) evicted.", terminator: "\n")
        fflush(stdout)

        let liveReturn = try storedFrame(lastFarTimestamp + 0.5, translation: shift, hole: false)
        let beforeLookup = ProcessInfo.processInfo.systemUptime
        coverageQueue.sync { model.refresh(around: SIMD3(shift, 0, 0)) }
        let milliseconds = (ProcessInfo.processInfo.systemUptime - beforeLookup) * 1000
        print(String(format: "Coverage window reload: %.3f ms.", milliseconds))
        let returned = model.workingSnapshot
        let pending = try draw(liveReturn, snapshot: returned)
        let pendingReader = try BeamScanStore.Reader(url: archive)
        precondition(pendingReader.summary.frameCount == preReturnFrameCount)
        precondition(returned.archivedPointCount == distant.archivedPointCount,
                     "Returning with a live frame alone must not change the archive map")
        let returnedIDs = Set(returned.blocks.map(\.id))
        let returnWitness = pixel(pending, x: 338)
        print("Return before recording: wall blocks \(initialIDs.intersection(returnedIDs).count)/\(initialIDs.count), witness RGB \(returnWitness).")
        fflush(stdout)
        precondition(!isPurple(returnWitness), "Revisiting the saved wall without another write must restore its natural color")

        let firstReturn = try capture(lastFarTimestamp + 1, translation: shift, hole: false)
        coverageQueue.sync { model.refresh(around: SIMD3(shift, 0, 0)) }
        let unpublished = try draw(firstReturn, snapshot: model.workingSnapshot)
        precondition(unpublished == pending, "Recenter must not reveal the incomplete archive block")

        // World point x=0.00625 m projects from x=322 to x=210 at 2 m after moving 0.35 m.
        // The covered witness at x=0.40625 m similarly projects from x=450 to x=338.
        let initialGap = pixel(before, x: 322)
        let shiftedGap = pixel(pending, x: 210)
        let initialWitness = pixel(before, x: 450)
        let shiftedWitness = pixel(pending, x: 338)
        let oldGapCoordinate = pixel(pending, x: 322)
        precondition(initialGap == ground && isPurple(shiftedGap),
                     "A gap must stay natural without depth and acquire tint when first measured")
        precondition(initialWitness == ground && shiftedWitness == ground && oldGapCoordinate == ground,
                     "Natural saved coverage must follow world geometry rather than display pixels")

        let repeatedFrame = try capture(lastFarTimestamp + 2, translation: shift, hole: false)
        let after = try draw(repeatedFrame, snapshot: published)
        let afterGap = pixel(after, x: 210)
        precondition(afterGap == ground && published.archivedPointCount > distant.archivedPointCount,
                     "The gap must return to natural color after a valid observation is published")
        for (style, maps, points, meshes) in styles {
            let unsavedReturn = try draw(liveReturn, snapshot: returned, showMap: maps, showLivePoints: points, showMesh: meshes)
            let stagedReturn = try draw(firstReturn, snapshot: returned, showMap: maps, showLivePoints: points, showMesh: meshes)
            let savedReturn = try draw(repeatedFrame, snapshot: published, showMap: maps, showLivePoints: points, showMesh: meshes)
            let inactiveReturn = try draw(repeatedFrame, snapshot: published, showMap: maps, showLivePoints: points,
                                          showsCoverage: false, showMesh: meshes)
            precondition(unsavedReturn == stagedReturn, "\(style) staged frames must not suppress guidance before publication")
            precondition(isPurple(pixel(unsavedReturn, x: 210)) && !isPurple(pixel(unsavedReturn, x: 338)) &&
                         pixel(savedReturn, x: 210) == pixel(inactiveReturn, x: 210),
                         "\(style) must preserve the measured gap tint until publication and keep its saved neighbor natural")
        }
        let meshBase = try draw(liveReturn, snapshot: returned, showsCoverage: false, showMesh: true)
        let meshGuidance = try draw(liveReturn, snapshot: returned, showMesh: true)
        let cameraBase = try draw(liveReturn, snapshot: returned, showsCoverage: false)
        var savedMeshPixels = 0
        for i in stride(from: 0, to: meshBase.count, by: 4) {
            let rgb = i..<i+3
            if meshBase[rgb] != cameraBase[rgb] && pending[rgb] == cameraBase[rgb] {
                precondition(meshGuidance[rgb] == meshBase[rgb], "Mesh lines on saved coverage must stay natural")
                precondition(!isPurple(SIMD3(meshBase[i], meshBase[i+1], meshBase[i+2])), "The mesh itself must be neutral")
                savedMeshPixels += 1
            }
        }
        precondition(savedMeshPixels > 100, "Replay must inspect real mesh lines on saved coverage")
        func purplePixels(in raster: [UInt8], near x: Int) -> Int {
            (x - 7...x + 7).reduce(into: 0) { count, column in
                for y in (viewport / 2 - 12)...(viewport / 2 + 12) {
                    let i = (y * viewport + column) * 4
                    if isPurple(SIMD3(raster[i], raster[i + 1], raster[i + 2])) { count += 1 }
                }
            }
        }
        let noDepthPoints = try draw(firstFrame, snapshot: .init(), showLivePoints: true)
        precondition(purplePixels(in: noDepthPoints, near: 322) == 0,
                     "The missing-depth area has no reliable points to highlight")
        let foregroundPoints = try draw(foreground, snapshot: initial, showLivePoints: true)
        let plainForegroundPoints = try draw(foreground, snapshot: initial, showLivePoints: true, showsCoverage: false)
        let changedAdjacent = differentPixels(foregroundPoints, plainForegroundPoints, centerX: 520)
        print("Foreground sample violet: \(purplePixels(in: foregroundPoints, near: 450)) near, \(purplePixels(in: foregroundPoints, near: 520)) adjacent, \(changedAdjacent) adjacent RGB changes.")
        fflush(stdout)
        precondition(purplePixels(in: foregroundPoints, near: 450) > 15 && changedAdjacent == 0,
                     "Unrecorded foreground must not inherit the recorded status of the wall behind it")
        let red = SIMD3<Float>(0.92, 0.08, 0.12)
        let staleWallPoints = try draw(foreground, snapshot: initial, showLivePoints: true, pointsFrom: firstFrame, pointColor: red)
        let staleForegroundPoints = try draw(firstFrame, snapshot: initial, showLivePoints: true, pointsFrom: foreground, pointColor: red)
        precondition(differentPixels(staleWallPoints, occluded, centerX: 450) == 0,
                     "Previous wall points must not appear on a nearer surface")
        let newWallPoints = try draw(firstFrame, snapshot: initial, showLivePoints: true, pointColor: red)
        precondition(differentPixels(staleForegroundPoints, before, centerX: 450) == 0,
                     "Prior foreground points must disappear after the object moves away")
        precondition(differentPixels(staleWallPoints, newWallPoints, centerX: 520) == 0 &&
                     differentPixels(newWallPoints, before, centerX: 520) > 15,
                     "Coherent points remain visible beside the occlusion")
        let returnPoints = try draw(liveReturn, snapshot: returned, showLivePoints: true)
        let savedPoints = try draw(repeatedFrame, snapshot: published, showLivePoints: true)
        let gapBefore = purplePixels(in: returnPoints, near: 210)
        let gapAfter = purplePixels(in: savedPoints, near: 210)
        let knownBefore = purplePixels(in: returnPoints, near: 338)
        precondition(gapBefore > 15 && gapAfter < gapBefore / 4 && knownBefore < gapBefore / 4,
                     "Only measured unsaved pixels should be violet: \(gapBefore), \(gapAfter), \(knownBefore)")
        print("Guidance near the gap: \(gapBefore) violet pixels before publication, \(gapAfter) afterward; \(knownBefore) on the saved neighbor. Neutral saved mesh line pixels: \(savedMeshPixels).")

        let finished = DispatchSemaphore(value: 0)
        var result: Result<BeamScanStore.Summary, Error>?
        store.finish { result = $0; finished.signal() }
        precondition(finished.wait(timeout: .now() + 5) == .success)
        let summary = try result!.get()
        precondition(summary.frameCount == preReturnFrameCount + 2 && summary.byteCount < 16 * 1024 * 1024)

        let finalReader = try BeamScanStore.Reader(url: archive)
        precondition(finalReader.summary.frameCount == summary.frameCount)
        let reopened = BeamLivePointMap()
        var decoded = 0
        var decodedReturn: BeamScanStore.Frame?
        for block in 0..<finalReader.summary.blockCount {
            try finalReader.readBlock(block) { frame in
                decoded += 1
                precondition(frame.metadata.timestamp == Double(decoded), "Replay must read every stored RGB-D frame in order")
                append(frame, to: reopened)
                if decoded == summary.frameCount { decodedReturn = frame }
            }
            reopened.publish()
            if decoded == preReturnFrameCount {
                precondition(reopened.workingSnapshot.archivedPointCount == distant.archivedPointCount)
                reopened.refresh(around: SIMD3(shift, 0, 0))
                let reopenedBefore = try draw(liveReturn, snapshot: reopened.workingSnapshot)
                precondition(reopenedBefore == pending, "Reopening the long route changed the unfilled return frame")
            }
        }
        precondition(decoded == summary.frameCount)
        guard let decodedReturn else { fatalError("Missing recorded return frame") }
        let replay = try draw(decodedReturn, snapshot: reopened.workingSnapshot)
        precondition(reopened.error == nil && reopened.workingSnapshot.archivedPointCount == published.archivedPointCount &&
                     replay == after, "Reopened archive totals or filled return image differ")
        print("Reopened all \(decoded) frames in \(finalReader.summary.blockCount) blocks (\(finalReader.summary.byteCount) bytes).")
        print("Coverage replay: wall z=-2 m, camera +0.35 m, expected screen displacement -112 px.")
        print("Gap RGB at (322,322) \(initialGap), then (210,322) \(shiftedGap); prior screen coordinate \(oldGapCoordinate).")
        print("Witness RGB at (450,322) \(initialWitness), then (338,322) \(shiftedWitness).")
        print("After publication gap RGB \(afterGap); saved points \(distant.archivedPointCount) → \(published.archivedPointCount). Reopened GPU frame matched byte for byte.")
        print(String(format: "Test elapsed %.3f s.", ProcessInfo.processInfo.systemUptime - started))
    }

    private static func verifyCoverageStopsBeforeSavingTail(in root: URL) throws {
        let url = root.appendingPathComponent("finish-tail.beamscan")
        let cache = root.appendingPathComponent("finish-tail-coverage.sqlite")
        let savedPointCount: Int
        let summary: BeamScanStore.Summary
        do {
            let coverage = BeamLivePointMap(cacheURL: cache)
            let store = try BeamScanStore(url: url, framesPerBlock: 2, compactColor: true, publishFirstFrame: true,
                                          onWriteEvent: { event in
                switch event {
                case .appended(let frame): append(frame, to: coverage)
                case .published(let summary):
                    coverage.publish(throughBlockCount: summary.blockCount)
                }
            })
            let first = try storedFrame(1, translation: 0, hole: true)
            let final = try storedFrame(2, translation: 4, hole: false)
            for frame in [first, final] {
                precondition(store.offer(at: frame.metadata.timestamp) { frame })
                store.waitForPendingWrites()
            }
            savedPointCount = coverage.workingSnapshot.archivedPointCount
            precondition(savedPointCount > 0)
            let beforeStop = try BeamScanStore.Reader(url: url)
            precondition(beforeStop.summary.frameCount == 1)
            coverage.stop()
            let finished = DispatchSemaphore(value: 0)
            var result: Result<BeamScanStore.Summary, Error>?
            store.finish { result = $0; finished.signal() }
            precondition(finished.wait(timeout: .now() + 5) == .success)
            summary = try result!.get()
            store.waitForPendingWrites()
            precondition(coverage.workingSnapshot.archivedPointCount == savedPointCount,
                         "Finishing must save the final RGB-D frame without rebuilding closed coverage.")
        }
        let reader = try BeamScanStore.Reader(url: url)
        var poses: [TimeInterval] = []
        try reader.forEachPose(while: { true }) { time, _ in poses.append(time) }
        precondition(summary.frameCount == 2 && poses == [1, 2], "Stopping coverage must still save the last RGB-D frame")
        do {
            let coverage = BeamLivePointMap(cacheURL: cache)
            let origin = SIMD3<Float>(4, 0, 0)
            coverage.prepare(around: origin, maximumBlockCount: summary.blockCount)
            precondition(coverage.error == nil &&
                         coverage.committedBlockCount == 1 && coverage.workingSnapshot.archivedPointCount == savedPointCount)
            try reader.readBlock(coverage.committedBlockCount) { append($0, to: coverage) }
            coverage.publish(throughBlockCount: summary.blockCount, refreshing: false)
            coverage.refresh(around: origin)
            precondition(coverage.error == nil && coverage.workingSnapshot.archivedPointCount > savedPointCount)
        }
        let reopened = BeamLivePointMap(cacheURL: cache)
        reopened.prepare(around: .zero, maximumBlockCount: summary.blockCount)
        precondition(reopened.error == nil && reopened.committedBlockCount == summary.blockCount &&
                     reopened.workingSnapshot.archivedPointCount > savedPointCount && !reopened.workingSnapshot.blocks.isEmpty)
        print("Resuming after Stop reused one saved coverage block, replayed the raw tail and restored the complete map.")
    }

    private static func append(_ frame: BeamScanStore.Frame, to map: BeamLivePointMap) {
        let geometry = frame.metadata.geometry
        let origin = geometry.cameraToWorld.columns.3
        let observations = frame.withPixels { color, depth in
            depth.makeWeightedMapAndPreviewPointClouds(geometry: geometry, color: color,
                                                       filter: filter, includePreview: false).observations
        }
        map.stage(observations: observations, around: SIMD3(origin.x, origin.y, origin.z))
    }

    private static func verifyLoupeOptics(device: MTLDevice, library: MTLLibrary, queue: MTLCommandQueue) throws {
        let size = 128
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size,
                                                                 height: size, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let source = device.makeTexture(descriptor: descriptor)!
        descriptor.usage = .renderTarget
        let target = device.makeTexture(descriptor: descriptor)!
        var input: [UInt8] = []
        for _ in 0..<size {
            for x in 0..<size {
                let level = UInt8(32 + x)
                input += [level, level, level, 255]
            }
        }
        let region = MTLRegionMake2D(0, 0, size, size)
        input.withUnsafeBytes {
            source.replace(region: region, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: size * 4)
        }
        let command = queue.makeCommandBuffer()!
        let optics = try BeamLoupeOptics(device: device, library: library, pixelFormat: .rgba8Unorm)
        try optics.encode(source: source, target: target, command: command)
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed)

        var output = [UInt8](repeating: 0, count: input.count)
        output.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: size * 4, from: region, mipmapLevel: 0)
        }
        for y in 40..<88 {
            for x in 40..<88 {
                let index = (y * size + x) * 4
                precondition(output[index..<index + 4] == input[index..<index + 4],
                             "The optical effect must leave the aiming area pixel-exact")
            }
        }
        let innerEdge = (64 * size + 112) * 4
        precondition(output[innerEdge..<innerEdge + 4] == input[innerEdge..<innerEdge + 4],
                     "The narrower bevel must leave the inner edge undistorted")
        let rim = (86 * size + 122) * 4
        precondition(output[rim + 1] < input[rim + 1], "Refraction must move the ramp inward at the rim")
        precondition(abs(Int(output[rim]) - Int(output[rim + 2])) >= 3,
                     "The rim must separate color channels even with a grayscale input")
        print("Measurement loupe optics: pixel-exact center, refraction and RGB separation verified.")
    }

    private static func verifyMeasurementLoupeLayout() {
        for bounds in [CGRect(x: 12, y: 82, width: 366, height: 640), CGRect(x: 52, y: 18, width: 728, height: 290)] {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let points = [center, CGPoint(x: bounds.minX, y: bounds.minY),
                          CGPoint(x: bounds.maxX - 1, y: bounds.minY + 1),
                          CGPoint(x: bounds.minX + 1, y: bounds.maxY - 1),
                          CGPoint(x: bounds.maxX - 1, y: bounds.maxY - 1)]
            for point in points {
                let lens = BeamMeasurementLoupeLayout.frame(near: point, in: bounds, diameter: 144)
                precondition(bounds.contains(lens), "Loupe must stay within the safe viewport")
                precondition(!lens.insetBy(dx: -8, dy: -8).contains(point), "Loupe must clear the finger")
                if point == center && bounds.height >= 360 {
                    precondition(lens.midY < point.y, "Prefer the area above the touch when it fits")
                }

                let aim = CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
                let crop = BeamMeasurementLoupeLayout.crop(aim: aim, viewport: bounds.size, lens: lens.size)
                let clip = SIMD4<Float>(Float(2 * aim.x / bounds.width - 1),
                                        Float(1 - 2 * aim.y / bounds.height), 0.25, 1)
                let target = crop * clip
                precondition(abs(target.x) < 0.00001 && abs(target.y) < 0.00001)
                precondition(target.z == clip.z && target.w == clip.w)
                let adjacent = crop * (clip + SIMD4(Float(2 / bounds.width), 0, 0, 0))
                let pixelDistance = CGFloat(adjacent.x - target.x) * lens.width / 2
                precondition(abs(pixelDistance - BeamMeasurementLoupeLayout.zoom) < 0.001)
            }
        }
        print("Measurement loupe: reticle alignment, magnification and all corners verified.")
    }

    private static func verifyRelocalizationAgainstSavedDepth() throws {
        func coverage(_ frame: BeamScanStore.Frame) -> [BeamSpatialPointMap.Block] {
            let map = BeamLivePointMap()
            append(frame, to: map)
            map.publish()
            let blocks = map.workingSnapshot.blocks
            precondition(!blocks.isEmpty)
            return blocks
        }

        func agrees(_ frame: BeamScanStore.Frame, blocks: [BeamSpatialPointMap.Block],
                    requiresIndependentGeometry: Bool = true) -> Bool {
            frame.withPixels { _, depth in
                BeamSurfaceVisibility.LiveView(frame.metadata.geometry, depth: depth, filter: filter)?
                    .agreesWithRecordedCoverage(blocks, requiresIndependentGeometry: requiresIndependentGeometry) == true
            }
        }

        func refine(_ frame: BeamScanStore.Frame, blocks: [BeamSpatialPointMap.Block]) -> simd_float4x4? {
            frame.withPixels { _, depth in
                BeamSurfaceVisibility.LiveView(frame.metadata.geometry, depth: depth, filter: filter)?.refinedPose(against: blocks)
            }
        }

        func parallelDepth(_ x: Int, _ y: Int) -> Float { x < sensor / 2 ? 1.4 : wallDepth }
        let parallel = try storedFrame(1, translation: 0, hole: false, depthAt: parallelDepth)
        let ambiguous = coverage(parallel)
        for height: Float in [0.25, 0.50, 0.75, 0] {
            let live = try storedFrame(2, translation: 0, hole: false, yTranslation: height, depthAt: parallelDepth)
            precondition(!agrees(live, blocks: ambiguous),
                         "Parallel surfaces do not verify camera height with an error of \(height) m")
        }

        precondition(agrees(parallel, blocks: ambiguous, requiresIndependentGeometry: false),
                     "Consistent depth can confirm an independently established RGB-D pose on a wall")
        let parallelOffset = try storedFrame(2, translation: 0, hole: false, zTranslation: 0.02, depthAt: parallelDepth)
        precondition(refine(parallelOffset, blocks: ambiguous) == nil, "A single normal cannot refine all pose axes")
        let wrongDepth = try storedFrame(2, translation: 0, hole: false, zTranslation: 0.25, depthAt: parallelDepth)
        precondition(!agrees(wrongDepth, blocks: ambiguous, requiresIndependentGeometry: false),
                     "A visual match must still agree with the recorded depth")

        func noisyParallelDepth(_ x: Int, _ y: Int) -> Float {
            parallelDepth(x, y) + 0.009 * sin(Float(x) * 0.5) * cos(Float(y) * 0.6)
        }
        let noisy = try storedFrame(1, translation: 0, hole: false, depthAt: noisyParallelDepth)
        precondition(!agrees(noisy, blocks: coverage(noisy)), "Uncorrelated ripple does not constrain camera motion")

        func roundRoomDepth(_ x: Int, _ y: Int) -> Float {
            let rx = (Float(x) + 0.5) / Float(sensor) - 0.5
            let ry = abs((Float(y) + 0.5) / Float(sensor) - 0.5)
            return min(2.4 / sqrt(1 + rx * rx), 0.68 / ry)
        }
        let roundRoom = try storedFrame(1, translation: 0, hole: false, depthAt: roundRoomDepth)
        let roundCoverage = coverage(roundRoom)
        precondition(!agrees(roundRoom, blocks: roundCoverage), "A centered circular room does not constrain yaw")
        let rotated = try storedFrame(2, translation: 0, hole: false, yaw: .pi / 12, depthAt: roundRoomDepth)
        precondition(!agrees(rotated, blocks: roundCoverage), "A different yaw in the circular room is still ambiguous")

        func angledDepth(_ x: Int, _ y: Int) -> Float {
            // Four surfaces with independent normal directions and metric ray/plane intersections.
            let half = Float(sensor) / 2
            let rayX = (Float(x) + 0.5 - half) / Float(sensor)
            let rayY = (half - Float(y) - 0.5) / Float(sensor)
            let slopeX: Float = x < sensor / 2 ? -0.42 : 0.42
            let slopeY: Float = y < sensor / 2 ? 0.35 : -0.35
            let panelDepth: Float = (x < sensor / 2) == (y < sensor / 2) ? 1.4 : 1.8
            return panelDepth / (1 + slopeX * rayX + slopeY * rayY)
        }
        let stored = try storedFrame(1, translation: 0, hole: false, depthAt: angledDepth)
        let blocks = coverage(stored)
        precondition(agrees(stored, blocks: blocks), "The same angled surfaces at the saved pose must permit continuation")
        let smallOffset = try storedFrame(2, translation: 0.013, hole: false, yTranslation: -0.010,
                                          zTranslation: 0.019, yaw: 0.009, depthAt: angledDepth)
        guard let corrected = refine(smallOffset, blocks: blocks) else { preconditionFailure("Small observable offset should refine") }
        precondition(simd_length(corrected.columns.3 - SIMD4(0, 0, 0, 1)) < 0.010,
                     "Depth correction should reduce the 2.5 cm position error to below 1 cm")
        precondition(abs(corrected.columns.2.x) < 0.005, "Depth correction should recover archive yaw")
        let wrong = try storedFrame(2, translation: 0, hole: false, yTranslation: 0.30, depthAt: angledDepth)
        precondition(refine(wrong, blocks: blocks) == nil, "Refinement cannot rescue a grossly incorrect pose")
        precondition(!agrees(wrong, blocks: blocks), "Angled surfaces must contradict an incorrect height")
        let shifted = try storedFrame(3, translation: 0, hole: false, zTranslation: 0.25, depthAt: angledDepth)
        precondition(!agrees(shifted, blocks: blocks), "Angled surfaces must contradict an incorrect depth")
        let elsewhere = try storedFrame(4, translation: 3, hole: false, depthAt: angledDepth)
        precondition(!agrees(elsewhere, blocks: blocks), "An empty comparison must leave continuation unverified")
    }

    private static func storedFrame(_ timestamp: Double, translation: Float, hole: Bool, width: Int = sensor,
                                    yTranslation: Float = 0, zTranslation: Float = 0, yaw: Float = 0,
                                    surfaceDepth: Float = wallDepth, depthAt: ((Int, Int) -> Float)? = nil) throws -> BeamScanStore.Frame {
        let half = Float(width) / 2
        let sine = sin(yaw), cosine = cos(yaw)
        let metadata = BeamScanStore.Metadata(
            timestamp: timestamp,
            cameraToWorld: [cosine,0,-sine,0, 0,1,0,0, sine,0,cosine,0, translation,yTranslation,zTranslation,1],
            intrinsics: [Float(sensor),0,0, 0,Float(sensor),0, half,half,1],
            colorWidth: width, colorHeight: width, colorFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            yCbCrMatrix: nil, colorPrimaries: nil, transferFunction: nil,
            depthWidth: width, depthHeight: width, hasConfidence: true
        )
        var pixels = Data(repeating: 128, count: width * width * 3 / 2)
        for y in 0..<width {
            for x in 0..<width {
                let depth = depthAt?(x, y) ?? surfaceDepth
                let z: Float = hole && (70...90).contains(x) && (70...90).contains(y) ? 0 : depth
                var bits = z.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { pixels.append(contentsOf: $0) }
            }
        }
        pixels.append(Data(repeating: 2, count: width * width))
        return try BeamScanStore.Frame(metadata: metadata, packedPixels: pixels)
    }

    private static func pixel(_ image: [UInt8], x: Int) -> SIMD3<UInt8> {
        let index = (322 * viewport + x) * 4
        return SIMD3(image[index], image[index + 1], image[index + 2])
    }

    private static func isPurple(_ color: SIMD3<UInt8>) -> Bool {
        Int(color.z) - Int(color.y) > 30 && Int(color.x) > Int(color.y)
    }
}
