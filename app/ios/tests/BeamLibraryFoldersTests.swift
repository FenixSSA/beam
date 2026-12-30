// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamLibraryFoldersTests {
    static func main() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let store = BeamLibraryFolders(directory: root)
        let initial = try store.load()
        precondition(initial.isEmpty)

        let folder = try store.create("  Plant room  ")
        precondition(folder.name == "Plant room")
        do {
            _ = try store.create("plant ROOM")
            preconditionFailure("Folder names must be unique")
        } catch {}

        let scans = ["A", "B", "C"].map { root.appendingPathComponent($0 + ".beamscan", isDirectory: true) }
        let payload = Data("RGB-D frame".utf8)
        try store.validateDestination(folder.id)
        for scan in scans {
            try manager.createDirectory(at: scan, withIntermediateDirectories: false)
            try payload.write(to: scan.appendingPathComponent("block-0.rgbd"))
            try store.move(scan, to: folder.id)
        }
        let reopened = BeamLibraryFolders(directory: root)
        let restored = try reopened.load()
        precondition(restored == [folder])
        precondition(scans.allSatisfy { reopened.folderID(for: $0) == folder.id })

        let renamed = root.appendingPathComponent("D.beamscan", isDirectory: true)
        try manager.moveItem(at: scans[0], to: renamed)
        precondition(reopened.folderID(for: renamed) == folder.id)
        let renamedFolder = try reopened.rename(folder.id, to: "Technical room")
        precondition(renamedFolder.id == folder.id && renamedFolder.name == "Technical room")

        try reopened.move(scans[1], to: nil)
        precondition(reopened.folderID(for: scans[1]) == nil)
        try reopened.remove(folder.id)
        let remaining = try reopened.load()
        precondition(remaining.isEmpty)
        do {
            try reopened.validateDestination(folder.id)
            preconditionFailure("Do not move scans to a removed folder")
        } catch {}
        for scan in [renamed, scans[1], scans[2]] {
            let data = try Data(contentsOf: scan.appendingPathComponent("block-0.rgbd"))
            precondition(data == payload, "Organizing folders must preserve the archive")
        }
        print("Folders: create, duplicate names, group three scans, rename, unfile, and preserve archived frames passed.")
    }
}
