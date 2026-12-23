// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// A Linux machine's folders from Files: each at /media/tux/<name> in Linux.
struct FoldersPage: View {
    let machine: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var session = FolderSession.shared
    @State private var picking = false
    /// The lost folder the picker replaces; nil: a new folder.
    @State private var replacing: UUID?
    @State private var error: String?

    private var folders: [SharedFolder] { c.machine(machine)?.folders ?? [] }
    private var running: Bool { session.machine == machine }
    private func state(_ f: SharedFolder) -> FolderPolicy.State? {
        FolderPolicy.shownState(running: running ? session.states[f.id] : nil, lost: f.lost)
    }

    var body: some View {
        let lost = folders.filter { state($0) == .pickAgain }
        let rest = folders.filter { state($0) != .pickAgain }
        List {
            if !rest.isEmpty {
                Section {
                    ForEach(rest) { folder in
                        NavigationLink { FolderDetailView(machine: machine, id: folder.id) } label: { row(folder) }
                    }
                } footer: {
                    Text("Linux sees them in /media/tux.")
                }
            }
            ForEach(lost) { lostSection($0) }
            if folders.isEmpty {
                Section {
                    Button("Add Folder") { pick(nil) }
                } footer: {
                    Text("Linux sees shared folders in /media/tux.")
                }
            }
            if let error { Section { Text(error).foregroundStyle(.red) } }
            if let note = FolderPolicy.addNote(count: folders.count) { Section { Text(note).foregroundStyle(.secondary) } }
        }
        .listStyle(.insetGrouped)
        .pageColumn()
        .pageTitle("Folders")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { pick(nil) } label: { Label("Add Folder", systemImage: "plus") }
                    .disabled(folders.count >= FolderPolicy.maxFolders)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { picked($0) }
    }

    private func pick(_ lost: UUID?) {
        replacing = lost
        picking = true
    }

    private func row(_ folder: SharedFolder) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder").foregroundStyle(.tint).accessibilityHidden(true)
            RowLabel(title: folder.name, subtitle: PageText.folderLine(folder))
            Spacer(minLength: 4)
            if let state = state(folder), state != .ready { FolderStateLabel(state: state) }
        }
    }

    private func lostSection(_ folder: SharedFolder) -> some View {
        Section {
            NavigationLink { FolderDetailView(machine: machine, id: folder.id) } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    RowLabel(title: folder.name, subtitle: "iOS no longer lets Tuxedo open this folder.")
                }
            }
            WideButton("Choose It Again", kind: .plain) { pick(folder.id) }
                .tint(.accentColor)
                .listRowSeparator(.hidden)
        }
    }

    private func picked(_ result: Result<URL, Error>) {
        error = nil
        switch result {
        case .failure(let e): error = e.localizedDescription
        case .success(let url):
            guard let made = FolderPick.bookmark(url) else {
                error = "Tuxedo cannot keep access to that folder."
                return
            }
            var added: SharedFolder?
            machines.updateFolders(of: machine) { list in
                if let replacing {
                    if let i = list.firstIndex(where: { $0.id == replacing }) {
                        list[i].bookmark = made
                        list[i].displayPath = FolderPick.place(url)
                        list[i].lost = nil
                    }
                    return
                }
                guard list.count < FolderPolicy.maxFolders else { return }
                let f = SharedFolder(name: FolderPolicy.safeName(url.lastPathComponent, taken: list.map(\.name)),
                                     bookmark: made, displayPath: FolderPick.place(url))
                list.append(f)
                added = f
            }
            if let added { TuxLog.log("folders", "added \(added.name) (\(FolderPolicy.title(added.mode)))") }
            FolderPick.applyIfRunning(machine)
        }
    }
}

/// A folder from the picker, as a bookmark.
enum FolderPick {
    static func bookmark(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func place(_ url: URL) -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return FolderPolicy.displayPath(url.path, appDocuments: docs.resolvingSymlinksInPath().path)
    }

    @MainActor static func applyIfRunning(_ machine: UUID) {
        if let machine = Machines.shared.all.first(where: { $0.id == machine }) { FolderSession.shared.changed(machine) }
    }
}

struct FolderStateLabel: View {
    let state: FolderPolicy.State
    var body: some View {
        Text(FolderPolicy.label(state))
            .font(.caption.weight(.semibold))
            .foregroundStyle(state == .ready ? Color.green : state == .unavailable ? .orange : .red)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color(.tertiarySystemFill), in: Capsule())
    }
}

/// One folder: its name, mode, Choose It Again, the changes of a Copy-on-write folder, and Remove.
struct FolderDetailView: View {
    let machine: UUID
    let id: UUID
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var session = FolderSession.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picking = false
    @State private var pendingMode: SharedFolder.Mode?
    @State private var confirmDiscard = false
    @State private var confirmRemove = false
    @State private var error: String?

    private var folder: SharedFolder? { MachinesController.shared.machine(machine)?.folders?.first { $0.id == id } }
    private var running: Bool { session.machine == machine }

