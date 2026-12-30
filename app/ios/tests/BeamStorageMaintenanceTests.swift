// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamStorageMaintenanceTests {
    static func verifyCaptureReserve() {
        let reserve = BeamStorageMaintenance.CaptureReserve(frameBytes: 1_000_000, indexBytes: 32_768, photoBytes: 4_000_000)
        precondition(reserve.requiredBytes >= 9_032_768)
        precondition(reserve.state(available: nil) == .unknown)
        precondition(reserve.state(available: reserve.requiredBytes - 1) == .stop)
        precondition(reserve.state(available: reserve.requiredBytes) == .warning)
        precondition(reserve.state(available: reserve.requiredBytes + 1) == .warning)
        precondition(reserve.state(available: 200_000_000) == .normal)
        let plain = BeamStorageMaintenance.CaptureReserve(frameBytes: 1_000_000, indexBytes: 32_768, photoBytes: 0)
        precondition(plain.requiredBytes + 4_000_000 == reserve.requiredBytes)
    }

    static func main() async throws {
        verifyCaptureReserve()
        let manager = FileManager.default
        let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: parent) }
        let archives = parent.appendingPathComponent("Documents/BeamCaptureChecks", isDirectory: true)
        let caches = parent.appendingPathComponent("Caches", isDirectory: true)
        let temporary = parent.appendingPathComponent("tmp", isDirectory: true)
        let now = Date()
        let old = now.addingTimeInterval(-48 * 3600)
        let recent = now.addingTimeInterval(-60)

        func write(_ dir: URL, _ name: String, size: Int, modified: Date = Date()) throws -> URL {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(name)
            try Data(repeating: 1, count: size).write(to: file)
            try manager.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            return file
        }

        let scan = archives.appendingPathComponent("recorded.beamscan", isDirectory: true)
        let raw = try write(scan, "block-0.rgbd", size: 100)
        let index = try write(scan, "index.json", size: 15)
        let folder = try write(scan, ".beam-library-folder", size: 36)
        let notes = try write(scan, "measurements.json", size: 20)
        let resume = try write(scan, "world-map.beam", size: 15)
        let model = try write(scan.appendingPathComponent(".models"), "current.zip", size: 200)
        let textureRoot = caches.appendingPathComponent(BeamStorageMaintenance.Cache.textures.rawValue)
        let cache = try write(textureRoot, "preview.bin", size: 30)
        let poses = try write(caches.appendingPathComponent(BeamStorageMaintenance.Cache.trajectories.rawValue),
                              "poses.json", size: 70)
        let unrelatedCache = try write(caches.appendingPathComponent("NotBeam"), "unmanaged.bin", size: 10)
        let userFile = try write(temporary, "shared-file", size: 42, modified: old)
        try manager.createSymbolicLink(at: textureRoot.appendingPathComponent("link"), withDestinationURL: scan)

        let oldExport = temporary.appendingPathComponent("BeamExport-" + UUID().uuidString, isDirectory: true)
        let oldData = try write(oldExport, "export.ply", size: 60, modified: old)
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: oldExport.path)
        let recentExport = temporary.appendingPathComponent("BeamExport-" + UUID().uuidString, isDirectory: true)
        let recentData = try write(recentExport, "export.ply", size: 40, modified: recent)
        try manager.setAttributes([.modificationDate: old], ofItemAtPath: recentExport.path)
        let sqlite = "BeamLiveMap-" + UUID().uuidString + ".sqlite"
        let database = try write(temporary, sqlite, size: 22, modified: old)
        let journal = try write(temporary, sqlite + "-wal", size: 23, modified: recent)

        let maintenance = BeamStorageMaintenance(archiveRoot: archives, caches: caches, temporary: temporary)
        let usage = await maintenance.usage(now: now)
        precondition(usage.scans == 186 && usage.models == 200 && usage.cleanable == 160)
        let result = await maintenance.clearCaches(now: now)
        precondition(!result.hadErrors && result.removedBytes == 160 && result.usage.cleanable == 0)
        precondition(result.usage.scans == usage.scans && result.usage.models == usage.models)
        precondition(!manager.fileExists(atPath: cache.path) && !manager.fileExists(atPath: oldData.path))
        precondition(!manager.fileExists(atPath: poses.path))
        for file in [raw, index, folder, notes, resume, model, unrelatedCache, userFile, recentData, database, journal] {
            precondition(manager.fileExists(atPath: file.path), file.path)
        }
        let repeated = await maintenance.clearCaches(now: now)
        precondition(repeated.removedBytes == 0 && !repeated.hadErrors)
        print("Storage: sizes, selective cleanup, old export removal, recent journals and protected archive data passed.")
    }
}
