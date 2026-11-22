// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Page 1: choose the system and the desktop (design 3.2).
struct NewMachineSystemPage: View {
    @ObservedObject var store: NewMachineStore
    @ObservedObject private var installer = LinuxInstaller.shared
    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dismiss) private var dismiss

    private var needsLinuxSetup: Bool {
        #if DEBUG
        if let forced = MachinesDebug.banner("setup") { return forced }
        #endif
        return readiness.silentCheck == .needsSetup
    }

    var body: some View {
        NewMachineSystemList(model: store.model, list: store.list, savedNote: store.savedNote, needsLinuxSetup: needsLinuxSetup,
                             choose: { store.model.choose($0) }, retry: { store.retryList() },
                             setUp: { JITCoordinator.shared.showSetup = true }, addExisting: { c.addExistingFromAssistant() })
            .navigationTitle("New Machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.showInstall = false; dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Button { store.path.append(.setUp) } label: { Text("Continue").frame(maxWidth: .infinity) }
                    .tuxProminent()
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .controlSize(.large)
                    .disabled(store.list != .list || !store.model.canContinue)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar, ignoresSafeAreaEdges: .bottom)
            }
            .task { await installer.refresh() }
    }
}

/// The list itself, with no store, so every state has a preview.
struct NewMachineSystemList: View {
    let model: NewMachineModel
    let list: NewMachineList
    var savedNote: String?
    var needsLinuxSetup = false
    var choose: (NewMachineSystem) -> Void = { _ in }
    var retry: () -> Void = {}
    var setUp: () -> Void = {}
    var addExisting: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        List {
            if needsLinuxSetup {
                Section {
                    Label { Text(MachineText.setupBanner) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Button(MachineText.setupButton, action: setUp)
                }
            }
            switch list {
            case .loading: loadingSection
            case .list: systemSection
            case .failed(let title, let hint): failureSection(title, hint)
            }
            Section {
                Button(action: addExisting) { Label("Add Existing Machine…", systemImage: "folder") }
            }
        }
    }

    private var systemSection: some View {
        Section {
            ForEach(model.options) { option in row(option) }
        } header: {
            Text("System").textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.selected.footer)
                if let savedNote { Text(savedNote) }
            }
        }
    }

    private func row(_ option: SystemOption) -> some View {
        let selected = model.system == option.system
        return Button { choose(option.system) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.system.title).foregroundStyle(.primary)
                    Text(option.detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!option.isAvailable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(option.system.title), \(option.detail)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var loadingSection: some View {
        Section {
            ForEach(NewMachineSystem.allCases) { system in
                VStack(alignment: .leading, spacing: 3) {
                    Text(system.title)
                    Text("A light desktop for touch and pointer. Downloads 353 MB.").font(.subheadline)
                }
                .redacted(reason: .placeholder)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading systems")
            }
        } header: {
            Text("System").textCase(nil)
        }
    }

    private func failureSection(_ title: String, _ hint: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if !hint.isEmpty { Text(hint).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            Button("Try Again", action: retry)
        } header: {
            Text("System").textCase(nil)
        }
    }
}
