// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

actor BeamStorageMaintenance {
    struct CaptureReserve {
        enum State { case unknown, normal, warning, stop }
        let requiredBytes: Int64

        init(frameBytes: Int64, indexBytes: Int64, photoBytes: Int64) {
            // At most three frames in the writer and a two-frame block.
            // Include growth of the next manifest and temporary metadata.
            requiredBytes = 5 * frameBytes + indexBytes + photoBytes + 1024 * 1024
        }

        func state(available: Int64?) -> State {
            guard let available else { return .unknown }
            if available < requiredBytes { return .stop }
            return available < 2 * requiredBytes ? .warning : .normal
        }
    }

    enum Cache: String, CaseIterable {
        case thumbnails = "BeamScanPreviews-v1"
        case overviews = "BeamScanOverviews"
        case textures = "BeamRefinedTextures"
        case trajectories = "BeamScanTrajectories"
        case coverage = "BeamCaptureCoverage"
    }

    struct Usage: Sendable {
        var scans: Int64 = 0
        var models: Int64 = 0
        var cleanable: Int64 = 0
    }

    struct Cleanup: Sendable {
        let usage: Usage
        let removedBytes: Int64
        let hadErrors: Bool
    }

    private struct FileInfo {
        let url: URL
        var bytes: Int64 = 0
        var latestChange: Date = .distantPast
        var isComplete = true
    }

    private static let keys: Set<URLResourceKey> = [
        .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey
    ]
    private let archiveRoot: URL
    private let caches: URL?
    private let temporary: URL
    private let manager = FileManager.default

    init(archiveRoot: URL, caches: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
         temporary: URL = FileManager.default.temporaryDirectory) {
        self.archiveRoot = archiveRoot
        self.caches = caches
        self.temporary = temporary
    }

    func usage(now: Date = .now) -> Usage {
        var result = Usage()
        for archive in contents(of: archiveRoot) where archive.pathExtension.lowercased() == "beamscan" {
            guard let values = try? archive.resourceValues(forKeys: Self.keys),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            for component in contents(of: archive) {
                let bytes = inspect(component)?.bytes ?? 0
                if component.lastPathComponent == ".models" { result.models += bytes }
                else { result.scans += bytes }
            }
        }
        result.cleanable = cleanableFiles(now: now).reduce(0) { $0 + $1.bytes }
        return result
    }

    func clearCaches(now: Date = .now) -> Cleanup {
        var removed: Int64 = 0
        var hadErrors = false
        for file in cleanableFiles(now: now) {
            do {
                try manager.removeItem(at: file.url)
                removed += file.bytes
            } catch CocoaError.fileNoSuchFile {
                // The system may purge files while the operation is running.
            } catch CocoaError.fileReadNoSuchFile {
            } catch {
                hadErrors = true
            }
        }
        return Cleanup(usage: usage(now: now), removedBytes: removed, hadErrors: hadErrors)
    }

    private func cleanableFiles(now: Date) -> [FileInfo] {
        let cacheFiles = caches.map { root in
            Cache.allCases.compactMap { inspect(root.appendingPathComponent($0.rawValue, isDirectory: true)) }
        } ?? []
        let scratch = contents(of: temporary).compactMap { url -> (String, FileInfo)? in
            guard let group = Self.scratchGroup(url.lastPathComponent), let file = inspect(url) else { return nil }
            return (group, file)
        }
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        let oldScratchFiles = Dictionary(grouping: scratch, by: { $0.0 }).values.flatMap { group -> [FileInfo] in
            let files = group.map { $0.1 }
            // Keep recent operations and their SQLite journals together.
            return files.allSatisfy { $0.isComplete && $0.latestChange < cutoff } ? files : []
        }
        return cacheFiles + oldScratchFiles
    }

    private static func scratchGroup(_ name: String) -> String? {
        for prefix in ["BeamExport-", "BeamModel-", "BeamLiveMap-"] where name.hasPrefix(prefix) {
            let tail = name.dropFirst(prefix.count)
            let id = tail.prefix(36)
            guard UUID(uuidString: String(id)) != nil else { return nil }
            let extensionPart = tail.dropFirst(id.count)
            if prefix == "BeamLiveMap-" {
                guard [".sqlite", ".sqlite-wal", ".sqlite-shm", ".sqlite-journal"].contains(String(extensionPart)) else { return nil }
            } else if !extensionPart.isEmpty {
                return nil
            }
            return prefix + id
        }
        return nil
    }

    private func contents(of directory: URL) -> [URL] {
        (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(Self.keys))) ?? []
    }

    private func inspect(_ url: URL) -> FileInfo? {
        guard let root = try? url.resourceValues(forKeys: Self.keys),
              root.isSymbolicLink != true, root.isDirectory == true || root.isRegularFile == true else { return nil }

        var result = FileInfo(url: url)
        func record(_ values: URLResourceValues) {
            if values.isRegularFile == true { result.bytes += Int64(values.fileSize ?? 0) }
            if let date = values.contentModificationDate { result.latestChange = max(result.latestChange, date) }
            else { result.isComplete = false }
        }
        record(root)
        guard root.isDirectory == true else { return result }
        var couldReadAll = true
        guard let files = manager.enumerator(at: url, includingPropertiesForKeys: Array(Self.keys), options: [],
                                             errorHandler: { _, _ in couldReadAll = false; return true }) else { return nil }
        for case let child as URL in files {
            guard let values = try? child.resourceValues(forKeys: Self.keys) else {
                couldReadAll = false
                continue
            }
            if values.isSymbolicLink == true {
                files.skipDescendants()
                continue
            }
            record(values)
        }
        result.isComplete = result.isComplete && couldReadAll
        return result
    }
}
