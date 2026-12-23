// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// Every alert, dialog and sheet of the Machines screens, attached once at the root.
struct MachineDialogs: ViewModifier {
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var renameText = ""

    private var machine: VirtualMachine? { c.prompt.flatMap { p in promptID(p) }.flatMap(c.machine) }
    private func promptID(_ p: MachinePrompt) -> UUID? {
        switch p {
        case .shutDown(let i), .forceStop(let i), .cancelInstall(let i), .remove(let i), .rename(let i), .duplicate(let i), .export(let i), .details(let i), .setupNotFinished(let i), .leave(let i): return i
        case .otherRunning(_, let n): return n
        case .lowSpace: return nil
        }
    }

    private func open(_ match: @escaping (MachinePrompt) -> Bool) -> Binding<Bool> {
        Binding(get: { c.prompt.map(match) ?? false }, set: { if !$0, c.prompt.map(match) == true { c.prompt = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert(otherTitle, isPresented: open { if case .otherRunning = $0 { return true }; return false }) {
                Button("Shut Down and Start") { if case .otherRunning(_, let next)? = c.prompt { c.prompt = nil; c.shutDownAndStart(next: next) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text(otherMessage) }
            .alert(MachineText.shutDownTitle(machine?.name ?? ""), isPresented: open { if case .shutDown = $0 { return true }; return false }) {
                Button("Shut Down") { c.shutDown() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(MachineText.shutDownMessage) }
            .alert(MachineText.leaveTitle(machine?.name ?? ""), isPresented: open { if case .leave = $0 { return true }; return false }) {
                Button("Keep Running") { c.prompt = nil; c.running = nil }
                Button("Shut Down", role: .destructive) { c.shutDown() }
                Button("Cancel", role: .cancel) {}
            }
            .alert(MachineText.forceStopTitle(machine?.name ?? ""), isPresented: open { if case .forceStop = $0 { return true }; return false }) {
                Button("Force Stop", role: .destructive) { c.forceStop() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(MachineText.forceStopMessage) }
            .alert(MachineText.lowSpaceTitle, isPresented: open { if case .lowSpace = $0 { return true }; return false }) {
                Button(MachineText.freeUp) { c.openStorage() }
                Button("Cancel", role: .cancel) {}
            } message: { if case .lowSpace(let free)? = c.prompt { Text(MachineText.lowSpaceMessage(free: free)) } }
            .alert(MachineText.renameTitle, isPresented: open { if case .rename = $0 { return true }; return false }) {
                TextField("Name", text: $renameText)
                Button("Rename") { if case .rename(let i)? = c.prompt { c.rename(i, to: renameText) } }
                    .disabled(MachineName.problem(renameText) != nil)
                Button("Cancel", role: .cancel) {}
            } message: { Text(sameNameNote) }
            .onChange(of: c.prompt) { _, p in if case .rename(let i)? = p { renameText = c.machine(i)?.name ?? "" } }
            .alert(MachineText.cancelInstallTitle, isPresented: open { if case .cancelInstall = $0 { return true }; return false }) { cancelInstallButtons } message: { cancelInstallMessage }
            .sheet(item: Binding(get: { sheetPrompt }, set: { if $0 == nil, sheetPrompt != nil { c.prompt = nil } })) { prompt in
                switch prompt {
                case .duplicate(let id): if let m = c.machine(id) { DuplicateSheet(machine: m) }
                case .export(let id): if let m = c.machine(id) { ExportSheet(machine: m) }
                case .details(let id): if let m = c.machine(id) { IssueDetailsSheet(machine: m) }
                case .remove(let id): if let m = c.machine(id) { RemoveSheet(machine: m) }
                case .setupNotFinished(let id): if let m = c.machine(id) { SavedSetupSheet(machine: m) }
                default: EmptyView()
                }
            }
            .modifier(NewMachinePresenter())
            .modifier(FirstStartPresenterAttachment())
            .sheet(item: Binding(get: { c.installing.map(InstallingTarget.init) }, set: { if $0 == nil { c.installing = nil } })) { target in
                NewMachineInstalling(id: target.id)
            }
            .sheet(isPresented: $c.showSettings) { SettingsEntry() }
            .sheet(isPresented: $c.showStorage) { StorageEntry() }
            .sheet(isPresented: $c.showNotices) { NoticesSheet() }
            .walkthroughSheet() // Settings shows it instead while it is up as a sheet
            .sheet(item: Binding(get: { c.configure.flatMap(c.machine) }, set: { if $0 == nil { c.configure = nil } })) { m in
                NavigationStack { MachineSettingsView(machine: m) }
            }
            .fileImporter(isPresented: $c.showAddExisting, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Machines.shared.importFolder(url) }
            }
    }

    private var sheetPrompt: MachinePrompt? {
        switch c.prompt {
        case .duplicate?, .export?, .details?, .remove?, .setupNotFinished?: return c.prompt
        default: return nil
        }
    }

    private var otherTitle: String {
        if case .otherRunning(let r, _)? = c.prompt { return MachineText.otherRunningTitle(c.machine(r)?.name ?? "Machine") }
        return ""
    }

    private var otherMessage: String {
        if case .otherRunning(_, let n)? = c.prompt { return MachineText.otherRunningMessage(next: c.machine(n)?.name ?? "Machine") }
        return ""
    }

    private var sameNameNote: String {
        guard case .rename(let me)? = c.prompt else { return "" }
        let typed = renameText.trimmingCharacters(in: .whitespaces)
        return Machines.shared.all.contains { $0.name == typed && $0.id != me } ? MachineText.sameName : ""
    }

    @ViewBuilder private var cancelInstallButtons: some View {
        let info = machine.flatMap { LinuxInstaller.shared.cancelInfo($0.id) }
        Button(MachineText.keepFile) { if let m = machine { LinuxInstaller.shared.cancel(m.id, deleteFile: false) } }
        Button(MachineText.deleteFile, role: .destructive) { if let m = machine { LinuxInstaller.shared.cancel(m.id, deleteFile: true) } }
            .disabled(info?.canDeleteFile == false)
        Button(MachineText.keepInstalling, role: .cancel) {}
    }

    @ViewBuilder private var cancelInstallMessage: some View {
        if let m = machine {
            let info = LinuxInstaller.shared.cancelInfo(m.id)
            Text(MachineText.cancelInstallMessage(m.name, half: info?.halfMadeDisk == true) + (info?.canDeleteFile == false ? " " + MachineText.fileNeeded : ""))
        }
    }
}

private struct InstallingTarget: Identifiable { let id: UUID }

// MARK: Sheets

struct DuplicateSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared
    @State private var name = ""
    private var free: Int64 { c.free }
    private var tooLittle: Bool { free < 1 << 30 }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name) }
                Section {
                    ForEach(MachineText.duplicateLines, id: \.self) { Text($0) }
                    if tooLittle { Text(MachineText.duplicateLow(free: free)).foregroundStyle(.primary) }
                }
                .font(.subheadline)
            }
            .navigationTitle(MachineText.duplicateTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.prompt = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Duplicate") { c.duplicate(machine.id, name: name); c.prompt = nil }
                        .disabled(MachineName.problem(name) != nil || tooLittle)
                }
            }
            .onAppear { name = MachineDuplicate.defaultName(of: machine.name, existing: Machines.shared.all.map(\.name)) }
        }
        .presentationDetents([.medium, .large])
    }
}

