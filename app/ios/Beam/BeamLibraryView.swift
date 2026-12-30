// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Beam contributors

import CoreImage
import ImageIO
import SwiftUI

struct BeamLibraryView: View {
    let files: BeamLibraryFiles
    @State private var scans: [BeamLibraryFiles.Entry]?
    @State private var folders: [BeamLibraryFolders.Folder] = []
    @State private var importRevision = 0
    let close: () -> Void
    let importScan: (@escaping () -> Void) -> Void
    let open: (URL) -> Void
    let share: (URL) -> Void
    var body: some View {
        NavigationView {
            BeamLibraryPage(files: files, scans: $scans, folders: $folders, folderID: nil,
                            close: close, importScan: { importScan { importRevision += 1 } },
                            open: open, share: share)
        }
        .navigationViewStyle(.stack)
        .task(id: importRevision) {
            let contents = await files.loadLibrary()
            guard !Task.isCancelled else { return }
            scans = contents.scans
            folders = contents.folders
        }
    }
}

private struct BeamLibraryPage: View {
    let files: BeamLibraryFiles
    @Binding var scans: [BeamLibraryFiles.Entry]?
    @Binding var folders: [BeamLibraryFolders.Folder]
    let folderID: UUID?
    let close: () -> Void
    let importScan: () -> Void
    let open: (URL) -> Void
    let share: (URL) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<URL> = []
    @State private var deletion: [URL]?
    @State private var sheet: Sheet?
    @State private var folderToRemove: BeamLibraryFolders.Folder?
    @State private var folderError: String?
    @State private var deleting = false
    @State private var deletionError: String?
    @State private var scrollTarget: URL?
    @AccessibilityFocusState private var focus: Focus?

    private enum Focus: Hashable {
        case scan(URL)
        case importButton
    }

    private enum Sheet: Identifiable {
        case renameScan(URL)
        case folderName(BeamLibraryFolders.Folder?)
        case move([URL])

        var id: String {
            switch self {
            case .renameScan: return "scanName"
            case .folderName: return "folderName"
            case .move: return "move"
            }
        }
    }

