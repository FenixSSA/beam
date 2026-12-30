// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CryptoKit
import Foundation

/// One editor per viewer. A missing document is the only state that allows
/// creation. A protected document can coexist with an independent local draft.
final class BeamMeasurementStore {
    static let marker = "BeamMeasurements/v4"
    private static let diameterMarker = "BeamMeasurements/v5"

    private static func supports(version: Int?, marker: String?) -> Bool {
        switch version ?? 1 {
        case 1...3: return marker == nil
        case 4: return marker == Self.marker
        case 5: return marker == diameterMarker
        default: return false
        }
    }

    struct Support: Codable, Hashable {
        let pass: Int
        let block: Int
        let frame: Int
        let timestamp: TimeInterval
        let pixel: SIMD2<Int>
    }

    struct PointOrigin: Codable, Equatable {
        enum Mode: String, Codable { case unknown, cloud, model, depth, translated }
        var id = UUID()
        var position: SIMD3<Float>
        var mode: Mode = .unknown
        var trajectoryID: String?
        var support: Support?

        var isValid: Bool {
            if mode == .unknown { return support == nil && trajectoryID == nil }
            guard let trajectoryID, !trajectoryID.isEmpty else { return false }
            guard mode == .depth else { return support == nil }
            guard let support else { return false }
            return support.pass >= 0 && support.block >= support.pass && support.frame >= 0
                && support.timestamp.isFinite && support.pixel.x >= 0 && support.pixel.y >= 0
        }

        func replacing(_ old: Self?) -> Self {
            var result = self
            if let old { result.id = old.id }
            return result
        }
    }

    struct Measurement: Codable {
        // Origins live in a single ordered table on disk and travel with the item during undo.
        private enum CodingKeys: String, CodingKey { case start, end }
        var origins: [PointOrigin] = []
        var start: SIMD3<Float>
        var end: SIMD3<Float>
    }

    struct SavedMeasurements: Codable {
        var version: Int?
        let geometry: BeamPipeGeometryKey
        let lines: [Measurement]
        let areas: [[SIMD3<Float>]]?
        var sections: [BeamPipeFitter.Section]?

        var marker: String?
        var origins: [PointOrigin]?

        var anchors: [SIMD3<Float>] {
            lines.flatMap { [$0.start, $0.end] } + (areas ?? []).flatMap { $0 } + (sections ?? []).map { $0.center }
        }

        func hasMissingSupport(in passes: Set<Int>) -> Bool {
            (origins ?? []).contains { $0.support.map { !passes.contains($0.pass) } ?? false }
        }

        private var hasDiameterInfo: Bool { sections?.contains { $0.diameterInfo != nil } == true }

        /// Called when creating an edited document, never as a repair during read.
        mutating func updateDiameterVersion() {
            guard (version == 4 || version == 5), BeamMeasurementStore.supports(version: version, marker: marker) else { return }
            for i in sections?.indices ?? 0..<0 where sections?[i].diameterInfo?.isEmpty == true {
                sections?[i].diameterInfo = nil
            }
            version = hasDiameterInfo ? 5 : 4
            marker = version == 5 ? BeamMeasurementStore.diameterMarker : BeamMeasurementStore.marker
        }

        private var validOrigins: Bool {
            guard BeamMeasurementStore.supports(version: version, marker: marker),
                  (version == 5) == hasDiameterInfo else { return false }
            if (1...3).contains(version ?? 1) { return origins == nil }
            guard let origins else { return false }
            let points = anchors
            return origins.count == points.count && Set(origins.map { $0.id }).count == points.count
                && zip(origins, points).allSatisfy { $0.isValid && $0.position == $1 }
        }

        var isValid: Bool {
            validOrigins
                && lines.allSatisfy { line in
                    (0..<3).allSatisfy { line.start[$0].isFinite && line.end[$0].isFinite }
                }
                && (areas ?? []).allSatisfy { BeamSurfaceArea.measure($0) != nil }
                && (sections ?? []).allSatisfy(\.isValid)
        }
    }

    enum Issue: Error, LocalizedError {
        case incompatible, mismatch, damaged, unreadable, conflict, writeFailed, tooLarge

        var message: String {
            switch self {
            case .incompatible: return "Unsupported measurement format"
            case .mismatch: return "Measurements belong to another scan"
            case .damaged: return "Damaged measurements"
            case .unreadable: return "Cannot read measurements"
            case .conflict: return "Measurements changed since opening"
            case .writeFailed: return "Cannot save measurements"
            case .tooLarge: return "Measurement file exceeds the 4 MB import limit"
            }
        }
        var errorDescription: String? { NSLocalizedString(message, tableName: "ScanLibrary", comment: "") }
    }

    enum Revision: Codable, Equatable {
        case missing
        case bytes(Data)

        init(_ data: Data) { self = .bytes(Data(SHA256.hash(data: data))) }
    }

    enum LoadState {
        case missing
        case valid(SavedMeasurements, Revision)
        case protected(Issue)
    }

    private struct Header: Decodable { let version: Int?; let marker: String? }
    private struct Draft: Codable {
        let version: Int
        let base: Revision?
        let document: SavedMeasurements
    }

    private static let mutex = NSLock()
    private let file: URL
    private let geometry: BeamPipeGeometryKey
    private let draftFile: URL?
    private var base: Revision?
    private var draftRevision: Revision?
    private(set) var document: SavedMeasurements?
    private(set) var issue: Issue?
    private(set) var hasPendingChanges = false
    private(set) var hasDraft = false

