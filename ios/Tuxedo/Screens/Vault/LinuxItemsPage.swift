// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The passwords that Linux saved by itself in one machine. Only that machine sees them.
struct LinuxItemsPage: View {
    let machine: UUID
    @ObservedObject private var vault = VaultSession.shared
    @State private var items: [WalletItem] = []
    @State private var unreadable = false
    @State private var search = ""
    #if DEBUG
    @State private var debug: WalletItem?
    #endif

    var body: some View {
        let shown = items.filter { search.isEmpty || "\($0.title)\n\($0.subtitle)".localizedStandardContains(search) }
        List {
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { item in
                        let entry = item.hides(vault.entries)
                        NavigationLink { LinuxItemPage(machine: machine, item: item, entry: entry) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                if !item.subtitle.isEmpty { Text(item.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                                if entry != nil { Label("Overrides the vault’s entry", systemImage: "exclamationmark.triangle.fill").labelStyle(NoteLabel()) }
                            }
                            .frame(minHeight: 44)
                            .accessibilityElement(children: .combine)
                        }
                    }
                } footer: {
                    Text("Keychain items of this machine only. Deleting the machine deletes them.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .modifier(SearchField(text: $search, on: !items.isEmpty))
        .overlay {
            if unreadable { ContentUnavailableView("The Passwords Cannot Be Read", systemImage: "exclamationmark.triangle") }
            else if items.isEmpty { ContentUnavailableView("Nothing Saved", systemImage: "key", description: Text("No program in this machine has saved a password.")) }
            else if shown.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .pageColumn()
        .pageTitle("Saved by Linux")
        .onAppear(perform: load)
        .onChange(of: vault.lock.isOpen) { load() }
        #if DEBUG
        .navigationDestination(item: $debug) { LinuxItemPage(machine: machine, item: $0, entry: $0.hides(vault.entries)) }
        .task(id: vault.lock.isOpen) { if vault.lock.isOpen, let item = VaultDebug.opensItem { debug = item } }
        #endif
        .modifier(VaultCover())
    }

    private func load() {
        guard vault.lock.isOpen else { return items = [] }
        let found = KeychainStore.items(of: machine)
        unreadable = found == nil
        items = (found ?? []).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

struct LinuxItemPage: View {
    let machine: UUID
    let item: WalletItem
    /// The vault's entry that this item hides in its machine.
    let entry: UUID?
    @ObservedObject private var vault = VaultSession.shared
    @State private var value: WalletItem.Value?
    @State private var shown = false
    @State private var editing: VaultDraft?
    @State private var asks: Ask?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    private enum Ask { case useVault, keepThis }

    var body: some View {
        List {
            Section {
                if !item.subtitle.isEmpty { ValueRow(name: "In Linux", value: "\(item.subtitle) › \(item.title)") { EmptyView() } }
                switch value {
                case .text(let s)?: SecretRow(secret: s, shown: $shown)
                case .fields(let f)?: ForEach(f, id: \.name) { SecretRow(name: $0.name.isEmpty ? "No Name" : $0.name, secret: $0.value, shown: $shown) }
                case .binary(let n)?: ValueRow(name: "Data", value: "\(n) bytes, not text") { EmptyView() }
                case nil: Text("This item cannot be read.").foregroundStyle(.secondary)
                }
            } footer: {
                if case .binary? = value {} else if value != nil { Text("A copy expires after 60 s and stays on this device.") }
            }
            if entry != nil {
                Section {
                    Button("Use the Vault’s Password Here") { asks = .useVault }
                    if value.flatMap(WalletItem.password) != nil { Button("Put This Password in the Vault") { asks = .keepThis } }
                } footer: {
                    Text(failed ? "The change was not saved. Try again." : "This machine’s value overrides the vault’s entry.")
                }
            } else if let value, let (e, s) = item.draft(value) {
                Section { Button("Copy to the Vault…") { editing = VaultDraft(e, s, isNew: true) } } footer: { Text("Every machine with “Share the Vault” on can read a vault entry.") }
            }
        }
        .listStyle(.insetGrouped)
        .pageColumn()
        .pageTitle(item.title)
        .task(id: vault.lock.isOpen) {
            value = vault.lock.isOpen ? KeychainStore.data(of: machine, item: item.id).map(item.value) : nil
            if value == nil { shown = false }
        }
        .sheet(item: $editing) { VaultEditor(draft: $0) }
        .alert(asks == .keepThis ? "Change the Vault?" : "Use the Vault’s Password?", isPresented: Binding(get: { asks != nil }, set: { if !$0 { asks = nil } }), presenting: asks) { ask in
            Button(ask == .keepThis ? "Change" : "Use", role: .destructive) { apply(ask) }
            Button("Cancel", role: .cancel) {}
        } message: { ask in
            Text(ask == .keepThis ? "This replaces the vault’s password for all machines." : "This deletes the password that Linux saved in this machine.")
        }
        .modifier(VaultCover())
    }

    private func apply(_ ask: Ask) {
        guard let entry, let e = vault.entry(entry) else { return failed = true }
        if ask == .keepThis {
            guard let password = value.flatMap(WalletItem.password), var s = vault.secret(entry) else { return failed = true }
            s.password = password
            guard vault.save(e, s) else { return failed = true }
        }
        guard KeychainStore.removeItem(item.id, of: machine) else { return failed = true }
        dismiss()
    }
}