    var body: some View {
        Form {
            if let folder {
                Section {
                    TextField("Name", text: $name)
                        .submitLabel(.done)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit(rename)
                } header: {
                    Text("Name in Linux")
                } footer: {
                    Text("/media/tux/\(name.isEmpty ? folder.name : name)")
                }
                Section {
                    HStack {
                        Text(folder.displayPath ?? "A folder in Files")
                        Spacer()
                        if let state = FolderPolicy.shownState(running: running ? session.states[id] : nil, lost: folder.lost) {
                            FolderStateLabel(state: state)
                        }
                    }
                    Button("Choose It Again") { picking = true }
                } header: {
                    Text("Where")
                } footer: {
                    Text("Choose it again if it moved or after a reinstall of Tuxedo. Copy-on-write changes stay.")
                }
                Section {
                    ChoiceRows(items: SharedFolder.Mode.allCases.map { .init(value: $0, title: PageText.modeTitle($0), subtitle: FolderPolicy.detail($0)) },
                               selected: folder.mode) { mode in
                        guard mode != folder.mode else { return }
                        if FolderPolicy.modeChangeWarning(from: folder.mode, to: mode) != nil { pendingMode = mode } else { setMode(mode) }
                    }
                } header: {
                    Text("Mode")
                } footer: {
                    Text("A new mode applies when nothing in Linux has the folder open.")
                }
                if folder.mode == .copyOnWrite { changes(folder) }
                Section {
                    Button("Remove Folder", role: .destructive) { confirmRemove = true }
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
        }
        .pageColumn()
        .pageTitle(folder?.name ?? "Folder")
        .alert("Change the mode of \(folder?.name ?? "")?", isPresented: Binding(get: { pendingMode != nil }, set: { if !$0 { pendingMode = nil } })) {
            Button("Change to \(PageText.modeTitle(pendingMode ?? .readWrite))") {
                if let m = pendingMode { setMode(m) }
                pendingMode = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(folder.flatMap { FolderPolicy.modeChangeWarning(from: $0.mode, to: pendingMode ?? $0.mode) } ?? "")
        }
        .alert("Discard the changes to \(folder?.name ?? "")?", isPresented: $confirmDiscard) {
            Button("Discard Changes", role: .destructive) { session.discard(id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(FolderPolicy.discardMessage)
        }
        .alert("Remove \(folder?.name ?? "")?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(folder.map(FolderPolicy.removeMessage) ?? "")
        }
        .onAppear { name = folder?.name ?? "" }
        .onDisappear(perform: rename)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { pickAgain($0) }
    }

    private func changes(_ folder: SharedFolder) -> some View {
        Section {
            Button("Export Changes") { session.clearAsk(id); session.export(id) }
                .disabled(!session.canAsk(folder, machine: machine))
            Button("Discard Changes…", role: .destructive) { confirmDiscard = true }
                .disabled(!session.canAsk(folder, machine: machine))
            switch session.asks[id] {
            case .exporting?: ProgressView("Exporting…")
            case .discarding?: ProgressView("Discarding…")
            case .exported(let url, let summary)?:
                Text("Exported to Files, under Tuxedo, Shared, Exports, \(url.lastPathComponent)\(summary.isEmpty ? "" : ": \(summary)"). Linux can pause while Files is in front.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Show in Files") {
                    if let files = FolderPolicy.filesURL(url) { UIApplication.shared.open(files) }
                }
            case .discarded?: Text("The changes were discarded.").font(.footnote).foregroundStyle(.secondary)
            case .failed(let why)?: Text(why).font(.footnote).foregroundStyle(.red)
            case nil: EmptyView()
            }
        } header: {
            Text("Changes in Linux")
        } footer: {
            Text(running && session.device
                 ? "Export copies the changed files to Files, with a list of what Linux deleted."
                 : "Start this machine to export or discard the changes.")
        }
    }

    private func save(_ change: (inout SharedFolder) -> Void) {
        machines.updateFolders(of: machine) { list in
            if let i = list.firstIndex(where: { $0.id == id }) { change(&list[i]) }
        }
        FolderPick.applyIfRunning(machine)
    }

    private func rename() {
        guard let folder else { return }
        let others = (machines.all.first { $0.id == machine }?.folders ?? []).filter { $0.id != id }.map(\.name)
        let safe = FolderPolicy.safeName(name.isEmpty ? folder.name : name, taken: others)
        name = safe
        guard safe != folder.name else { return }
        save { $0.name = safe }
    }

    private func setMode(_ mode: SharedFolder.Mode) {
        save { $0.mode = mode }
        session.clearAsk(id)
    }

    private func pickAgain(_ result: Result<URL, Error>) {
        error = nil
        switch result {
        case .failure(let e): error = e.localizedDescription
        case .success(let url):
            guard let made = FolderPick.bookmark(url) else {
                error = "Tuxedo cannot keep access to that folder."
                return
            }
            save {
                $0.bookmark = made
                $0.displayPath = FolderPick.place(url)
                $0.lost = nil
            }
        }
    }

    private func remove() {
        machines.updateFolders(of: machine) { $0.removeAll { $0.id == id } }
        FolderPick.applyIfRunning(machine)
        dismiss()
    }
}
