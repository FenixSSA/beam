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

import CryptoKit
import Foundation
import simd

@main
struct BeamPipeAnnotationStoreTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("scan.db")
        let input = Data("test-origin".utf8)
        try input.write(to: source)
        let archiveDirectory = root.appendingPathComponent("pipe-axes", isDirectory: true)

        let positions: [SIMD4<Float>] = [SIMD4(0, 0, 0, 1), SIMD4(1, 1, 0, 1), SIMD4(2, 0, 1, 1)]
        let originalFingerprint = try hash(positions)
        let reloadedFingerprint = try hash(positions)
        precondition(originalFingerprint == reloadedFingerprint)
        var otherPose = matrix_identity_float4x4
        otherPose.columns.3.x = 0.0002
        let movedFingerprint = try hash(positions, pose: otherPose)
        precondition(originalFingerprint != movedFingerprint)
        var changedPositions = positions
        changedPositions[1].z = 0.0001
        let changedFingerprint = try hash(changedPositions)
        precondition(originalFingerprint != changedFingerprint)
        let otherTopology = try hash(positions, indices: [2, 0, 1])
        precondition(originalFingerprint != otherTopology)

        let old = BeamPipeGeometryKey(variant: .originalScan, fingerprint: originalFingerprint)
        let sameGeometryNewVariant = BeamPipeGeometryKey(variant: .refinedModel, fingerprint: originalFingerprint)
        let refined = BeamPipeGeometryKey(variant: .refinedModel, fingerprint: changedFingerprint)
        let moved = BeamPipeGeometryKey(variant: .originalScan, fingerprint: movedFingerprint)
        let axis = BeamPipeFitter.Fit(start: SIMD3(1, -2.25, 3), end: SIMD3(2, -2.25, 3),
                    outsideDiameter: 0.11, radialRMSError: 0.0013, angularCoverageDegrees: 337.5)
        let store = try BeamPipeAnnotationStore(source: source, directory: archiveDirectory)
        let empty = try store.load(for: old)
        precondition(empty.isEmpty)
        try store.save([axis], for: old)
        let reopened = try BeamPipeAnnotationStore(source: source, directory: archiveDirectory)
        let restored = try reopened.load(for: old)
        precondition(restored.count == 1 && restored[0].start == axis.start && restored[0].end == axis.end)
        precondition(restored[0].outsideDiameter == axis.outsideDiameter)
        for unmatched in [sameGeometryNewVariant, refined, moved] {
            let value = try reopened.load(for: unmatched)
            precondition(value.isEmpty)
        }
        let refinedAxis = BeamPipeFitter.Fit(start: axis.start + SIMD3(0, 1, 0), end: axis.end + SIMD3(0, 1, 0),
                         outsideDiameter: 0.125, radialRMSError: axis.radialRMSError, angularCoverageDegrees: 337.5)
        try reopened.save([refinedAxis], for: refined)
        let existingOriginal = try reopened.load(for: old)
        let existingRefined = try reopened.load(for: refined)
        precondition(existingOriginal.count == 1 && existingOriginal[0].start == axis.start)
        precondition(existingRefined.count == 1 && existingRefined[0].start == refinedAxis.start)

        let csv = try BeamPipeAnnotationStore.csv(existingRefined, geometry: refined)
        let export = root.appendingPathComponent("scan-pipes.csv")
        try csv.write(to: export)
        let file = try String(contentsOf: export, encoding: .utf8)
        let lines = file.components(separatedBy: "\r\n")
        precondition(lines.count == 3)
        let columns = lines[0].split(separator: ",").map { String($0) }
        let cells = lines[1].split(separator: ",").map { String($0) }
        precondition(columns.count == cells.count)
        let row = Dictionary(uniqueKeysWithValues: zip(columns, cells))
        precondition(row["geometry_variant"] == "refined_model")
        precondition(row["geometry_sha256"] == refined.fingerprint)
        precondition(row["coordinate_system"] == "beam_saved_scan_world_rh_x_right_y_up_minus_z_forward")
        precondition(row["length_unit"] == "m")
        precondition(row["start_y"] == "-1.250000")
        precondition(row["outside_diameter"] == "0.125000")
        precondition(row["observed_length"] == "1.000000")

        let renamed = source.deletingLastPathComponent().appendingPathComponent("renamed.db")
        try FileManager.default.moveItem(at: source, to: renamed)
        let renamedStore = try BeamPipeAnnotationStore(source: renamed, directory: archiveDirectory)
        let restoredAfterRename = try renamedStore.load(for: old)
        precondition(restoredAfterRename.count == 1)
        let unchanged = try Data(contentsOf: renamed)
        precondition(unchanged == input)
        try renamedStore.save([], for: old)
        let cleared = try renamedStore.load(for: old)
        let kept = try renamedStore.load(for: refined)
        precondition(cleared.isEmpty && kept.count == 1)

        // A different source file cannot see annotations even with the same geometry fingerprint.
        try input.write(to: source)
        let differentStore = try BeamPipeAnnotationStore(source: source, directory: archiveDirectory)
        let isolated = try differentStore.load(for: refined)
        precondition(isolated.isEmpty)
        try renamedStore.removeAll()
        let deleted = try renamedStore.load(for: refined)
        precondition(deleted.isEmpty)
        let afterDelete = try Data(contentsOf: renamed)
        precondition(afterDelete == input)
        try verifyNetwork(store: renamedStore, geometry: old)
        try verifyCorrectedJointTolerance(in: root, geometry: old)
        try verifyDiameterSemantics(in: root, geometry: old)
        try verifyPortableAnnotations(in: root, directory: archiveDirectory, indexData: input,
                                      original: old, refined: refined, unrelated: moved, axis: axis)
        print("BeamPipeAnnotationStore tests passed")
    }

    private static func verifyPortableAnnotations(in root: URL, directory: URL, indexData: Data,
                                                  original: BeamPipeGeometryKey, refined: BeamPipeGeometryKey,
                                                  unrelated: BeamPipeGeometryKey, axis: BeamPipeFitter.Fit) throws {
        let manager = FileManager.default
        func makeScan(_ name: String) throws -> URL {
            let scan = root.appendingPathComponent(name + ".beamscan", isDirectory: true)
            try manager.createDirectory(at: scan, withIntermediateDirectories: false)
            try indexData.write(to: scan.appendingPathComponent("index.json"))
            return scan
        }
        func annotations(in scan: URL) -> URL { scan.appendingPathComponent("pipe-annotations.json") }

        let scan = try makeScan("portable")
        let store = try BeamPipeAnnotationStore(scan: scan, legacyDirectory: directory)
        try store.prepareForSharing()
        precondition(!manager.fileExists(atPath: annotations(in: scan).path))
        let emptyKeys = try BeamPipeAnnotationStore.annotationGeometryKeys(in: scan)
        precondition(emptyKeys.isEmpty)

        try verifyNetwork(store: store, geometry: original)
        let beforeCopy = try store.loadNetwork(for: original)
        let clone = root.appendingPathComponent("clone.beamscan", isDirectory: true)
        try manager.copyItem(at: scan, to: clone)
        let cloneStore = try BeamPipeAnnotationStore(scan: clone, legacyDirectory: directory)
        let afterCopy = try cloneStore.loadNetwork(for: original)
        precondition(afterCopy.segments.map(\.id) == beforeCopy.segments.map(\.id))
        precondition(afterCopy.segments.map(\.nominalDiameterMeters) == beforeCopy.segments.map(\.nominalDiameterMeters))
        precondition(afterCopy.acceptedJoints == beforeCopy.acceptedJoints && afterCopy.placement == beforeCopy.placement)

        // Share an old scan whose store was never opened, preserving legacy segment identity.
        let unopened = try makeScan("unopened")
        let oldSidecar = try seedLegacyAxes([original: [axis], refined: [axis]], in: unopened, directory: directory)
        let unopenedStore = try BeamPipeAnnotationStore(scan: unopened, legacyDirectory: directory)
        precondition(!manager.fileExists(atPath: annotations(in: unopened).path))
        try unopenedStore.prepareForSharing()
        let sharedClone = root.appendingPathComponent("shared.beamscan", isDirectory: true)
        try manager.copyItem(at: unopened, to: sharedClone)
        let afterShare = try BeamPipeAnnotationStore(scan: sharedClone, legacyDirectory: directory)
        let priorID = try unopenedStore.loadNetwork(for: refined).segments.first?.id
        let sharedID = try afterShare.loadNetwork(for: refined).segments.first?.id
        precondition(sharedID != nil && priorID == sharedID)
        precondition(manager.fileExists(atPath: oldSidecar.path))
        let unopenedIndex = try Data(contentsOf: unopened.appendingPathComponent("index.json"))
        precondition(unopenedIndex == indexData)

        // Distinct legacy entries merge, the portable copy wins overlaps, and explicit deletions persist.
        let coexistSidecar = try seedLegacyAxes([original: [axis], refined: [axis]], in: scan, directory: directory)
        try store.prepareForSharing()
        let mergedKeys = try BeamPipeAnnotationStore.annotationGeometryKeys(in: scan)
        precondition(Set(mergedKeys) == [original, refined])
        let stillOriginal = try store.loadNetwork(for: original)
        precondition(stillOriginal.segments.map(\.id) == beforeCopy.segments.map(\.id))
        let independent = try store.load(for: refined)
        precondition(independent.count == 1)
        try store.save([], for: original)
        try store.prepareForSharing()
        let clearedOriginal = try store.load(for: original)
        let stillRefined = try store.load(for: refined)
        precondition(clearedOriginal.isEmpty && stillRefined.count == 1)
        try store.removeAll()
        try store.prepareForSharing()
        let clearedRefined = try store.load(for: refined)
        precondition(clearedRefined.isEmpty && manager.fileExists(atPath: coexistSidecar.path))

        // Import reads only embedded data and copies only validated geometry, leaving both source files untouched.
        let imported = try makeScan("imported")
        let importedStore = try BeamPipeAnnotationStore(scan: imported, legacyDirectory: directory)
        let sourceData = try Data(contentsOf: annotations(in: unopened))
        try BeamPipeAnnotationStore.copyAnnotations(from: unopened, to: imported, geometry: unrelated)
        precondition(!manager.fileExists(atPath: annotations(in: imported).path))
        try importedStore.save([axis], for: original)
        let destinationID = try importedStore.loadNetwork(for: original).segments.first?.id
        try BeamPipeAnnotationStore.copyAnnotations(from: unopened, to: imported, geometry: refined)
        try BeamPipeAnnotationStore.copyAnnotations(from: unopened, to: imported, geometry: original)
        let importedRefinedID = try importedStore.loadNetwork(for: refined).segments.first?.id
        let preservedOriginalID = try importedStore.loadNetwork(for: original).segments.first?.id
        let sourceAfterImport = try Data(contentsOf: annotations(in: unopened))
        precondition(importedRefinedID == sharedID && preservedOriginalID == destinationID)
        precondition(sourceAfterImport == sourceData)

        let malformed = try makeScan("malformed")
        let invalid = Data("{invalid json".utf8)
        try invalid.write(to: annotations(in: malformed))
        let malformedStore = try BeamPipeAnnotationStore(scan: malformed, legacyDirectory: directory)
        try requireError { _ = try BeamPipeAnnotationStore.annotationGeometryKeys(in: malformed) }
        let destinationData = try Data(contentsOf: annotations(in: imported))
        try requireError { try BeamPipeAnnotationStore.copyAnnotations(from: malformed, to: imported, geometry: original) }
        try requireError { try malformedStore.save([axis], for: original) }
        let malformedData = try Data(contentsOf: annotations(in: malformed))
        let destinationAfterFailure = try Data(contentsOf: annotations(in: imported))
        precondition(malformedData == invalid && destinationAfterFailure == destinationData)

        let equipmentScan = try makeScan("equipment")
        let equipmentStore = try BeamPipeAnnotationStore(scan: equipmentScan, legacyDirectory: directory)
        var equipmentNetwork = BeamPipeNetwork()
        let center = SIMD3<Float>(1, 2, 3)
        let axes: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let size = SIMD3<Float>(0.4, 0.6, 0.8)
        let ports = (0..<6).map { index -> BeamPipeEquipment.Port in
            let axis = index / 2
            let direction = axes[axis] * (index.isMultiple(of: 2) ? 1 : -1)
            return BeamPipeEquipment.Port(axisID: index + 1, atStart: true,
                                          position: center + direction * size[axis] / 2, outward: direction)
        }
        let box = BeamPipeEquipment(center: center, along: axes[0], up: axes[1], size: size, ports: ports)
        precondition(equipmentNetwork.confirmEquipment(box) && !equipmentNetwork.confirmEquipment(box))
        equipmentNetwork.placement = BeamPipeProjectPlacement(translationMeters: SIMD3(10, 20, 30), yawDegrees: 90)
        try equipmentStore.saveNetwork(equipmentNetwork, for: original)
        let data = try Data(contentsOf: annotations(in: equipmentScan))
        let document = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(document["version"] as? Int == 4)
        let reopenedEquipment = try equipmentStore.loadNetwork(for: original)
        precondition(reopenedEquipment.segments.isEmpty && reopenedEquipment.hasGeometry)
        let body = reopenedEquipment.equipment[0]
        precondition(body.id == equipmentNetwork.equipment[0].id && body.measurement.size == box.size)
        precondition(body.measurement.ports.map(\.position) == ports.map(\.position))
        try BeamPipeAnnotationStore.copyAnnotations(from: equipmentScan, to: imported, geometry: original)
        try BeamPipeAnnotationStore.copyAnnotations(from: equipmentScan, to: imported, geometry: refined)
        let preserved = try importedStore.loadNetwork(for: original)
        precondition(preserved.segments.first?.id == destinationID && preserved.equipment.isEmpty)
        let equipmentClone = try makeScan("equipment-copy")
        try BeamPipeAnnotationStore.copyAnnotations(from: equipmentScan, to: equipmentClone, geometry: original)
        let cloneEquipmentStore = try BeamPipeAnnotationStore(scan: equipmentClone, legacyDirectory: directory)
        let clonedEquipment = try cloneEquipmentStore.loadNetwork(for: original)
        precondition(clonedEquipment.equipment.map(\.id) == [body.id])
        let sourceAfterCopy = try Data(contentsOf: annotations(in: equipmentScan))
        precondition(data == sourceAfterCopy)

        let exchange = try BeamPipeExchange.json(clonedEquipment, geometry: original)
        let payload = try JSONSerialization.jsonObject(with: exchange) as! [String: Any]
        precondition(payload["version"] as? Int == 2 && (payload["pipes"] as! [Any]).isEmpty)
        let exported = (payload["equipment"] as! [[String: Any]])[0]
        func vector(_ object: Any?) -> SIMD3<Double> {
            let xyz = object as! [String: Double]
            return SIMD3(xyz["x"]!, xyz["y"]!, xyz["z"]!)
        }
        precondition(simd_distance(vector(exported["center"]), SIMD3(13, 21, 32)) < 0.00001)
        precondition(simd_distance(vector(exported["along"]), SIMD3(0, 1, 0)) < 0.00001)
        precondition(simd_distance(vector(exported["up"]), SIMD3(0, 0, 1)) < 0.00001)
        precondition(simd_distance(vector(exported["across"]), SIMD3(1, 0, 0)) < 0.00001)
        let exportedPorts = exported["ports"] as! [[String: Any]]
        precondition(exportedPorts.count == 6)
        precondition(simd_distance(vector(exportedPorts[0]["position"]), SIMD3(13, 21.2, 32)) < 0.00001)
        precondition(simd_distance(vector(exportedPorts[0]["outward"]), SIMD3(0, 1, 0)) < 0.00001)
        if let exportPath = CommandLine.arguments.dropFirst().first {
            try exchange.write(to: URL(fileURLWithPath: exportPath), options: .atomic)
        }

        let beforeDeletion = equipmentNetwork
        equipmentNetwork.append(axis, detectionID: 3)
        equipmentNetwork.append(axis, detectionID: 4)
        let beforePipeDeletion = equipmentNetwork
        equipmentNetwork.removeSegment(equipmentNetwork.segments[0].id)
        equipmentNetwork.removeEquipment(body.id)
        try equipmentStore.saveNetwork(equipmentNetwork, for: original)
        let afterRemoval = try equipmentStore.loadNetwork(for: original)
        precondition(afterRemoval.equipment.isEmpty && afterRemoval.placement == equipmentNetwork.placement)
        precondition(afterRemoval.segments.map(\.detectionID) == [4])
        precondition(afterRemoval.hiddenDetectionIDs == [3] && afterRemoval.hiddenEquipmentKeys == [box.key])
        // Undo writes the previous complete network back through the same portable store.
        try equipmentStore.saveNetwork(beforePipeDeletion, for: original)
        let afterUndo = try equipmentStore.loadNetwork(for: original)
        precondition(afterUndo.equipment.map(\.id) == [body.id] && afterUndo.segments.map(\.detectionID) == [3, 4])
        precondition(afterUndo.hiddenDetectionIDs == nil && afterUndo.hiddenEquipmentKeys == nil)
        var onlyHiding = BeamPipeNetwork()
        onlyHiding.hideDetection(3)
        onlyHiding.hideEquipment(box.key)
        try equipmentStore.saveNetwork(onlyHiding, for: original)
        let onlyHidden = try equipmentStore.loadNetwork(for: original)
        precondition(!onlyHidden.hasGeometry && onlyHidden.hiddenDetectionIDs == [3] && onlyHidden.hiddenEquipmentKeys == [box.key])
        try requireError { _ = try BeamPipeExchange.json(onlyHidden, geometry: original) }
        try equipmentStore.saveNetwork(beforeDeletion, for: original)

        let linked = try makeScan("linked")
        try manager.createSymbolicLink(at: annotations(in: linked), withDestinationURL: annotations(in: unopened))
        try requireError { _ = try BeamPipeAnnotationStore.annotationGeometryKeys(in: linked) }
    }

    private static func seedLegacyAxes(_ axes: [BeamPipeGeometryKey: [BeamPipeFitter.Fit]],
                                       in scan: URL, directory: URL) throws -> URL {
        struct Entry: Encodable {
            let geometry: BeamPipeGeometryKey
            let axes: [BeamPipeFitter.Fit]
        }
        struct LegacyArchive: Encodable {
            let version = 1
            let entries: [Entry]
        }
        let index = scan.appendingPathComponent("index.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: index.path)
        let device = attributes[.systemNumber] as! NSNumber
        let inode = attributes[.systemFileNumber] as! NSNumber
        let created = attributes[.creationDate] as! Date
        let identity = "\(device.uint64Value):\(inode.uint64Value):\(created.timeIntervalSince1970.bitPattern)"
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(name).appendingPathExtension("json")
        let archive = LegacyArchive(entries: axes.map { Entry(geometry: $0.key, axes: $0.value) })
        try JSONEncoder().encode(archive).write(to: file, options: .atomic)
        return file
    }

    private static func requireError(_ action: () throws -> Void) throws {
        do {
            try action()
        } catch {
            return
        }
        preconditionFailure("Invalid annotation data was accepted.")
    }

    private static func verifyDiameterSemantics(in root: URL, geometry: BeamPipeGeometryKey) throws {
        let scan = root.appendingPathComponent("diameter.beamscan", isDirectory: true)
        let archive = scan.appendingPathComponent("pipe-annotations.json")
        let directory = root.appendingPathComponent("legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: false)
        try Data("pipes".utf8).write(to: scan.appendingPathComponent("index.json"))
        let store = try BeamPipeAnnotationStore(scan: scan, legacyDirectory: directory)
        let info: [BeamPipeDiameterInfo?] = [
            .init(surface: .insulation, metalOutsideDiameterMeters: 0.089, nominalDiameterMeters: 0.08),
            .init(surface: .metal), .init(surface: .unknown), nil, .init(nominalDiameterMeters: 0.1)
        ]
        var network = BeamPipeNetwork()
        for i in info.indices {
            let origin = SIMD3<Float>(0, Float(i), 0)
            network.append(.init(start: origin, end: origin + SIMD3(1, 0, 0), outsideDiameter: 0.11,
                                 radialRMSError: 0.001, angularCoverageDegrees: 180))
        }
        let ids = network.segments.map(\.id)
        network.setNominalDiameter(0.1, for: ids[4])
        try store.saveNetwork(network, for: geometry)
        let old = try store.loadNetwork(for: geometry)
        precondition(old.segments[0].diameterInfo == nil && old.segments[4].diameterInfo == info[4])
        let legacy = try JSONSerialization.jsonObject(with: BeamPipeExchange.json(old, geometry: geometry)) as! [String: Any]
        precondition(legacy["version"] as? Int == 1)
        for (id, value) in zip(ids, info) { precondition(network.setDiameterInfo(value, for: id)) }
        precondition(!network.setDiameterInfo(.init(metalOutsideDiameterMeters: 0), for: ids[0]))
        precondition(!network.setDiameterInfo(.init(nominalDiameterMeters: .nan), for: ids[0]))
        try store.saveNetwork(network, for: geometry)
        let reopened = try BeamPipeAnnotationStore(scan: scan, legacyDirectory: directory).loadNetwork(for: geometry)
        precondition(reopened.segments.map(\.diameterInfo) == info && reopened.segments.map(\.id) == ids)
        precondition(reopened.axes.allSatisfy { $0.outsideDiameter == 0.11 })
        let imported = root.appendingPathComponent("diameter-import.beamscan", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: false)
        try Data("pipes".utf8).write(to: imported.appendingPathComponent("index.json"))
        try BeamPipeAnnotationStore.copyAnnotations(from: scan, to: imported, geometry: geometry)
        let copied = try BeamPipeAnnotationStore(scan: imported, legacyDirectory: directory).loadNetwork(for: geometry)
        precondition(copied.segments.map(\.diameterInfo) == info && copied.segments.map(\.id) == ids)
        if let path = CommandLine.arguments.dropFirst(2).first {
            var assigned = BeamPipeNetwork()
            assigned.segments = [copied.segments[0]]
            try BeamPipeExchange.json(assigned, geometry: geometry).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let payload = try JSONSerialization.jsonObject(with: BeamPipeExchange.json(reopened, geometry: geometry)) as! [String: Any]
        precondition(payload["version"] as? Int == 3 && payload["lengthUnit"] as? String == "m")
        let pipes = payload["pipes"] as! [[String: Any]]
        for (id, value) in zip(ids, info) {
            let pipe = pipes.first { $0["id"] as? String == id.uuidString }!
            precondition((pipe["measuredOutsideDiameterMeters"] as? NSNumber)?.floatValue == 0.11)
            precondition(pipe["surface"] as? String == value?.surface?.rawValue)
            precondition((pipe["metalOutsideDiameterMeters"] as? NSNumber)?.floatValue == value?.metalOutsideDiameterMeters)
            precondition((pipe["nominalDiameterMeters"] as? NSNumber)?.floatValue == value?.nominalDiameterMeters)
        }
        var document = try JSONSerialization.jsonObject(with: Data(contentsOf: archive)) as! [String: Any]
        precondition(document["version"] as? Int == 6 && document["marker"] as? String == "BeamPipeAnnotations/v6")
        for number in [5, 6, 7] {
            document["version"] = number
            document.removeValue(forKey: "marker")
            let unknown = try JSONSerialization.data(withJSONObject: document)
            try unknown.write(to: archive)
            try requireError { _ = try store.loadNetwork(for: geometry) }
            try requireError { try store.saveNetwork(network, for: geometry) }
            let preserved = try Data(contentsOf: archive)
            precondition(preserved == unknown)
        }
    }

    private static func verifyCorrectedJointTolerance(in root: URL, geometry: BeamPipeGeometryKey) throws {
        let baseline = BeamPipeFitter.Fit(start: .zero, end: SIMD3(1, 0, 0), outsideDiameter: 0.110,
                                          radialRMSError: 0, angularCoverageDegrees: 360)
        let points = (0..<128).map { i -> SIMD3<Float> in
            let angle = Float(i) * .pi / 64
            return SIMD3(0.5, 0.055 * cos(angle), 0.055 * sin(angle))
        }
        let support = BeamPipeFitter.AxisSupport(fit: baseline, points: points, anchor: points[0],
                                                 u: SIMD3(0, 1, 0), v: SIMD3(0, 0, 1))
        let corrected = support.translated(by: SIMD3(0, 0.009, -0.006))
        let squared = points.map { p -> Float in
            let residual = hypot(p.y - 0.009, p.z + 0.006) - 0.055
            return residual * residual
        }
        let tolerance = 3 * sqrt(squared.reduce(0, +) / Float(squared.count))
        precondition(tolerance > 0.008 && tolerance < 0.025)
        func connected(at miss: Float) -> BeamPipeNetwork {
            var network = BeamPipeNetwork()
            network.append(corrected)
            let origin = corrected.end + SIMD3(0.04, 0.04, miss)
            network.append(.init(start: origin, end: origin + SIMD3(0, 1, 0), outsideDiameter: 0.11,
                                 radialRMSError: 0.001, angularCoverageDegrees: 180))
            return network
        }
        var network = connected(at: tolerance - 0.0001)
        precondition(network.proposedJoints.count == 1 && network.proposedJoints.first?.kind == .elbow)
        precondition(connected(at: tolerance + 0.0001).proposedJoints.isEmpty)
        precondition(network.acceptJoint(network.proposedJoints[0].id))
        let neighbor = SIMD3<Float>(0, 0, -0.115)
        network.append(.init(start: corrected.start + neighbor, end: corrected.end + neighbor,
                             outsideDiameter: 0.11, radialRMSError: 0.002, angularCoverageDegrees: 180))
        precondition(network.acceptedJoints.count == 1 && network.proposedJoints.isEmpty)

        // The v2 sidecar contains the stored radial error, not a retrospective
        // re-fit. Read it again before and after a save through the current API.
        let file = root.appendingPathComponent("corrected.db")
        try Data("pipe-network".utf8).write(to: file)
        let directory = root.appendingPathComponent("corrected-v2", isDirectory: true)
        let store = try BeamPipeAnnotationStore(source: file, directory: directory)
        try store.saveNetwork(network, for: geometry)
        let sidecar = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)[0]
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as! [String: Any]
        precondition(document["version"] as? Int == 2)
        for _ in 0..<2 {
            let reopened = try BeamPipeAnnotationStore(source: file, directory: directory)
            let saved = try reopened.loadNetwork(for: geometry)
            precondition(saved.segments.map(\.id) == network.segments.map(\.id))
            precondition(saved.acceptedJoints == network.acceptedJoints && saved.proposedJoints.isEmpty)
            precondition(saved.axes[0].radialRMSError == corrected.radialRMSError)
            precondition(saved.axes[0].start == corrected.start && saved.axes[0].end == corrected.end)
            try reopened.saveNetwork(saved, for: geometry)
        }
    }

    private static func verifyNetwork(store: BeamPipeAnnotationStore, geometry: BeamPipeGeometryKey) throws {
        func measurement(_ start: SIMD3<Float>, _ end: SIMD3<Float>, diameter: Float) -> BeamPipeFitter.Fit {
            BeamPipeFitter.Fit(start: start, end: end, outsideDiameter: diameter,
                               radialRMSError: 0.001, angularCoverageDegrees: 220)
        }
        var network = BeamPipeNetwork()
        network.append(measurement(SIMD3(0, 0, 0), SIMD3(1, 0, 0), diameter: 0.11))
        network.append(measurement(SIMD3(1.08, 0, 0), SIMD3(2, 0, 0), diameter: 0.09))
        network.append(measurement(SIMD3(2.06, 0.06, 0), SIMD3(2.06, 0.95, 0), diameter: 0.09))
        network.append(measurement(SIMD3(0.5, 0.09, 0), SIMD3(0.5, 0.9, 0), diameter: 0.07))
        let ids = network.segments.map(\.id)
        for (id, diameter) in zip(ids, [Float(0.1), 0.08, 0.08, 0.065]) {
            network.setNominalDiameter(diameter, for: id)
        }
        network.placement = BeamPipeProjectPlacement(translationMeters: SIMD3(10, 20, 30), yawDegrees: 90)
        let joints = network.proposedJoints
        precondition(joints.count == 3 && Set(joints.map { $0.kind.rawValue }) == ["reducer", "elbow", "tee"])
        let tee = joints.first(where: { $0.kind == .tee })!
        precondition(tee.ports == [
            BeamPipeNetwork.Port(segmentID: ids[0], location: .interior),
            BeamPipeNetwork.Port(segmentID: ids[3], location: .start)
        ])
        for joint in joints { precondition(network.acceptJoint(joint.id)) }
        precondition(network.isValid && network.proposedJoints.isEmpty)
        if case .failure(.confirmedFitting) = network.previewStraightening([ids[0], ids[1]]) {} else {
            preconditionFailure("A confirmed reducer must be kept between selected fragments")
        }
        try store.saveNetwork(network, for: geometry)
        var restored = try store.loadNetwork(for: geometry)
        precondition(restored.acceptedJoints == network.acceptedJoints && restored.placement == network.placement)

        let data = try BeamPipeExchange.json(restored, geometry: geometry)
        let document = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(document["lengthUnit"] as? String == "m")
        let exported = document["acceptedJoints"] as! [[String: Any]]
        precondition(exported.count == 3)
        let teeExport = exported.first(where: { $0["kind"] as? String == "tee" })!
        let junction = teeExport["position"] as! [String: Double]
        precondition(abs(junction["x"]! - 10) < 0.0001)
        precondition(abs(junction["y"]! - 20.5) < 0.0001)
        precondition(abs(junction["z"]! - 30) < 0.0001)
        precondition(restored.setAxis(start: SIMD3(1.08, 0.2, 0), end: SIMD3(2, 0.2, 0), for: ids[1]))
        precondition(restored.acceptedJoints == [tee] && restored.isValid)
        precondition(restored.segments[1].measurement.start == SIMD3(1.08, 0, 0))

        try verifyParallelAxes(store: store, geometry: geometry)
        try verifyStraightRun(store: store, geometry: geometry)
        var detected = BeamPipeNetwork()
        let observed = network.segments[0].measurement
        let correction = BeamPipeNetwork.AxisOverride(start: observed.start + SIMD3(0, 0.006, 0),
                                                      end: observed.end + SIMD3(0, 0.006, 0))
        detected.append(observed, projectAxis: correction)
        try store.saveNetwork(detected, for: geometry)
        let accepted = try store.loadNetwork(for: geometry)
        precondition(accepted.segments[0].measurement.start == observed.start && accepted.segments[0].start == correction.start)
        precondition(accepted.segments[0].measurement.end == observed.end && accepted.segments[0].end == correction.end)
        try store.saveNetwork(network, for: geometry)
    }

    private static func verifyParallelAxes(store: BeamPipeAnnotationStore, geometry: BeamPipeGeometryKey) throws {
        var network = BeamPipeNetwork()
        let reference = BeamPipeNetwork.AxisOverride(start: SIMD3(4, 0.4, 0), end: .zero)
        let measured = BeamPipeNetwork.AxisOverride(start: SIMD3(0, 0.035, 0.45), end: SIMD3(4, 0.555, 0.53))
        func measurement(_ axis: BeamPipeNetwork.AxisOverride, diameter: Float) -> BeamPipeFitter.Fit {
            BeamPipeFitter.Fit(start: axis.start, end: axis.end, outsideDiameter: diameter,
                               radialRMSError: 0.002, angularCoverageDegrees: 180)
        }
        network.append(measurement(reference, diameter: 0.090))
        network.append(measurement(measured, diameter: 0.080))
        let target = network.segments[1].id
        network.setNominalDiameter(0.065, for: target)
        guard let aligned = measured.aligned(parallelTo: reference) else {
            preconditionFailure("Two adjacent pipes with different sizes can still share a slope")
        }
        let direction = simd_normalize(aligned.end - aligned.start)
        let referenceDirection = simd_normalize(reference.start - reference.end)
        precondition(simd_distance(direction, referenceDirection) < 0.000001)
        precondition(simd_distance((measured.start + measured.end) / 2, (aligned.start + aligned.end) / 2) < 0.000001)
        precondition(abs(simd_distance(aligned.start, aligned.end) - simd_distance(measured.start, measured.end)) < 0.000001)
        let perpendicular = BeamPipeNetwork.AxisOverride(start: .zero, end: SIMD3(0, 0, 1))
        precondition(measured.aligned(parallelTo: perpendicular) == nil)
        precondition(measured.aligned(parallelTo: BeamPipeNetwork.AxisOverride(start: .zero, end: .zero)) == nil)

        precondition(network.setAxis(start: aligned.start, end: aligned.end, for: target))
        try store.saveNetwork(network, for: geometry)
        let restored = try store.loadNetwork(for: geometry)
        precondition(restored.isValid)
        precondition(restored.segments[0].start == reference.start && restored.segments[0].end == reference.end)
        precondition(restored.segments[1].nominalDiameterMeters == 0.065)
        let data = try BeamPipeExchange.json(restored, geometry: geometry)
        let document = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let pipes = document["pipes"] as! [[String: Any]]
        let pipe = pipes.first { ($0["id"] as? String)?.lowercased() == target.uuidString.lowercased() }!
        let exportedStart = pipe["start"] as! [String: Double]
        let exportedMeasuredStart = pipe["measuredStart"] as! [String: Double]
        precondition(abs(exportedStart["y"]! + Double(aligned.start.z)) < 0.000001)
        precondition(abs(exportedMeasuredStart["y"]! + Double(measured.start.z)) < 0.000001)
        precondition(restored.segments[1].end == aligned.end)
    }

    private static func verifyStraightRun(store: BeamPipeAnnotationStore, geometry: BeamPipeGeometryKey) throws {
        var network = BeamPipeNetwork()
        func append(_ start: SIMD3<Float>, _ end: SIMD3<Float>) {
            network.append(BeamPipeFitter.Fit(start: start, end: end, outsideDiameter: 0.090,
                                              radialRMSError: 0.002, angularCoverageDegrees: 180))
        }
        // Three pieces of a sagging, sloped run. The middle was picked in reverse.
        append(SIMD3(0, 0, 0), SIMD3(1.015, 0.081, 0))
        append(SIMD3(2, 0.177, 0.005), SIMD3(1, 0.080, 0))
        append(SIMD3(2.095, 0.193, 0.004), SIMD3(3.10, 0.31, 0))
        append(SIMD3(0, 0.002, 0.027), SIMD3(1.015, 0.083, 0.027))
        append(SIMD3(3.2, 0.32, 0), SIMD3(3.2, 1.32, 0))
        append(SIMD3(4, 0.40, 0), SIMD3(5, 0.50, 0))
        append(SIMD3(1.075, 0.09, 0.053), SIMD3(2.03, 0.177, 0.053))
        let ids = network.segments.map(\.id)
        let run = Set(ids.prefix(3))
        func refused(_ selection: Set<UUID>, because issue: BeamPipeNetwork.StraighteningIssue) {
            let original = network.segments.map(\.axis)
            guard case .failure(let actual) = network.previewStraightening(selection) else {
                preconditionFailure("Accepted a selection that is not a straight run")
            }
            precondition(actual == issue)
            precondition(!network.straightenRun(selection))
            precondition(zip(original, network.segments.map(\.axis)).allSatisfy {
                $0.start == $1.start && $0.end == $1.end
            })
        }
        refused([ids[0], ids[3]], because: .overlap)
        refused([ids[2], ids[4]], because: .differentDirections)
        refused([ids[2], ids[5]], because: .longGap)
        refused([ids[0], ids[6]], because: .offset)
        network.setNominalDiameter(0.080, for: ids[0])
        network.setNominalDiameter(0.100, for: ids[1])
        refused(run, because: .differentSizes)
        network.setNominalDiameter(0.080, for: ids[1])

        let original = network.segments.map(\.measurement)
        let proposal = try network.previewStraightening(run).get()
        precondition((0.005...0.035).contains(proposal.maximumShift))
        precondition(network.segments.allSatisfy { $0.axisOverride == nil }, "Preview changed the stored axes")
        precondition(network.straightenRun(run) && network.isValid)
        let axes = network.segments.map(\.axis)
        let direction = simd_normalize(axes[0].end - axes[0].start)
        precondition(direction.y > 0.09 && direction.y < 0.11, "The measured slope was lost")
        precondition(simd_distance(axes[0].end, axes[1].end) < 0.000_001, "Small overlap must not export twice")
        precondition(abs(simd_distance(axes[1].start, axes[2].start) - 0.095) < 0.003, "Missing data was bridged")
        precondition(simd_dot(axes[1].start - axes[1].end, direction) > 0, "Start and end swapped")
        for axis in axes.prefix(3) {
            for point in [axis.start, axis.end] {
                precondition(simd_length(simd_cross(point - axes[0].start, direction)) < 0.000_001)
            }
        }
        precondition(network.segments.dropFirst(3).allSatisfy { $0.axisOverride == nil })
        precondition(network.segments[1].nominalDiameterMeters == 0.080)
        try store.saveNetwork(network, for: geometry)
        let reopened = try store.loadNetwork(for: geometry)
        precondition(reopened.segments.map(\.id) == ids)
        precondition(zip(reopened.segments, original).allSatisfy { $0.measurement.start == $1.start && $0.measurement.end == $1.end })
        let json = try BeamPipeExchange.json(reopened, geometry: geometry)
        let document = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let exported = document["pipes"] as! [[String: Any]]
        let second = exported.first { ($0["id"] as? String)?.lowercased() == ids[1].uuidString.lowercased() }!
        let start = second["start"] as! [String: Double]
        let measuredStart = second["measuredStart"] as! [String: Double]
        precondition(abs(start["z"]! - Double(axes[1].start.y)) < 0.000_001)
        precondition(abs(measuredStart["z"]! - Double(original[1].start.y)) < 0.000_001)
    }

    private static func hash(_ positions: [SIMD4<Float>], pose: simd_float4x4 = matrix_identity_float4x4,
                             indices: [UInt32] = [0, 1, 2]) throws -> String {
        var hash = BeamPipeGeometryHasher()
        try positions.withUnsafeBytes { vertices in
            try indices.withUnsafeBytes {
                try hash.appendSurface(id: 3, model: pose, vertexCount: positions.count, vertices: vertices,
                                       vertexStride: MemoryLayout<SIMD4<Float>>.stride, indices: $0)
            }
        }
        return hash.fingerprint
    }
}
