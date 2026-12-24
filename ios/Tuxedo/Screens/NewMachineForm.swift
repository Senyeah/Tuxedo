// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// New Machine on one page: the system, the account, then the extras and Create.
struct NewMachineForm: View {
    @ObservedObject var store: NewMachineStore
    @ObservedObject private var installer = LinuxInstaller.shared
    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @FocusState private var focus: NewMachineStore.Field?
    /// nil until the page appears: an empty field starts visible.
    @State private var showPassword: Bool?

    private var m: NewMachineModel { store.model }
    /// Hidden while the app switcher takes its picture.
    private var shown: Bool { (showPassword ?? true) && scenePhase == .active }
    @Environment(\.scenePhase) private var scenePhase

    private var needsLinuxSetup: Bool {
        #if DEBUG
        if let forced = MachinesDebug.banner("setup") { return forced }
        #endif
        return readiness.silentCheck == .needsSetup
    }

    var body: some View {
        Form {
            if needsLinuxSetup {
                Section {
                    Label { Text(MachineText.setupBanner) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    Button(MachineText.setupButton) { JITCoordinator.shared.showSetup = true }
                }
            }
            NewMachineSystemList(model: m, list: store.list, savedNote: store.savedNote, choose: { store.model.choose($0) }, retry: { store.retryList() })
            account
            extras
            Section {
                Button { c.addExistingFromAssistant() } label: { Label("Add Existing Machine…", systemImage: "folder") }
            }
        }
        .navigationTitle("New Machine")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.showInstall = false; dismiss() } } }
        .safeAreaInset(edge: .bottom) {
            ActionBar {
                WideButton(store.creating ? "Creating…" : "Create") {
                    Task { if let id = await store.create() { c.newMachineCreated(id) } }
                }
                .disabled(!store.canCreate || store.creating || store.list != .list)
            }
        }
        .onAppear {
            if showPassword == nil { showPassword = m.password.isEmpty }
            store.refreshStorage()
        }
        .onChange(of: m.system) { _, _ in store.refreshStorage() }
        .onChange(of: focus) { old, _ in if let old { store.touch(old) } }
        .scrollDismissesKeyboard(.interactively)
        .task { await installer.refresh() }
    }

    // MARK: Account

    private var account: some View {
        Section {
            field("Name") {
                TextField("Name", text: Binding(get: { m.name }, set: { store.model.rename($0) }))
                    .focused($focus, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { focus = .user }
            }
            field("User") {
                TextField("User", text: $store.model.userName)
                    .focused($focus, equals: .user)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
            }
            field("Password") {
                HStack(spacing: 8) {
                    Group {
                        if shown {
                            TextField("Password", text: $store.model.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                        } else {
                            SecureField("Password", text: $store.model.password)
                        }
                    }
                    .textContentType(.newPassword)
                    .focused($focus, equals: .password)
                    Button(shown ? "Hide" : "Show") { showPassword = !(showPassword ?? true) }
                        .buttonStyle(.borderless)
                        .fontWeight(.semibold)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel(shown ? "Hide password" : "Show password")
                }
            }
        } footer: {
            if !problems.isEmpty { VStack(alignment: .leading, spacing: 6) { ForEach(problems, id: \.self) { warning($0) } } }
        }
    }

    private var problems: [String] {
        func touched(_ f: NewMachineStore.Field, _ text: String?) -> String? { store.touched.contains(f) ? text : nil }
        return [touched(.name, m.nameProblem), touched(.user, m.userNameProblem), touched(.password, m.passwordProblem)].compactMap { $0 }
    }

    /// Large text puts the value under its name.
    @ViewBuilder private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        if type.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).accessibilityHidden(true)
                content()
            }
        } else {
            LabeledContent { content().multilineTextAlignment(.trailing) } label: { Text(title) }
        }
    }

    // MARK: Extras

    private var extras: some View {
        Section {
            NavigationLink(value: NewMachinePage.hardware) { LabeledContent("Hardware", value: m.hardwareSummary) }
            Toggle("Allow SSH", isOn: $store.model.allowSSH)
            NavigationLink(value: NewMachinePage.folders) { LabeledContent("Folders", value: m.folders.isEmpty ? "None" : "\(m.folders.count)") }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let storage = store.storage, storage.isShort {
                    warning(storage.text(device: Device.name))
                    warning("Free space in Settings › General › \(Device.name) Storage.")
                } else if store.free > 0 {
                    Text("This \(Device.name) has \(NewMachineModel.sizeText(store.free)) free.")
                }
                if m.system.installsDesktop, m.selected.extraMB == nil { Text("The desktop packages need more space at the first start.") }
                if let text = m.memoryProblem { warning(text) }
            }
        }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.footnote)
            .accessibilityLabel("Warning, \(text)")
    }
}

/// The systems of the list, or why there is no list. No store, so every state has a screenshot.
struct NewMachineSystemList: View {
    let model: NewMachineModel
    let list: NewMachineList
    var savedNote: String?
    var choose: (NewMachineSystem) -> Void = { _ in }
    var retry: () -> Void = {}

    var body: some View {
        Section {
            switch list {
            case .loading: loading
            case .list: ForEach(model.options) { row($0) }
            case .failed(let title, let hint): failure(title, hint)
            }
        } header: {
            Text("Debian 13 with").textCase(nil)
        } footer: {
            if list == .list, let savedNote { Text(savedNote) }
        }
    }

    private func row(_ option: SystemOption) -> some View {
        let selected = model.system == option.system
        return Button { choose(option.system) } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.title3).foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.system.title).fontWeight(selected ? .semibold : .regular).foregroundStyle(.primary)
                    Text(option.detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let size = option.size { Text(size).font(.subheadline).monospacedDigit().foregroundStyle(.secondary) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!option.isAvailable)
        .opacity(option.isAvailable ? 1 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([option.system.title, option.detail, option.size].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var loading: some View {
        ForEach(NewMachineSystem.listOrder) { system in
            VStack(alignment: .leading, spacing: 2) {
                Text(system.title)
                Text(system.about).font(.footnote)
            }
            .redacted(reason: .placeholder)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Loading systems")
        }
    }

    @ViewBuilder private func failure(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if !hint.isEmpty { Text(hint).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        Button("Try Again", action: retry)
    }
}
