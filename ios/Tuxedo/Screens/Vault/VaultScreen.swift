// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The credentials of the app, which every machine can show to Linux.
struct VaultScreen: View {
    @ObservedObject private var vault = VaultSession.shared
    @State private var path: [UUID] = []
    @State private var search = ""
    @State private var editing: VaultDraft?
    @State private var removing: VaultEntry?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            list
                .navigationTitle("Vault")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button { editing = VaultDraft() } label: { Label("New Entry", systemImage: "plus") }.keyboardShortcut("n")
                    }
                }
                .navigationDestination(for: UUID.self) { VaultEntryPage(id: $0) }
        }
        .modifier(VaultCover { dismiss() })
        .sheet(item: $editing) { VaultEditor(draft: $0) }
        #if DEBUG
        .task(id: vault.lock.isOpen) { if vault.lock.isOpen { VaultDebug.open(path: &path, editing: &editing, removing: &removing) } }
        #endif
    }

    private var list: some View {
        let shown = VaultRules.search(vault.entries, search)
        return List {
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { e in
                        NavigationLink(value: e.id) { VaultRow(entry: e) }
                            .swipeActions { Button("Delete") { removing = e }.tint(.red) } // the destructive role takes the row away before the answer
                            .contextMenu { menu(e) }
                    }
                } footer: {
                    Text("Stored in this \(Device.name)'s Keychain. iCloud Keychain excludes them.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden).background(Color(.systemGroupedBackground)) // an empty list is white
        .modifier(SearchField(text: $search, on: !vault.entries.isEmpty))
        .overlay {
            if vault.unreadable {
                ContentUnavailableView("The Vault Cannot Be Read", systemImage: "exclamationmark.triangle", description: Text("Close and reopen the vault."))
            } else if vault.entries.isEmpty {
                ContentUnavailableView {
                    Label("No Entries", systemImage: "key")
                } description: {
                    Text("Linux reads entries through the KDE wallet and the Secret Service.")
                } actions: {
                    Button("New Entry") { editing = VaultDraft() }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                }
            } else if shown.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .modifier(DeleteEntry(entry: $removing) {})
    }

    @ViewBuilder private func menu(_ e: VaultEntry) -> some View {
        if !e.user.isEmpty { Button { VaultPasteboard.copy(e.user) } label: { Label("Copy User Name", systemImage: "person") } }
        Button { if let s = vault.secret(e.id) { VaultPasteboard.copy(s.password) } } label: { Label("Copy Password", systemImage: "doc.on.doc") }
        Button { if let s = vault.secret(e.id) { editing = VaultDraft(e, s) } } label: { Label("Edit", systemImage: "pencil") }
        Button(role: .destructive) { removing = e } label: { Label("Delete…", systemImage: "trash") }
    }
}

private struct VaultRow: View {
    var entry: VaultEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.shownTitle)
            if !entry.subtitle.isEmpty { ExactText(entry.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
            if !entry.inLinux { Text("Not used in Linux").font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

/// The one question before an entry goes.
struct DeleteEntry: ViewModifier {
    @Binding var entry: VaultEntry?
    var then: () -> Void

    func body(content: Content) -> some View {
        content.alert("Delete “\(entry?.shownTitle ?? "")”?", isPresented: Binding(get: { entry != nil }, set: { if !$0 { entry = nil } }), presenting: entry) { e in
            Button("Delete", role: .destructive) { if VaultSession.shared.delete(e.id) { then() } }
            Button("Cancel", role: .cancel) {}
        } message: { e in
            Text(e.inLinux ? "Linux machines lose it too. This cannot be undone." : "This cannot be undone.")
        }
    }
}

/// One entry: read, copy, and where Linux finds it.
struct VaultEntryPage: View {
    let id: UUID
    @ObservedObject private var vault = VaultSession.shared
    @State private var secret: VaultSecret?
    @State private var shown = false
    @State private var editing: VaultDraft?
    @State private var removing: VaultEntry?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List { if let e = vault.entry(id) { rows(e) } }
            .listStyle(.insetGrouped)
            .pageColumn()
            .pageTitle(vault.entry(id)?.shownTitle ?? "")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") { if let e = vault.entry(id), let secret { editing = VaultDraft(e, secret) } }.disabled(secret == nil)
                }
            }
            .task(id: ReadKey(open: vault.lock.isOpen, modified: vault.entry(id)?.modified)) { // the cover takes the secret away
                secret = vault.secret(id)
                if secret == nil { shown = false }
                #if DEBUG
                if VaultDebug.reveals { shown = true }
                #endif
            }
            .sheet(item: $editing) { VaultEditor(draft: $0) }
            .modifier(DeleteEntry(entry: $removing) { dismiss() })
    }

    private struct ReadKey: Equatable { var open: Bool, modified: Date? }

    @ViewBuilder private func rows(_ e: VaultEntry) -> some View {
        Section {
            if !e.user.isEmpty { ValueRow(name: "User Name", value: e.user) { CopyIcon(what: "User Name") { e.user } } }
            SecretRow(secret: secret?.password, shown: $shown)
            if !e.website.isEmpty { ValueRow(name: "Website", value: e.website) { CopyIcon(what: "Website") { e.website } } }
        } footer: {
            Text("A copy expires after 60 s and stays on this device.")
        }
        if let notes = secret?.notes, !notes.isEmpty {
            Section { ValueRow(name: "Notes", value: notes, prose: true) { EmptyView() } }
        }
        Section {
            if e.inLinux {
                let items = VaultItems.project(vault.entries).filter { $0.entry == id }
                ValueRow(name: "In the KDE wallet", value: items.map { "\($0.folder) › \($0.key)" }.joined(separator: "\n")) { EmptyView() }
            } else {
                ValueRow(name: "In Linux", value: "Not used") { EmptyView() }
            }
        } footer: {
            if e.inLinux { Text("Readable in an unlocked machine with “Share the Vault” on.") }
        }
        Section { Button("Delete Entry", role: .destructive) { removing = e } }
    }
}
