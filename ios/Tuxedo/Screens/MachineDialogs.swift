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
        case .shutDown(let i), .forceStop(let i), .cancelInstall(let i), .remove(let i), .rename(let i), .duplicate(let i), .export(let i), .details(let i): return i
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
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: { Text(otherMessage) }
            .alert(MachineText.shutDownTitle(machine?.name ?? ""), isPresented: open { if case .shutDown = $0 { return true }; return false }) {
                Button("Shut Down") { c.shutDown() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(MachineText.shutDownMessage) }
            .alert(MachineText.forceStopTitle(machine?.name ?? ""), isPresented: open { if case .forceStop = $0 { return true }; return false }) {
                Button("Force Stop", role: .destructive) { c.forceStop() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(MachineText.forceStopMessage) }
            .alert(MachineText.lowSpaceTitle, isPresented: open { if case .lowSpace = $0 { return true }; return false }) {
                Button(MachineText.freeUp) { c.showSettings = true }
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
            .confirmationDialog(MachineText.removeTitle(machine?.name ?? ""), isPresented: open { if case .remove = $0 { return true }; return false }, titleVisibility: .visible) {
                if let m = machine {
                    if m.lastUsed != nil { // a machine never started has nothing to keep
                        Button("Keep Files") { c.remove(m.id, mode: .keepFiles) }
                    }
                    Button("Delete Files", role: .destructive) { c.remove(m.id, mode: .deleteFiles) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let m = machine {
                    Text(m.lastUsed == nil ? MachineText.removeNeverStarted(m.name) : MachineText.removeMessage(bytes: Int64(max(m.bytesUsed, 0))))
                }
            }
            .sheet(item: Binding(get: { sheetPrompt }, set: { if $0 == nil, sheetPrompt != nil { c.prompt = nil } })) { prompt in
                switch prompt {
                case .duplicate(let id): if let m = c.machine(id) { DuplicateSheet(machine: m) }
                case .export(let id): if let m = c.machine(id) { ExportSheet(machine: m) }
                case .details(let id): if let m = c.machine(id) { IssueDetailsSheet(machine: m) }
                default: EmptyView()
                }
            }
            .sheet(isPresented: $c.showInstall) {
                InstallView(start: { m in c.showInstall = false; c.show(m) })
            }
            .sheet(isPresented: $c.showSettings) { SettingsEntry() }
            .sheet(isPresented: $jit.showSetup) { JITSetupFlow() }
            .sheet(item: Binding(get: { c.configure.flatMap(c.machine) }, set: { if $0 == nil { c.configure = nil } })) { m in
                NavigationStack { MachineSettingsView(machine: m) }
            }
            .fileImporter(isPresented: $c.showAddExisting, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { Machines.shared.importFolder(url) }
            }
    }

    private var sheetPrompt: MachinePrompt? {
        switch c.prompt {
        case .duplicate?, .export?, .details?: return c.prompt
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

// MARK: Sheets

struct DuplicateSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared
    @State private var name = ""
    @FocusState private var focused: Bool
    private var free: Int64 { c.freeBytes }
    private var tooLittle: Bool { free < 1 << 30 }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name).focused($focused) }
                Section {
                    ForEach(MachineText.duplicateLines, id: \.self) { Text($0) }
                    if tooLittle { Text(MachineText.duplicateLow(free: free)).foregroundStyle(.orange) }
                }
                .font(.subheadline)
            }
            .textCase(nil)
            .navigationTitle(MachineText.duplicateTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.prompt = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Duplicate") { c.duplicate(machine.id, name: name); c.prompt = nil }
                        .disabled(MachineName.problem(name) != nil || tooLittle)
                }
            }
            .onAppear {
                name = MachineDuplicate.defaultName(of: machine.name, existing: Machines.shared.all.map(\.name))
            }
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
                    Text(MachineText.exportBody(machine.name, bytes: Int64(max(machine.bytesUsed, 0))))
                    Text(MachineText.exportKept)
                    Text(MachineText.exportNotKept)
                    Text(MachineText.exportAdd)
                }
                .font(.subheadline)
                Section {
                    Button("Export") { Machines.shared.export(machine); c.prompt = nil }.tuxProminent()
                }
            }
            .navigationTitle("Export Machine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { c.prompt = nil } } }
        }
        .presentationDetents([.medium, .large])
    }
}

struct IssueDetailsSheet: View {
    let machine: VirtualMachine
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(machine.issue?.detail ?? MachineText.reason(machine.issue?.reason ?? .stoppedAtStart, detail: nil))
                    .font(.footnote.monospaced()).frame(maxWidth: .infinity, alignment: .leading).padding()
                    .textSelection(.enabled)
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Dismiss Problem") { Machines.shared.dismissIssue(of: machine.id); c.prompt = nil } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Copy Details") { UIPasteboard.general.string = machine.issue?.detail ?? "" }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