    init(scan: URL, geometry: BeamPipeGeometryKey, draftsDirectory: URL? = nil) {
        self.geometry = geometry
        file = scan.appendingPathComponent("measurements.json")
        let manager = FileManager.default
        let folder = draftsDirectory ?? manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("BeamMeasurementDrafts", isDirectory: true)
        // The package identity survives a rename. Imported copies with the same
        // geometry must never pick up another package's pending edits.
        let attributes = try? manager.attributesOfItem(atPath: scan.path)
        let identity = (attributes?[.systemFileNumber] as? NSNumber)?.stringValue ?? scan.lastPathComponent
        let key = SHA256.hash(data: Data("\(identity)/\(geometry.variant.rawValue)/\(geometry.fingerprint)".utf8))
        draftFile = folder?.appendingPathComponent(key.map { String(format: "%02x", $0) }.joined() + ".json")
        switch Self.load(at: file, geometry: geometry) {
        case .missing: base = .missing
        case .valid(let saved, let revision): document = saved; base = revision
        case .protected(let problem): issue = problem
        }
        guard let draftFile else { return }
        do {
            guard let data = try Self.read(draftFile) else { draftRevision = .missing; return }
            let draft = try JSONDecoder().decode(Draft.self, from: data)
            guard draft.version == 1, draft.document.geometry == geometry, draft.document.isValid else {
                throw Issue.damaged
            }
            draftRevision = Revision(data)
            if draft.base != base { issue = .conflict }
            document = draft.document
            base = draft.base
            hasPendingChanges = true
            hasDraft = true
            if issue == nil { issue = .writeFailed }
        } catch {
            // Keep unrecognized draft bytes intact as well.
            issue = .unreadable
            base = nil
        }
    }

    private static func info(_ file: URL) throws -> Int? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber else { throw Issue.unreadable }
            return size.intValue
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch { throw Issue.unreadable }
    }

    private static func read(_ file: URL) throws -> Data? {
        guard try info(file) != nil else { return nil }
        return try Data(contentsOf: file)
    }

    static func load(at file: URL, geometry: BeamPipeGeometryKey) -> LoadState {
        let bytes: Data
        do {
            guard let data = try read(file) else { return .missing }
            bytes = data
        } catch { return .protected(.unreadable) }
        do {
            let decoder = JSONDecoder()
            let header = try decoder.decode(Header.self, from: bytes)
            guard supports(version: header.version, marker: header.marker) else { return .protected(.incompatible) }
            let document = try decoder.decode(SavedMeasurements.self, from: bytes)
            guard document.geometry == geometry else { return .protected(.mismatch) }
            guard document.isValid else { return .protected(.damaged) }
            return .valid(document, Revision(bytes))
        } catch { return .protected(.damaged) }
    }

    static func save(_ document: SavedMeasurements, at file: URL, expecting revision: Revision) throws -> Revision {
        guard document.isValid else { throw Issue.damaged }
        let data = try JSONEncoder().encode(document)
        mutex.lock()
        defer { mutex.unlock() }
        switch load(at: file, geometry: document.geometry) {
        case .missing where revision == .missing: break
        case .valid(_, let actual) where actual == revision: break
        default: throw Issue.conflict
        }
        try data.write(to: file, options: .atomic)
        guard try read(file) == data else { throw Issue.writeFailed }
        return Revision(data)
    }

    func persist(_ values: SavedMeasurements) {
        precondition(values.geometry == geometry)
        document = values
        hasPendingChanges = true
        hasDraft = false
        retry()
    }

    func retry() {
        guard hasPendingChanges, let document else { return }
        if let base {
            do {
                self.base = try Self.save(document, at: file, expecting: base)
                issue = nil
                hasPendingChanges = false
                hasDraft = false
                clearMatchingDraft()
                return
            } catch { issue = error as? Issue ?? .writeFailed }
        }
        guard !hasDraft, let draftFile, let draftRevision, document.isValid else { return }
        do {
            let data = try JSONEncoder().encode(Draft(version: 1, base: base, document: document))
            Self.mutex.lock()
            defer { Self.mutex.unlock() }
            try FileManager.default.createDirectory(at: draftFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard try Self.read(draftFile).map(Revision.init) ?? .missing == draftRevision else { return }
            try data.write(to: draftFile, options: .atomic)
            self.draftRevision = Revision(data)
            hasDraft = true
        } catch { hasDraft = false }
    }

    private func clearMatchingDraft() {
        guard let draftFile, let draftRevision, draftRevision != .missing else { return }
        Self.mutex.lock()
        defer { Self.mutex.unlock() }
        guard let data = try? Self.read(draftFile), Revision(data) == draftRevision else { return }
        do {
            try FileManager.default.removeItem(at: draftFile)
            self.draftRevision = .missing
        } catch { issue = .writeFailed }
    }

    static func copyIfPresent(from source: URL, to destination: URL, isCancelled: () -> Bool) throws {
        guard !isCancelled() else { throw CancellationError() }
        guard let size = try info(source) else { return }
        guard size <= 4 * 1024 * 1024 else { throw Issue.tooLarge }
        let bytes = try Data(contentsOf: source)
        guard bytes.count == size else { throw Issue.conflict }
        guard !isCancelled() else { throw CancellationError() }
        try bytes.write(to: destination, options: .atomic)
    }
}
