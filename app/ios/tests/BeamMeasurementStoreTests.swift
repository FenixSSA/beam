// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import Foundation

@main
enum BeamMeasurementStoreTests {
    typealias Store = BeamMeasurementStore
    static let key = BeamPipeGeometryKey(variant: .originalScan, fingerprint: String(repeating: "a", count: 64))
    static let other = BeamPipeGeometryKey(variant: .originalScan, fingerprint: String(repeating: "b", count: 64))
    static let line = Store.Measurement(start: [-0.5, 0, -2], end: [0.5, 0, -2])
    static let triangle: [SIMD3<Float>] = [[0,0,0], [1,0,0], [0,1,0]]
    static let section = BeamPipeFitter.Section(center: [1,2,3], axis: [0,1,0], radius: 0.055)

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try verifyReadStates(root)
        try verifyWriteConflict(root)
        try verifyDeniedReplace(root)
        try verifyDrafts(root)
        try verifyImport(root)
        try verifyOriginRoundTrip(root)
        try verifyDiameterSemantics(root)
        print("Measurement compatibility, guarded writes, recovery and import passed")
    }

    static func sample(_ version: Int? = 3, geometry: BeamPipeGeometryKey = key) -> Store.SavedMeasurements {
        .init(version: version, geometry: geometry, lines: [line], areas: [triangle], sections: [section])
    }

    static func verifyOriginRoundTrip(_ root: URL) throws {
        let file = root.appendingPathComponent("origin-test")
        let ref = Store.Support(pass: 2, block: 4, frame: 0, timestamp: 37, pixel: [5, 9])
        var document = sample(4)
        document.marker = Store.marker
        var origins = document.anchors.map { Store.PointOrigin(position: $0) }
        origins[0] = .init(position: line.start, mode: .depth, trajectoryID: "original", support: ref)
        document.origins = origins
        let revision = try Store.save(document, at: file, expecting: .missing)
        guard case .valid(let reopened, _) = Store.load(at: file, geometry: key) else { fatalError("v4 lost") }
        precondition(reopened.origins == origins && reopened.lines.first?.start == line.start)
        precondition(reopened.hasMissingSupport(in: [0, 1]) && !reopened.hasMissingSupport(in: [2]))
        let original = try Data(contentsOf: file)
        for bad in [Array(origins.dropFirst()), Array(origins.reversed()), [origins[0]] + Array(origins.dropLast())] {
            document.origins = bad
            do { _ = try Store.save(document, at: file, expecting: revision); fatalError("Detached origin accepted") }
            catch Store.Issue.damaged {}
        }
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == original)
        for unsupported in [sample(4), sample(5), sample(6)] {
            try JSONEncoder().encode(unsupported).write(to: file)
            guard case .protected(.incompatible) = Store.load(at: file, geometry: key) else { fatalError("Unsupported") }
        }
    }

    static func verifyDiameterSemantics(_ root: URL) throws {
        let file = root.appendingPathComponent("diameters")
        let insulated = BeamPipeDiameterInfo(surface: .insulation, metalOutsideDiameterMeters: 0.089,
                                             nominalDiameterMeters: 0.080)
        let values: [BeamPipeDiameterInfo?] = [
            insulated, .init(surface: .metal), .init(surface: .unknown), nil,
            .init(metalOutsideDiameterMeters: 0.088), .init(nominalDiameterMeters: 0.100)
        ]
        func document(_ values: [BeamPipeDiameterInfo?]) -> Store.SavedMeasurements {
            let sections = values.map { info -> BeamPipeFitter.Section in
                var ring = section
                ring.diameterInfo = info
                return ring
            }
            var doc = Store.SavedMeasurements(version: 4, geometry: key, lines: [line], areas: [triangle],
                                              sections: sections, marker: Store.marker)
            doc.origins = doc.anchors.map { Store.PointOrigin(position: $0) }
            return doc
        }
        var doc = document(values)
        precondition(!doc.isValid, "v4 must not carry v5 fields")
        doc.updateDiameterVersion()
        precondition(doc.version == 5 && doc.marker == "BeamMeasurements/v5")
        let revision = try Store.save(doc, at: file, expecting: .missing)
        guard case .valid(let reopened, _) = Store.load(at: file, geometry: key) else { fatalError("v5 lost") }
        precondition(reopened.origins == doc.origins)
        precondition(reopened.sections?.map(\.diameterInfo) == values)
        precondition(reopened.sections?.allSatisfy { $0.diameter == 0.110 } == true)
        for invalid in [BeamPipeDiameterInfo(metalOutsideDiameterMeters: -0.001),
                        .init(nominalDiameterMeters: 0), .init(nominalDiameterMeters: .infinity)] {
            var bad = document([invalid])
            bad.updateDiameterVersion()
            do { _ = try Store.save(bad, at: file, expecting: revision); fatalError("Invalid diameter accepted") }
            catch Store.Issue.damaged {}
        }
        var cleared = document([nil])
        cleared.updateDiameterVersion()
        precondition(cleared.version == 4 && cleared.marker == Store.marker && cleared.isValid)
        var blank = document([BeamPipeDiameterInfo()])
        blank.updateDiameterVersion()
        precondition(blank.version == 4 && blank.sections?.first?.diameterInfo == nil && blank.isValid)
        _ = try Store.save(cleared, at: file, expecting: revision)
        let original = try JSONEncoder().encode(doc)
        for (number, marker) in [(5, nil), (5, Store.marker), (6, "BeamMeasurements/v5"), (6, "BeamMeasurements/v6")] {
            var changed = try JSONSerialization.jsonObject(with: original) as! [String: Any]
            changed["version"] = number
            changed["marker"] = marker
            let unknown = try JSONSerialization.data(withJSONObject: changed)
            try unknown.write(to: file)
            guard case .protected(.incompatible) = Store.load(at: file, geometry: key) else { fatalError("Future schema") }
            do { _ = try Store.save(cleared, at: file, expecting: .init(unknown)); fatalError("Overwrote future schema") }
            catch Store.Issue.conflict {}
            let preserved = try Data(contentsOf: file)
            precondition(preserved == unknown)
        }
    }

    static func verifyReadStates(_ root: URL) throws {
        let file = root.appendingPathComponent("notes")
        func read() -> Store.LoadState { Store.load(at: file, geometry: key) }
        guard case .missing = read() else { fatalError("Missing file must be writable") }
        for version in [nil, 1, 2, 3] as [Int?] {
            try JSONEncoder().encode(sample(version)).write(to: file)
            guard case .valid(let doc, _) = read() else { fatalError("Lost supported version") }
            precondition(doc.lines.first?.end == [0.5,0,-2] && doc.areas == [triangle] && doc.sections?.first?.center == [1,2,3])
        }
        try JSONEncoder().encode(sample(geometry: other)).write(to: file)
        guard case .protected(.mismatch) = read() else { fatalError("Wrong geometry was accepted") }
        for data in [Data(), Data("{".utf8), Data(#"{"version":null}"#.utf8)] {
            try data.write(to: file)
            guard case .protected(.damaged) = read() else { fatalError("Broken document was accepted") }
        }
        try Data(#"{"version":4,"auditMarker":true}"#.utf8).write(to: file)
        guard case .protected(.incompatible) = read() else { fatalError("Unrecognized schema was decoded") }
        for bad in [
            Store.SavedMeasurements(version: 3, geometry: key, lines: [line], areas: [triangle, []], sections: [section]),
            .init(version: 3, geometry: key, lines: [line], areas: [triangle], sections: [section, .init(center: .zero, axis: .zero, radius: 0.055)])
        ] {
            try JSONEncoder().encode(bad).write(to: file)
            guard case .protected(.damaged) = read() else { fatalError("Partial document should be protected") }
        }
        guard case .protected(.unreadable) = Store.load(at: root, geometry: key) else { fatalError("Directory treated as empty") }
    }

    static func verifyWriteConflict(_ root: URL) throws {
        let file = root.appendingPathComponent("conflict")
        let rev = try Store.save(sample(), at: file, expecting: .missing)
        let before = try Data(contentsOf: file)
        let unknown = Data(#"{"version":4,"auditMarker":true,"lines":[{"start":[-0.5,0,-2],"end":[0.5,0,-2]}]}"#.utf8)
        try unknown.write(to: file, options: .atomic)
        for revision in [rev, .missing] {
            do {
                _ = try Store.save(sample(), at: file, expecting: revision)
                fatalError("Replaced future version")
            } catch Store.Issue.conflict {}
            let bytes = try Data(contentsOf: file)
            precondition(bytes == unknown)
        }
        try before.write(to: file)
        let changed = Store.SavedMeasurements(version: 2, geometry: key, lines: [], areas: [], sections: nil)
        _ = try Store.save(changed, at: file, expecting: rev)
        do {
            _ = try Store.save(sample(), at: file, expecting: rev)
            fatalError("Stale editor overwrote a newer save")
        } catch Store.Issue.conflict {}
        guard case .valid(let document, _) = Store.load(at: file, geometry: key) else { fatalError() }
        precondition(document.lines.isEmpty)
    }

    static func verifyDeniedReplace(_ root: URL) throws {
        let files = FileManager.default
        let scan = root.appendingPathComponent("read-only.beamscan")
        let drafts = root.appendingPathComponent("read-only-drafts")
        let file = scan.appendingPathComponent("measurements.json")
        try files.createDirectory(at: scan, withIntermediateDirectories: false)
        _ = try Store.save(sample(), at: file, expecting: .missing)
        let old = try Data(contentsOf: file)
        let editor = Store(scan: scan, geometry: key, draftsDirectory: drafts)
        // Deny creation of the atomic writer's temporary sibling. Keep the original readable.
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: scan.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scan.path) }
        editor.persist(.init(version: 3, geometry: key, lines: [], areas: [triangle], sections: [section]))
        let untouched = try Data(contentsOf: file)
        precondition(editor.issue == .writeFailed && editor.hasDraft && untouched == old)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scan.path)
        let next = Store(scan: scan, geometry: key, draftsDirectory: drafts)
        precondition(next.hasPendingChanges && next.document?.lines.isEmpty == true)
        next.retry()
        next.retry()
        let saved = Store(scan: scan, geometry: key, draftsDirectory: drafts)
        precondition(!saved.hasPendingChanges && !saved.hasDraft && saved.issue == nil)
        precondition(saved.document?.lines.isEmpty == true && saved.document?.areas == [triangle])
        precondition(saved.document?.sections?.first?.radius == section.radius)
    }

    static func verifyDrafts(_ root: URL) throws {
        let scan = root.appendingPathComponent("test.beamscan")
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: true)
        let file = scan.appendingPathComponent("measurements.json")
        let drafts = root.appendingPathComponent("drafts")
        func open() -> Store { Store(scan: scan, geometry: key, draftsDirectory: drafts) }
        let normal = open()
        precondition(normal.issue == nil && normal.document == nil)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        normal.persist(sample())
        precondition(normal.hasPendingChanges && normal.hasDraft)
        try FileManager.default.removeItem(at: file)
        let restored = open()
        precondition(restored.hasDraft && restored.hasPendingChanges && restored.document?.areas == [triangle])
        restored.retry()
        precondition(!restored.hasPendingChanges && !restored.hasDraft && restored.issue == nil)
        let clean = open()
        precondition(clean.document?.lines.count == 1 && !clean.hasPendingChanges)
        let alien = try JSONEncoder().encode(sample(4))
        try alien.write(to: file)
        let blocked = open()
        precondition(blocked.issue == .incompatible && blocked.document == nil)
        blocked.persist(.init(version: 2, geometry: key, lines: [], areas: [triangle], sections: nil))
        let after = open()
        after.retry()
        let preserved = try Data(contentsOf: file)
        precondition(preserved == alien && after.hasDraft && after.document?.lines.isEmpty == true)
        let denied = Store(scan: scan, geometry: key, draftsDirectory: file)
        denied.persist(sample())
        precondition(denied.hasPendingChanges && !denied.hasDraft)
    }

    static func verifyImport(_ root: URL) throws {
        let source = root.appendingPathComponent("original")
        let target = root.appendingPathComponent("import")
        try Store.copyIfPresent(from: source, to: target, isCancelled: { false })
        precondition(!FileManager.default.fileExists(atPath: target.path))
        let exact = Data(repeating: 65, count: 4 * 1024 * 1024)
        try exact.write(to: source)
        try Store.copyIfPresent(from: source, to: target, isCancelled: { false })
        let copied = try Data(contentsOf: target)
        precondition(copied == exact)
        try FileManager.default.removeItem(at: target)
        let future = try JSONEncoder().encode(sample(6))
        try future.write(to: source)
        try Store.copyIfPresent(from: source, to: target, isCancelled: { false })
        let roundTrip = try Data(contentsOf: target)
        precondition(roundTrip == future)
        guard case .protected(.incompatible) = Store.load(at: target, geometry: key) else { fatalError() }
        try FileManager.default.removeItem(at: target)
        var checks = 0
        do {
            try Store.copyIfPresent(from: source, to: target, isCancelled: { checks += 1; return checks == 2 })
            fatalError("Cancellation ignored")
        } catch is CancellationError {}
        precondition(!FileManager.default.fileExists(atPath: target.path))
        try (exact + Data([66])).write(to: source)
        do {
            try Store.copyIfPresent(from: source, to: target, isCancelled: { false })
            fatalError("Oversize import did not fail")
        } catch Store.Issue.tooLarge {}
        precondition(!FileManager.default.fileExists(atPath: target.path))
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
        do {
            try Store.copyIfPresent(from: source, to: target, isCancelled: { false })
            fatalError("A symlink is not a missing file")
        } catch Store.Issue.unreadable {}
    }
}