struct ExportSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(MachineText.exportBody(bytes: machine.bytesUsed))
                    Text(MachineText.exportLeft)
                }
                .font(.subheadline)
            }
            .navigationTitle("Export Machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.prompt = nil } }
                ToolbarItem(placement: .confirmationAction) { Button("Export") { Machines.shared.export(machine); c.prompt = nil } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Remove: Keep Files is the first choice, Delete Files the destructive second, Cancel always there.
struct RemoveSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dynamicTypeSize) private var type
    private var neverStarted: Bool { machine.lastUsed == nil }

    var body: some View {
        ScrollView {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Text(MachineText.removeTitle(machine.name)).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                Text(neverStarted ? MachineText.removeNeverStarted(machine.name) : MachineText.removeMessage(machine.name, bytes: machine.bytesUsed))
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            VStack(spacing: 10) {
                if !neverStarted {
                    Button { c.prompt = nil; c.remove(machine.id, mode: .keepFiles) } label: { Text("Keep Files").frame(maxWidth: .infinity) }
                        .tuxProminent().controlSize(.large)
                }
                Button(role: .destructive) { c.prompt = nil; c.remove(machine.id, mode: .deleteFiles) } label: { Text("Delete Files").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large).tint(.red)
                Button { c.prompt = nil } label: { Text("Cancel").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            if !neverStarted { Text(MachineText.removeNote).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        .padding(.horizontal, 20)
        .padding(.top, 24)
        .padding(.bottom, 12)
        }
        .presentationDetents(type.isAccessibilitySize ? [.large] : [.medium, .large])
    }
}

struct IssueDetailsSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(machine.issue?.detail ?? MachineText.reason(machine.issue?.reason ?? .stoppedAtStart, detail: nil))
                        .font(.footnote.monospaced()).textSelection(.enabled)
                }
                Section {
                    Button("Copy Details") { UIPasteboard.general.string = machine.issue?.detail ?? "" }
                    Button("Dismiss Problem") { Machines.shared.dismissIssue(of: machine.id); c.prompt = nil }
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { c.prompt = nil } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Debug builds attach the first-start fixtures; a Release build attaches nothing.
struct FirstStartPresenterAttachment: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        content.modifier(FirstStartDebugPresenter())
        #else
        content
        #endif
    }
}
