// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Free Up Space: nothing is checked at the start, and the files go only through `StorageScan`, which checks each item again.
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
    private var busy: Bool { model.freeing != nil }
    private var canFreeUp: Bool { plan.canFreeUp(selection) && !busy }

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
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                if !plan.isEmpty {
                    ToolbarItem(placement: .bottomBar) { confirmButton }
                }
            }
            .confirmationDialog(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { run() }
            } message: {
                Text(confirming?.message ?? "")
            }
        }
        .readableWidth()
    }

    /// Prominent only while it can act; disabled it is plain glass, so it does not glow.
    @ViewBuilder private var confirmButton: some View {
        let title = plan.canFreeUp(selection) ? "Free Up \(SizeText.string(plan.total(selection)))" : "Free Up"
        if canFreeUp {
            Button(title) { ask() }.prominentGlass()
        } else {
            Button(title) { ask() }.plainGlass().disabled(true)
        }
    }

    private var list: some View {
        List(selection: $selection) {
            if let f = model.freeing {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Deleting \(f.done) of \(f.total)")
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if !skipped.isEmpty {
                Section {
                    ForEach(skipped, id: \.self) { WarningLabel($0) }
                } header: { Text("Not Deleted").textCase(nil) }
            }
            ForEach(plan.groups, id: \.group) { g in
                Section {
                    ForEach(g.items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                            Text(item.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                        .tag(item.id)
                    }
                } header: { Text(g.group.title).textCase(nil) }
                footer: {
                    if g.group == plan.groups.last?.group, let short = plan.shortBy {
                        Text("Waiting installs need \(SizeText.string(short)) more.")
                    }
                }
            }
        }
        .environment(\.editMode, .constant(.active))
        .disabled(busy)
    }

    private func ask() {
        if let c = plan.confirmation(selection) { confirming = c } else { run() }
    }

    private func run() {
        let items = plan.chosen(selection)
        Task {
            let result = await model.freeUp(items)
            skipped = items.filter { result.skipped.contains($0.id) }.map { "“\($0.name)” is in use now." }
            selection.subtract(items.map(\.id).filter { !result.skipped.contains($0) })
            if skipped.isEmpty { dismiss() }
        }
    }
}
