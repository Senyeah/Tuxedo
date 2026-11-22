// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Page 2: name the machine, set the account, see the cost, Create (design 3.3).
struct NewMachineSetUpPage: View {
    @ObservedObject var store: NewMachineStore
    @ObservedObject private var c = MachinesController.shared
    @FocusState private var focus: NewMachineStore.Field?
    @State private var showPassword = false

    private var m: NewMachineModel { store.model }
    private func problem(_ field: NewMachineStore.Field, _ text: String?) -> String? { store.touched.contains(field) ? text : nil }

    var body: some View {
        ScrollViewReader { proxy in form.onAppear { scrollForDebug(proxy) } }
    }

    private func scrollForDebug(_ proxy: ScrollViewProxy) {
        #if DEBUG
        if NewMachineDebug.scrollsToStorage { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { proxy.scrollTo("storage", anchor: .bottom) } }
        #endif
    }

    private var form: some View {
        Form {
            Section {
                labeled("Machine Name") {
                    TextField("Machine Name", text: Binding(get: { m.name }, set: { store.model.rename($0) }))
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .user }
                }
            } header: {
                Text("Machine").textCase(nil)
            } footer: {
                foot(m.hostName.isEmpty ? nil : "Linux calls this machine \(m.hostName).", problem(.name, m.nameProblem))
            }

            Section {
                labeled("User Name") {
                    TextField("User Name", text: $store.model.userName)
                        .focused($focus, equals: .user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                }
                labeled("Password") {
                    HStack(spacing: 8) {
                        passwordField("Password", text: $store.model.password).focused($focus, equals: .password)
                        Button(showPassword ? "Hide" : "Show") { showPassword.toggle() }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                    }
                }
                labeled("Confirm Password") {
                    passwordField("Confirm Password", text: $store.model.confirm).focused($focus, equals: .confirm)
                }
            } header: {
                Text("Account").textCase(nil)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    foot("You need this password for administrator commands.", nil)
                    ForEach(accountProblems, id: \.self) { warning($0) }
                }
            }

            Section {
                LabeledContent("Processors", value: m.hardwareSummary.processors)
                LabeledContent("Memory", value: m.hardwareSummary.memory)
                LabeledContent("Disk Size", value: m.hardwareSummary.disk)
                NavigationLink(value: NewMachinePage.customize) { Text("Customize…") }
            } header: {
                Text("Hardware").textCase(nil)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recommended for this \(Device.name). Change them in Customize.")
                    if let text = m.memoryProblem { warning(text) }
                }
            }

            Section {
                if let storage = store.storage {
                    Text(storage.text(device: Device.name))
                    if storage.isShort { warning("Free some space in Settings, General, \(Device.name) Storage.") }
                }
                if m.system.installsDesktop, m.selected.extraMB == nil { Text("The desktop needs more space when Linux installs it.").foregroundStyle(.secondary) }
            } header: {
                Text("Storage").textCase(nil)
            }
            .id("storage")
        }
        .navigationTitle("Set Up")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button {
                Task { if let id = await store.create() { c.newMachineCreated(id) } }
            } label: {
                Group { if store.creating { ProgressView() } else { Text("Create") } }.frame(maxWidth: .infinity)
            }
            .tuxProminent()
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .controlSize(.large)
            .disabled(!store.canCreate || store.creating)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar, ignoresSafeAreaEdges: .bottom)
        }
        .onAppear { store.refreshStorage(); TuxLog.log("newmachine", "Set Up appeared") }
        .onChange(of: m.system) { _, _ in store.refreshStorage() }
        .onChange(of: focus) { old, _ in if let old { store.touch(old) } }
        .scrollDismissesKeyboard(.interactively)
    }

    private var accountProblems: [String] {
        [problem(.user, m.userNameProblem), problem(.password, m.passwordProblem), problem(.confirm, m.confirmProblem)].compactMap { $0 }
    }

    @ViewBuilder private func passwordField(_ title: String, text: Binding<String>) -> some View {
        if showPassword {
            TextField(title, text: text).textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.newPassword)
        } else {
            SecureField(title, text: text).textContentType(.newPassword)
        }
    }

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        LabeledContent {
            content().multilineTextAlignment(.trailing)
        } label: {
            Text(title)
        }
    }

    @ViewBuilder private func foot(_ info: String?, _ error: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let info { Text(info) }
            if let error { warning(error) }
        }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.footnote)
            .accessibilityLabel("Warning, \(text)")
    }
}
