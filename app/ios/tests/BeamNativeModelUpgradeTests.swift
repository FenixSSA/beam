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
enum BeamNativeModelUpgradeTests {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fatalError("Pass a .beamscan fixture with depth and color")
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let scan = root.appendingPathComponent("fixture.beamscan", isDirectory: true)
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: scan)
        let filter = BeamDepthFilter(confidence: 2)
        let indexURL = scan.appendingPathComponent("index.json")
        let index = try Data(contentsOf: indexURL)
        let block = BeamScanStore.blockURL(0, in: scan)
        let blockBytes = try Data(contentsOf: block)
        let modelDirectory = scan.appendingPathComponent(".models", isDirectory: true)
        if files.fileExists(atPath: modelDirectory.path) { try files.removeItem(at: modelDirectory) }
        try files.createDirectory(at: modelDirectory, withIntermediateDirectories: false)

        func archive(version: Int) -> URL {
            var digest = SHA256()
            digest.update(data: Data("beam-native-model-v\(version)/\(filter.minimum)/\(filter.maximum)/\(filter.confidence)".utf8))
            digest.update(data: index)
            let key = digest.finalize().map { String(format: "%02x", $0) }.joined()
            return modelDirectory.appendingPathComponent(key + ".zip")
        }
        let v4 = archive(version: 4)
        let v5 = archive(version: 5)
        let v6 = archive(version: 6)
        let v7 = archive(version: 7)
        let v8 = archive(version: 8)
        var current = archive(version: BeamPoseRefinement.isAvailable ? 19 : 17)
        func currentURL() throws -> URL {
            guard BeamPoseRefinement.isAvailable else { return archive(version: 17) }
            let reader = try BeamScanStore.Reader(url: scan)
            let input = try BeamScanTrajectory.inputKey(reader: reader)
            var hash = SHA256()
            let token = "beam-native-model-v19/auto/\(input)/\(filter.minimum)/\(filter.maximum)/\(filter.confidence)"
            hash.update(data: Data(token.utf8))
            hash.update(data: index)
            return modelDirectory.appendingPathComponent(hash.finalize().map { String(format: "%02x", $0) }.joined() + ".zip")
        }
        current = try currentURL()
        try BeamNativeOBJExporter.writePackage(from: scan, to: v4, filter: filter, isCancelled: { false })
        let legacyBytes = try Data(contentsOf: v4)

        func verifyPreview(_ expected: URL?, excluding rejected: Set<URL> = []) {
            let preview = BeamNativeModel.preview(for: scan, filter: filter, excluding: rejected)
            precondition(preview?.archive == expected,
                         "Expected \(String(describing: expected)), got \(String(describing: preview?.archive))")
            if let expected { precondition(preview?.requiresUpgrade == (expected != current), "Expected only the latest version to be current") }
        }
        func verifySingleReaderForPreview() throws {
            let reader = try BeamScanStore.Reader(url: scan)
            let savedIndex = root.appendingPathComponent("saved-index.json")
            try files.moveItem(at: indexURL, to: savedIndex)
            func check(_ expected: URL?, excluding rejected: Set<URL> = []) {
                let preview = BeamNativeModel.preview(for: reader, filter: filter, excluding: rejected)
                precondition(preview?.archive == expected)
                if let expected { precondition(preview?.requiresUpgrade == (expected != current)) }
            }
            check(v4)
            check(nil, excluding: [v4])
            try Data().write(to: current)
            check(v4)
            try legacyBytes.write(to: current)
            check(current)
            check(v4, excluding: [current])
            try files.removeItem(at: current)
            try files.removeItem(at: v4)
            check(nil)
            try legacyBytes.write(to: v4)
            try files.moveItem(at: savedIndex, to: indexURL)
        }
        try verifySingleReaderForPreview()
        verifyPreview(v4)
        try Data().write(to: v5)
        verifyPreview(v4)
        try files.removeItem(at: v5)
        try files.copyItem(at: v4, to: v5)

        verifyPreview(v5)
        try Data().write(to: v6)
        verifyPreview(v5)
        try files.removeItem(at: v6)
        try files.copyItem(at: v4, to: v6)

        verifyPreview(v6)
        try files.copyItem(at: v4, to: v7)
        try files.copyItem(at: v4, to: v8)
        let legacy = [v8, v7, v6, v5, v4]
        let legacyNames = Set(legacy.map(\.lastPathComponent))
        func verifyLegacyPreserved() throws {
            verifyPreview(v8)
            verifyPreview(v7, excluding: [v8])
            verifyPreview(v6, excluding: [v8, v7])
            verifyPreview(v5, excluding: [v8, v7, v6])
            verifyPreview(v4, excluding: [v8, v7, v6, v5])
            verifyPreview(nil, excluding: Set(legacy))
            precondition(BeamNativeModel.cached(for: scan, filter: filter) == nil,
                         "An older archive was treated as current for export")
            let contents = try files.contentsOfDirectory(atPath: modelDirectory.path)
            let bytes = try legacy.map { try Data(contentsOf: $0) }
            precondition(Set(contents) == legacyNames && bytes.allSatisfy { $0 == legacyBytes },
                         "An older archive changed or staging leaked")
        }

        try verifyLegacyPreserved()
        var cancel = false
        do {
            _ = try BeamNativeModel.prepare(for: scan, filter: filter, progress: { phase in
                if case .packaging = phase { cancel = true }
            }, isCancelled: { cancel })
            fatalError("Expected cancellation during packaging")
        } catch is CancellationError {}
        try verifyLegacyPreserved()

        do {
            _ = try BeamNativeModel.prepare(for: scan, filter: filter, progress: { _ in }, isCancelled: {
                let contents = try? files.contentsOfDirectory(atPath: modelDirectory.path)
                return contents?.contains { !legacyNames.contains($0) } == true
            })
            fatalError("Expected cancellation before publishing the completed ZIP")
        } catch is CancellationError {}
        try verifyLegacyPreserved()

        let movedBlock = root.appendingPathComponent("saved-block")
        try files.moveItem(at: block, to: movedBlock)
        let failedBuild = Result {
            try BeamNativeModel.prepare(for: scan, filter: filter, progress: { _ in }, isCancelled: { false })
        }
        try files.moveItem(at: movedBlock, to: block)
        current = try currentURL()
        guard case .failure = failedBuild else { fatalError("Expected a missing source block to fail the build") }
        try verifyLegacyPreserved()

        let updated = try BeamNativeModel.prepare(for: scan, filter: filter, progress: { _ in }, isCancelled: { false })
        precondition(updated == current && BeamNativeModel.cached(for: scan, filter: filter) == current)
        let cachePriority = [current] + legacy
        for mask in 0..<(1 << cachePriority.count) {
            let rejected = Set(cachePriority.enumerated().compactMap { index, url in
                mask & (1 << index) == 0 ? nil : url
            })
            verifyPreview(cachePriority.first { !rejected.contains($0) }, excluding: rejected)
        }

        let invalidContents = Data("Invalid prepared model".utf8)
        try invalidContents.write(to: current, options: .atomic)
        verifyPreview(v8, excluding: [current])
        var cancelReplacement = false
        do {
            _ = try BeamNativeModel.prepare(for: scan, filter: filter, replacing: current, progress: { phase in
                if case .packaging = phase { cancelReplacement = true }
            }, isCancelled: { cancelReplacement })
            fatalError("Expected cancellation while replacing a rejected model")
        } catch is CancellationError {}
        let rejectedContents = try Data(contentsOf: current)
        precondition(rejectedContents == invalidContents, "A canceled replacement changed the current archive")
        let replacement = try BeamNativeModel.prepare(for: scan, filter: filter, replacing: current, progress: { _ in },
                                                       isCancelled: { false })
        let replacementBytes = try Data(contentsOf: replacement)
        precondition(replacement == current && replacementBytes != invalidContents && replacementBytes.starts(with: [0x50, 0x4b]))
        verifyPreview(current)

        let reused = try BeamNativeModel.prepare(for: scan, filter: filter, progress: { _ in
            fatalError("Repeated export rebuilt an up-to-date archive")
        }, isCancelled: { false })
        precondition(reused == current)
        let copy = try BeamNativeModel.shareableCopy(of: reused, named: "fixture", in: root.appendingPathComponent("export"))
        let copyBytes = try Data(contentsOf: copy)
        let finalIndex = try Data(contentsOf: indexURL)
        let finalBlock = try Data(contentsOf: block)
        let finalLegacy = try legacy.map { try Data(contentsOf: $0) }
        let finalContents = try files.contentsOfDirectory(atPath: modelDirectory.path)
        precondition(copyBytes == replacementBytes && finalIndex == index && finalBlock == blockBytes)
        precondition(finalLegacy.allSatisfy { $0 == legacyBytes })
        precondition(Set(finalContents) == legacyNames.union([current.lastPathComponent]))
        try verifyTrajectoryIsolation(scan: scan, filter: filter, root: root)
        print("Legacy previews, all cache rejection combinations, atomic rebuild, cancellation and cached export verified.")
    }

    private static func verifyTrajectoryIsolation(scan: URL, filter: BeamDepthFilter, root: URL) throws {
        let reader = try BeamScanStore.Reader(url: scan)
        var poses: [Int: simd_float4x4] = [:]
        try reader.forEachMetadata(while: { true }) { metadata in
            var moved = metadata.geometry.cameraToWorld
            moved.columns.3.z += 0.125
            poses[poses.count] = moved
        }
        let refined = try BeamScanTrajectory(reader: reader, poses: poses)
        func export(_ trajectory: BeamScanTrajectory) throws -> (URL, Float) {
            precondition(BeamNativeModel.preview(for: reader, filter: filter, trajectory: trajectory) == nil)
            let zip = try BeamNativeModel.prepare(for: scan, filter: filter, trajectory: trajectory,
                                                  progress: { _ in }, isCancelled: { false })
            precondition(BeamNativeModel.cached(for: scan, filter: filter, trajectory: trajectory) == zip)
            let dir = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            try BeamZIP.unpackModel(zip, into: dir, isCancelled: { false })
            let obj = try String(contentsOf: dir.appendingPathComponent("mesh.obj"), encoding: .utf8)
            precondition(obj.contains("# Beam trajectory \(trajectory.identifier)\n"))
            let z = obj.split(separator: "\n").compactMap { line -> Float? in
                guard line.hasPrefix("v ") else { return nil }
                return Float(line.split(separator: " ")[3])
            }
            guard let closest = z.max() else { fatalError("Empty OBJ") }
            return (zip, closest)
        }
        let (source, z) = try export(.original)
        let (updated, movedZ) = try export(refined)
        precondition(source != updated && abs(movedZ - z - 0.125) < 0.001)
        precondition(BeamNativeModel.cached(for: scan, filter: filter, trajectory: .original) == source)
        print("F02 separate original and refined model caches and 125 mm single pose application passed")
    }
}