    private var folder: BeamLibraryFolders.Folder? { folders.first { $0.id == folderID } }
    private var orderedFolders: [BeamLibraryFolders.Folder] {
        folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var visibleScans: [BeamLibraryFiles.Entry] {
        let knownIDs = Set(folders.map(\.id))
        return (scans ?? []).filter { entry in
            let activeFolder = entry.folderID.flatMap { knownIDs.contains($0) ? $0 : nil }
            return activeFolder == folderID
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: editMode.isEditing ? $selection : nil) {
                if scans == nil {
                    BeamProgressCard(state: BeamOperationState(title: scanLibraryText("Scan Library"),
                                                               detail: scanLibraryText("Reading Saved Scans")))
                        .frame(maxWidth: .infinity)
                } else {
                    if folderID == nil && !editMode.isEditing {
                        ForEach(orderedFolders) { folder in folderRow(folder) }
                    }
                    if visibleScans.isEmpty && (folderID != nil || folders.isEmpty) {
                        Text(folderID == nil ? "No saved scans" : "No scans in this folder",
                             tableName: "ScanLibrary")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(visibleScans) { item in scanRow(item).tag(item.id) }
                }
            }
            .onChange(of: scrollTarget) { target in
                guard let target else { return }
                proxy.scrollTo(target)
                focus = .scan(target)
                scrollTarget = nil
            }
        }
        .environment(\.editMode, $editMode)
        .onChange(of: visibleScans.map(\.id)) { selection.formIntersection($0) }
        .navigationTitle(Text(verbatim: editMode.isEditing
            ? String(format: scanLibraryText("Selected scans: %d"), selection.count)
            : folder?.name ?? scanLibraryText("Scan Library")))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(editMode.isEditing)
        .toolbar { libraryToolbar }
        .alert(Text(deletion?.count == 1 ? scanLibraryText("Delete Scan?") : scanLibraryText("Delete Selected Scans?")),
               isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { targets in
            Button(role: .destructive) { delete(targets) } label: { Text("Delete", tableName: "ScanLibrary") }
                .accessibilityIdentifier("beam.library.delete.confirm")
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "ScanLibrary") }
                .accessibilityIdentifier("beam.library.delete.cancel")
        } message: { targets in
            if targets.count == 1, let target = targets.first {
                Text(verbatim: target.lastPathComponent)
            } else {
                Text(verbatim: String(format: scanLibraryText("Selected scans: %d"), targets.count))
            }
        }
        .disabled(deleting)
        .overlay {
            if deleting {
                BeamProgressCard(state: BeamOperationState(title: scanLibraryText("Deleting Scans"),
                                                           detail: scanLibraryText("Removing Selected Scans")))
                    .padding(20)
            }
        }
        .alert(Text("Could Not Delete Scan", tableName: "ScanLibrary"),
               isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: deletionError ?? "")
        }
        .alert(Text("Remove Folder?", tableName: "ScanLibrary"),
               isPresented: Binding(get: { folderToRemove != nil }, set: { if !$0 { folderToRemove = nil } }),
               presenting: folderToRemove) { folder in
            Button(role: .destructive) { removeFolder(folder) } label: {
                Text("Remove Folder", tableName: "ScanLibrary")
            }
            .accessibilityIdentifier("beam.library.folder.remove.confirm")
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "ScanLibrary") }
        } message: { _ in
            Text("Its scans will return to the library.", tableName: "ScanLibrary")
        }
        .alert(Text("Could Not Remove Folder", tableName: "ScanLibrary"),
               isPresented: Binding(get: { folderError != nil }, set: { if !$0 { folderError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: folderError ?? "")
        }
        .sheet(item: $sheet, content: sheetView)
        .interactiveDismissDisabled(deleting)
    }

    @ViewBuilder
    private func sheetView(_ action: Sheet) -> some View {
        switch action {
        case .renameScan(let scan):
            NavigationView {
                BeamLibraryNameForm(title: "Rename", fieldTitle: "Scan name",
                                    initialName: scan.deletingPathExtension().lastPathComponent,
                                    saveTitle: "Save", identifier: "beam.library.rename") { name in
                    let renamed = try await files.rename(scan, to: name)
                    if let index = scans?.firstIndex(where: { $0.url == scan }) { scans?[index].url = renamed }
                    scrollTarget = renamed
                }
            }
            .navigationViewStyle(.stack)
        case .folderName(let folder):
            NavigationView {
                folderForm(folder)
            }
            .navigationViewStyle(.stack)
        case .move(let targets):
            BeamMoveScansView(folders: $folders, origin: folderID, count: targets.count,
                              createFolder: createFolder) { destination in
                return await moveScans(targets, to: destination)
            }
        }
    }

    private func folderForm(_ folder: BeamLibraryFolders.Folder?) -> some View {
        BeamLibraryNameForm(title: folder == nil ? "New Folder" : "Rename Folder",
                            fieldTitle: "Folder name", initialName: folder?.name ?? "",
                            saveTitle: folder == nil ? "Create Folder" : "Save",
                            identifier: "beam.library.folder") { name in
            if let folder {
                let renamed = try await files.renameFolder(folder.id, to: name)
                if let index = folders.firstIndex(where: { $0.id == renamed.id }) { folders[index] = renamed }
            } else {
                _ = try await createFolder(name)
            }
        }
    }

    private func createFolder(_ name: String) async throws -> BeamLibraryFolders.Folder {
        let folder = try await files.createFolder(name)
        folders.append(folder)
        return folder
    }

    private func removeFolder(_ folder: BeamLibraryFolders.Folder) {
        Task { @MainActor in
            do {
                try await files.removeFolder(folder.id)
                folders.removeAll { $0.id == folder.id }
            } catch {
                folderError = error.localizedDescription
            }
        }
    }

    private func moveScans(_ targets: [URL], to destination: UUID?) async -> [String] {
        let result = await files.move(targets, to: destination)
        if var updated = scans {
            for index in updated.indices where result.moved.contains(updated[index].id) {
                updated[index].folderID = destination
            }
            scans = updated
        }
        selection.subtract(result.moved)
        if editMode.isEditing, result.failures.isEmpty { changeSelectionMode(.inactive) }
        return result.failures
    }

    private func folderRow(_ folder: BeamLibraryFolders.Folder) -> some View {
        let count = (scans ?? []).filter { $0.folderID == folder.id }.count
        return NavigationLink {
            AnyView(BeamLibraryPage(files: files, scans: $scans, folders: $folders, folderID: folder.id,
                                    close: close, importScan: importScan, open: open, share: share))
        } label: {
            Label {
                HStack {
                    Text(verbatim: folder.name).foregroundStyle(.primary)
                    Spacer()
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "folder").foregroundStyle(Color.accentColor)
            }
            .frame(minHeight: 44)
        }
        .accessibilityIdentifier("beam.library.folder.\(folder.name)")
        .contextMenu {
            Button { sheet = .folderName(folder) } label: {
                Label { Text("Rename Folder", tableName: "ScanLibrary") } icon: { Image(systemName: "pencil") }
            }
            Button(role: .destructive) { folderToRemove = folder } label: {
                Label { Text("Remove Folder", tableName: "ScanLibrary") } icon: { Image(systemName: "trash") }
            }
        }
    }

    @ToolbarContentBuilder
    private var libraryToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarLeading) {
            if editMode.isEditing {
                Button { changeSelectionMode(.inactive) } label: { Text("Cancel", tableName: "ScanLibrary") }
                    .accessibilityIdentifier("beam.library.selection.cancel")
            } else if folderID == nil {
                Button(action: importScan) {
                    Label {
                        Text("Import Scan", tableName: "ScanLibrary")
                    } icon: { Image(systemName: "square.and.arrow.down") }
                    .labelStyle(.iconOnly)
                }
                    .accessibilityIdentifier("beam.library.import")
                    .accessibilityFocused($focus, equals: .importButton)
                Button { sheet = .folderName(nil) } label: {
                    Label { Text("New Folder", tableName: "ScanLibrary") } icon: { Image(systemName: "folder.badge.plus") }
                        .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("beam.library.folder.new")
            }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if editMode.isEditing {
                let all = Set(visibleScans.map(\.id))
                Button {
                    selection = selection == all ? [] : all
                } label: {
                    Text(verbatim: scanLibraryText(selection == all ? "Deselect All" : "Select All"))
                }
                .accessibilityIdentifier("beam.library.selection.all")
            } else {
                if !visibleScans.isEmpty {
                    Button { changeSelectionMode(.active) } label: { Text("Select", tableName: "ScanLibrary") }
                        .accessibilityIdentifier("beam.library.select")
                }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            if !editMode.isEditing {
                Button(action: close) {
                    Label {
                        Text("Close", tableName: "ScanLibrary")
                    } icon: { Image(systemName: "xmark") }
                    .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("beam.library.close")
            }
        }
        ToolbarItemGroup(placement: .bottomBar) {
            if editMode.isEditing {
                Button { sheet = .move(visibleScans.map(\.id).filter { selection.contains($0) }) } label: {
                    Label { Text("Move", tableName: "ScanLibrary") } icon: { Image(systemName: "folder") }
                }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("beam.library.selection.move")
                Spacer()
                Button(role: .destructive) {
                    deletion = visibleScans.map(\.id).filter { selection.contains($0) }
                } label: {
                    Label { Text("Delete", tableName: "ScanLibrary") } icon: { Image(systemName: "trash") }
                }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("beam.library.selection.delete")
            }
        }
    }

    private func scanLibraryText(_ key: String) -> String {
        NSLocalizedString(key, tableName: "ScanLibrary", comment: "")
    }

    private func changeSelectionMode(_ mode: EditMode) {
        withAnimation(reduceMotion ? nil : .default) {
            editMode = mode
            selection.removeAll()
        }
    }

    private func delete(_ targets: [URL]) {
        guard !deleting, !targets.isEmpty else { return }
        deleting = true
        Task { @MainActor in
            defer { deleting = false }
            let result = await files.remove(targets)
            let first = visibleScans.firstIndex { result.removed.contains($0.id) } ?? 0
            scans = scans?.filter { !result.removed.contains($0.id) }
            let remaining = visibleScans
            selection.subtract(result.removed)
            if editMode.isEditing, result.failures.isEmpty { changeSelectionMode(.inactive) }
            if remaining.isEmpty { focus = .importButton }
            else if !result.removed.isEmpty { scrollTarget = remaining[min(first, remaining.count - 1)].url }
            if !result.failures.isEmpty { deletionError = result.failures.joined(separator: "\n") }
        }
    }

    @ViewBuilder
    private func scanRow(_ entry: BeamLibraryFiles.Entry) -> some View {
        let item = entry.url
        let name = item.deletingPathExtension().lastPathComponent
        let date = Text(entry.captureDate, format: .dateTime.day().month(.abbreviated).year().hour().minute())
        let size = Text(entry.recordedBytes, format: .byteCount(style: .file))

        if editMode.isEditing {
            scanDetails(item, name: name, date: date, size: size)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("beam.library.selection.row.\(name)")
        } else {
            HStack {
                Button { open(item) } label: {
                    scanDetails(item, name: name, date: date, size: size)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityValue(Text("\(date), \(size)"))
                .accessibilityIdentifier("beam.library.scan.\(name)")
                .accessibilityFocused($focus, equals: .scan(item))

                Menu {
                    Button { share(item) } label: {
                        Label {
                            Text("Share", tableName: "ScanLibrary")
                        } icon: { Image(systemName: "square.and.arrow.up") }
                    }
                    Button { sheet = .move([item]) } label: {
                        Label { Text("Move", tableName: "ScanLibrary") } icon: { Image(systemName: "folder") }
                    }
                    Button { sheet = .renameScan(item) } label: {
                        Label {
                            Text("Rename", tableName: "ScanLibrary")
                        } icon: { Image(systemName: "pencil") }
                    }
                    Button(role: .destructive) { deletion = [item] } label: {
                        Label {
                            Text("Delete", tableName: "ScanLibrary")
                        } icon: { Image(systemName: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("beam.library.actions.\(name)")
                .accessibilityLabel(Text(String(format: scanLibraryText("Actions for %@"), name)))
            }
        }
    }

    private func scanDetails(_ item: URL, name: String, date: Text, size: Text) -> some View {
        HStack(spacing: 14) {
            BeamLibraryThumbnail(scan: item)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).foregroundStyle(.primary).lineLimit(2)
                Text("\(date) · \(size)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

private struct BeamLibraryNameForm: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var name: String
    @State private var saving = false
    @State private var errorMessage: String?
    let title: LocalizedStringKey
    let fieldTitle: LocalizedStringKey
    let saveTitle: LocalizedStringKey
    let identifier: String
    let save: (String) async throws -> Void

    init(title: LocalizedStringKey, fieldTitle: LocalizedStringKey, initialName: String,
         saveTitle: LocalizedStringKey, identifier: String, save: @escaping (String) async throws -> Void) {
        _name = State(initialValue: initialName)
        self.title = title
        self.fieldTitle = fieldTitle
        self.saveTitle = saveTitle
        self.identifier = identifier
        self.save = save
    }

    var body: some View {
        Form {
            TextField(text: $name) { Text(fieldTitle, tableName: "ScanLibrary") }
                .focused($editing)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(submit)
                .accessibilityIdentifier(identifier + ".name")
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier(identifier + ".error")
            }
        }
        .navigationTitle(Text(title, tableName: "ScanLibrary"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: { Text("Cancel", tableName: "ScanLibrary") }
                    .accessibilityIdentifier(identifier + ".cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: submit) { Text(saveTitle, tableName: "ScanLibrary") }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier(identifier + ".save")
            }
        }
        .disabled(saving)
        .onAppear { editing = true }
        .onChange(of: name) { _ in errorMessage = nil }
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        guard !saving, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await save(name)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct BeamMoveScansView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var folders: [BeamLibraryFolders.Folder]
    let origin: UUID?
    let count: Int
    let createFolder: (String) async throws -> BeamLibraryFolders.Folder
    let move: (UUID?) async -> [String]
    @State private var selection: Destination?
    @State private var moving = false
    @State private var errors: [String] = []

    private enum Destination: Equatable {
        case library
        case folder(UUID)

        var folderID: UUID? {
            if case .folder(let id) = self { return id }
            return nil
        }
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    if origin != nil {
                        destinationRow(.library, title: text("Unfiled Scans"), icon: "tray",
                                       identifier: "beam.library.destination.unfiled")
                    }
                    ForEach(folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { folder in
                        if folder.id != origin {
                            destinationRow(.folder(folder.id), title: folder.name, icon: "folder",
                                           identifier: "beam.library.destination.\(folder.name)")
                        }
                    }
                }
                Section {
                    NavigationLink {
                        BeamLibraryNameForm(title: "New Folder", fieldTitle: "Folder name", initialName: "",
                                            saveTitle: "Create Folder", identifier: "beam.library.folder") { name in
                            let created = try await createFolder(name)
                            selection = .folder(created.id)
                        }
                    } label: {
                        Label { Text("New Folder", tableName: "ScanLibrary") } icon: { Image(systemName: "folder.badge.plus") }
                    }
                    .accessibilityIdentifier("beam.library.destination.new")
                }
                if !errors.isEmpty {
                    Text(verbatim: errors.joined(separator: "\n")).foregroundStyle(.red)
                }
            }
            .navigationTitle(String(format: text("Selected scans: %d"), count))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Cancel", tableName: "ScanLibrary") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submit) { Text("Move", tableName: "ScanLibrary") }
                        .accessibilityIdentifier("beam.library.move.confirm")
                        .disabled(selection == nil || moving)
                }
            }
            .disabled(moving)
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(moving)
    }

    private func destinationRow(_ destination: Destination, title: String, icon: String, identifier: String) -> some View {
        Button { selection = destination } label: {
            Label {
                HStack {
                    Text(verbatim: title).foregroundStyle(.primary)
                    Spacer()
                    if selection == destination {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                    }
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(Color.accentColor)
            }
        }
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selection == destination ? .isSelected : [])
    }

    private func submit() {
        guard let selection, !moving else { return }
        moving = true
        Task { @MainActor in
            defer { moving = false }
            errors = await move(selection.folderID)
            if errors.isEmpty { dismiss() }
        }
    }

    private func text(_ key: String) -> String { NSLocalizedString(key, tableName: "ScanLibrary", comment: "") }
}

actor BeamLibraryFiles {
    struct Entry: Identifiable {
        var url: URL
        let captureDate: Date
        let recordedBytes: Int64
        var folderID: UUID?

        var id: URL { url }
    }

    let directory: URL

    init(directory: URL) { self.directory = directory }

    private var folderStore: BeamLibraryFolders { BeamLibraryFolders(directory: directory) }

    func loadLibrary() -> (scans: [Entry], folders: [BeamLibraryFolders.Folder]) {
        let folders: [BeamLibraryFolders.Folder]
        do {
            folders = try folderStore.load()
        } catch {
            NSLog("Beam folder catalog: %@", error.localizedDescription)
            folders = []
        }
        return (loadScans(), folders)
    }

    private func loadScans() -> [Entry] {
        let manager = FileManager.default
        let entries = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                         options: .skipsHiddenFiles)) ?? []
        let scans = entries.compactMap { url -> (Entry, Date)? in
            guard url.pathExtension.lowercased() == BeamScanStore.pathExtension else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let reader: BeamScanStore.Reader
            do {
                reader = try BeamScanStore.Reader.recoveringLocalRecording(at: url) {
                    try BeamPipeAnnotationStore(scan: url).prepareForIndexReplacement()
                }
            } catch {
                // An inaccessible tail must not hide frames that were already published.
                NSLog("Beam library recovery: %@", error.localizedDescription)
                guard let snapshot = try? BeamScanStore.Reader(url: url) else { return nil }
                reader = snapshot
            }
            let summary = reader.summary
            guard summary.frameCount > 0 else { return nil }
            return (Entry(url: url, captureDate: reader.captureDate, recordedBytes: reader.originalSummary.byteCount,
                          folderID: folderStore.folderID(for: url)), date)
        }
        return scans.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func rename(_ scan: URL, to value: String) throws -> URL {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else {
            throw LibraryError.invalidName
        }
        let target = directory.appendingPathComponent(name + "." + scan.pathExtension, isDirectory: true)
        if scan.lastPathComponent == target.lastPathComponent { return scan }
        do {
            try FileManager.default.moveItem(at: scan, to: target)
        } catch CocoaError.fileWriteFileExists {
            throw LibraryError.duplicateName
        }
        return target
    }

    func createFolder(_ name: String) throws -> BeamLibraryFolders.Folder {
        try folderStore.create(name)
    }

    func renameFolder(_ id: UUID, to name: String) throws -> BeamLibraryFolders.Folder {
        try folderStore.rename(id, to: name)
    }

    func removeFolder(_ id: UUID) throws {
        try folderStore.remove(id)
    }

    struct MoveResult: Sendable {
        var moved: Set<URL> = []
        var failures: [String] = []
    }

    func move(_ scans: [URL], to folder: UUID?) -> MoveResult {
        var result = MoveResult()
        do {
            try folderStore.validateDestination(folder)
        } catch {
            result.failures = [error.localizedDescription]
            return result
        }
        for scan in scans {
            do {
                try folderStore.move(scan, to: folder)
                result.moved.insert(scan)
            } catch {
                result.failures.append(scan.deletingPathExtension().lastPathComponent + " · " + error.localizedDescription)
            }
        }
        return result
    }

    struct RemovalResult: Sendable {
        var removed: Set<URL> = []
        var failures: [String] = []
    }

    func remove(_ scans: [URL]) -> RemovalResult {
        var result = RemovalResult()
        for scan in scans {
            do {
                try remove(scan)
                result.removed.insert(scan)
            } catch {
                let name = scan.deletingPathExtension().lastPathComponent
                result.failures.append(name + " · " + error.localizedDescription)
            }
        }
        return result
    }

    private func remove(_ scan: URL) throws {
        // Unlink the whole archive from the library before removing its blocks.
        let manager = FileManager.default
        let discard = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.moveItem(at: scan, to: discard)
        // iOS can purge the temporary directory if removal is interrupted.
        try? manager.removeItem(at: discard)
    }

    private enum LibraryError: LocalizedError {
        case duplicateName, invalidName
        var errorDescription: String? {
            switch self {
            case .duplicateName:
                return NSLocalizedString("A scan with this name already exists.", tableName: "ScanLibrary", comment: "")
            case .invalidName:
                return NSLocalizedString("Choose a name without a leading dot or a slash.", tableName: "ScanLibrary", comment: "")
            }
        }
    }
}

private struct BeamLibraryThumbnail: View {
    let scan: URL
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                Image(systemName: "viewfinder")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
        .task(id: scan) {
            image = nil
            let preview = await BeamScanThumbnails.shared.image(for: scan)
            if !Task.isCancelled { image = preview }
        }
    }
}

/// Serial decoding bounds the number of full camera frames in memory during a fast scroll.
actor BeamScanThumbnails {
    static let shared = BeamScanThumbnails()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    func image(for scan: URL) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        do {
            let reader = try BeamScanStore.Reader(url: scan)
            guard reader.summary.blockCount > 0 else { return nil }
            let number = reader.summary.blockCount / 2
            guard let block = reader.fileURL(forBlock: number) else { return nil }
            let cache = try? cacheURL(for: block)
            if let cache, let image = UIImage(contentsOfFile: cache.path) { return image }

            var jpeg: Data?
            try reader.readBlock(number, while: { jpeg == nil && !Task.isCancelled }) { frame in
                let pose = frame.metadata.cameraToWorld
                // Camera +X points right and +Y points to the top of the sensor image.
                let orientation: CGImagePropertyOrientation
                if abs(pose[1]) > abs(pose[5]) {
                    orientation = pose[1] > 0 ? .left : .right
                } else {
                    orientation = pose[5] >= 0 ? .up : .down
                }
                let image = try frame.cameraImage().oriented(orientation)
                let extent = image.extent
                let scale = min(1, 168 / min(extent.width, extent.height), 384 / max(extent.width, extent.height))
                let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
                guard let encoded = context.jpegRepresentation(of: small, colorSpace: colorSpace) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                jpeg = encoded
            }
            guard let jpeg, !Task.isCancelled else { return nil }
            if let cache { try? jpeg.write(to: cache, options: .atomic) }
            return UIImage(data: jpeg)
        } catch {
            return nil
        }
    }

    private func cacheURL(for block: URL) throws -> URL {
        let manager = FileManager.default
        let values = try manager.attributesOfItem(atPath: block.path)
        guard let inode = values[.systemFileNumber] as? NSNumber, let size = values[.size] as? NSNumber,
              let modified = values[.modificationDate] as? Date else { throw CocoaError(.fileReadUnknown) }
        let root = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(BeamStorageMaintenance.Cache.thumbnails.rawValue, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent("\(inode)-\(size)-\(modified.timeIntervalSince1970.bitPattern).jpg")
    }
}
