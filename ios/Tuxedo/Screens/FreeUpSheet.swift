// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Free Up Space: nothing is checked at the start, and the files go only through `StorageScan.freeUp`.
struct FreeUpSheet: View {
    @ObservedObject var model: StorageModel
    @State private var selection: Set<String>
    @State private var skipped: [String]
    @State private var confirming: FreeUpPlan.Confirmation?
    @Environment(\.dismiss) private var dismiss

    init(model: StorageModel, selection: Set<String>? = nil, skipped: [String]? = nil) {
        self.model = model
        _selection = State(initialValue: selection ?? (ScreensDebug.wants("free-up-selected") ? ["unfinished:debian-desktop-20261115.hvsparse.lzfse", "kept:Work Debian"] : FreeUpPlan(items: [], shortBy: nil).initialSelection))
        _skipped = State(initialValue: skipped ?? (ScreensDebug.wants("free-up-skipped") ? ["“Debian 13 (desktop)” is in use now."] : []))
    }

    private var plan: FreeUpPlan { model.plan ?? FreeUpPlan(items: [], shortBy: nil) }

    var body: some View {
        NavigationStack {
            Group {
                if plan.isEmpty && skipped.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing to free up", systemImage: "checkmark")
                    } description: {
                        Text("Remove a machine you do not use.")
                    } actions: {
                        Button("Show Machines") { dismiss() }
                    }
                } else {
                    list
                }
            }
            .navigationTitle("Free Up Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if !plan.isEmpty {
                    ToolbarItem(placement: .bottomBar) {
                        Button(plan.canFreeUp(selection) ? "Free Up \(ByteText.string(plan.total(selection)))" : "Free Up") { ask() }
                            .prominentGlass()
                            .disabled(!plan.canFreeUp(selection))
                    }
                }
            }
            .confirmationDialog(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { run() }
            } message: {
                Text(confirming?.message ?? "")
            }
        }
    }

    private var list: some View {
        List {
            if !skipped.isEmpty {
                Section {
                    ForEach(skipped, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                } header: { Text("Not Deleted").textCase(nil) }
            }
            ForEach(plan.groups, id: \.group) { g in
                Section {
                    ForEach(g.items) { item in
                        Button { toggle(item) } label: { row(item) }
                            .foregroundStyle(.primary)
                    }
                } header: { Text(g.group.title).textCase(nil) }
            }
            if let short = plan.shortBy {
                Section {} footer: { Text("Waiting installs need \(ByteText.string(short)) more.") }
            }
        }
    }

    private func row(_ item: FreeUpPlan.Item) -> some View {
        let on = selection.contains(item.id)
        return HStack(spacing: 12) {
            Image(systemName: on ? "checkmark.square.fill" : "square")
                .foregroundStyle(on ? Color.accentColor : .secondary)
                .imageScale(.large)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                Text(item.detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private func toggle(_ item: FreeUpPlan.Item) {
        if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
    }

    private func ask() {
        if let c = plan.confirmation(selection) { confirming = c } else { run() }
    }

    private func run() {
        let items = plan.chosen(selection)
        let result = model.freeUp(items)
        skipped = items.filter { result.skipped.contains($0.id) }.map { "“\($0.name)” is in use now." }
        selection.subtract(items.map(\.id).filter { !result.skipped.contains($0) })
        if skipped.isEmpty { dismiss() }
    }
}
