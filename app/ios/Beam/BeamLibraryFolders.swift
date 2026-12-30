// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

struct BeamLibraryFolders {
    struct Folder: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        var name: String
    }

    private struct Catalog: Codable {
        let version: Int
        let folders: [Folder]
    }

    let directory: URL
    private let manager = FileManager.default

    private var catalogURL: URL { directory.appendingPathComponent(".beam-folders.json") }

    func load() throws -> [Folder] {
        guard manager.fileExists(atPath: catalogURL.path) else { return [] }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: catalogURL))
        guard catalog.version == 1, Set(catalog.folders.map(\.id)).count == catalog.folders.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return catalog.folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func create(_ value: String) throws -> Folder {
        let folders = try load()
        let folder = Folder(id: UUID(), name: try validatedName(value, folders: folders))
        try save(folders + [folder])
        return folder
    }

    func rename(_ id: UUID, to value: String) throws -> Folder {
        var folders = try load()
        guard let index = folders.firstIndex(where: { $0.id == id }) else { throw FolderError.missingFolder }
        let name = try validatedName(value, folders: folders.filter { $0.id != id })
        folders[index].name = name
        try save(folders)
        return folders[index]
    }

    func remove(_ id: UUID) throws {
        // An unlisted folder ID is displayed at the root. Scan packages stay in place.
        try save(load().filter { $0.id != id })
    }

    func folderID(for scan: URL) -> UUID? {
        guard let data = try? Data(contentsOf: membershipURL(for: scan)) else { return nil }
        return UUID(uuidString: String(decoding: data, as: UTF8.self))
    }

    func validateDestination(_ folder: UUID?) throws {
        if let folder, try !load().contains(where: { $0.id == folder }) { throw FolderError.missingFolder }
    }

    func move(_ scan: URL, to folder: UUID?) throws {
        guard scan.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              scan.pathExtension.lowercased() == "beamscan" else { throw CocoaError(.fileNoSuchFile) }
        let values = try scan.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileNoSuchFile) }
        let url = membershipURL(for: scan)
        if folderID(for: scan) == folder { return }
        if let folder {
            try Data(folder.uuidString.utf8).write(to: url, options: .atomic)
        } else if manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        // Reorganizing a scan should not change its position in the library's date order.
        if let date = values.contentModificationDate {
            try? manager.setAttributes([.modificationDate: date], ofItemAtPath: scan.path)
        }
    }

    private func membershipURL(for scan: URL) -> URL {
        scan.appendingPathComponent(".beam-library-folder")
    }

    private func save(_ folders: [Folder]) throws {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(Catalog(version: 1, folders: folders)).write(to: catalogURL, options: .atomic)
    }

    private func validatedName(_ value: String, folders: [Folder]) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else {
            throw FolderError.invalidName
        }
        guard !folders.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw FolderError.duplicateName
        }
        return name
    }

    private enum FolderError: LocalizedError {
        case invalidName, duplicateName, missingFolder

        var errorDescription: String? {
            let key: String
            switch self {
            case .invalidName: key = "Choose a name without a leading dot or a slash."
            case .duplicateName: key = "A folder with this name already exists."
            case .missingFolder: key = "This folder no longer exists."
            }
            return NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
        }
    }
}
