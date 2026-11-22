// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// "Other Ways to Allow Linux" and its pages (design 3.1c). Choosing a way sets `JITCoordinator.method` and goes back to the page.
extension SetUpLinuxModel.OtherWaysFacts {
    @MainActor static func live(env: SetUpLinuxEnvironment) -> SetUpLinuxModel.OtherWaysFacts {
        let jit = JITCoordinator.shared
        var f = SetUpLinuxModel.OtherWaysFacts()
        f.device = env.device
        f.pairsOnDevice = env.pairsOnDevice
        f.helper = env.helper
        f.pairedOnDevice = jit.pairingSource == .onDevice
        f.pairingFileImported = jit.pairingSource == .imported
        switch jit.method {
        case .automatic: f.method = .automatic
        case .stikDebug: f.method = .stikDebug
        case .trollStore: f.method = .trollStore
        case .jailbreak: f.method = .jailbreak
        case .builtIn: f.method = .builtIn
        }
        f.stikDebugInstalled = JITBootstrap.isStikDebugInstalled
        f.trollStoreInstalled = Readiness.shared.trollStoreInstalled
        f.jailbroken = Readiness.shared.jailbroken
        f.debuggedAtLaunch = JITBootstrap.debuggedAtLaunch
        return f
    }
}

private func refreshFacts() { Task { await Readiness.shared.refresh(includeVPN: false) } }

struct SetUpLinuxOtherWaysView: View {
    @Binding var path: [SetUpLinuxView.Route]
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var readiness = Readiness.shared

    private var env: SetUpLinuxEnvironment {
        #if DEBUG
        if let fixture = SetUpLinuxDebug.fixture { return fixture.env }
        #endif
        return .current
    }

    private var facts: SetUpLinuxModel.OtherWaysFacts {
        #if DEBUG
        if let fixture = SetUpLinuxDebug.otherWays { return fixture }
        #endif
        return .live(env: env)
    }

    var body: some View {
        let ways = SetUpLinuxModel.otherWays(facts)
        List {
            Section {
                Text(SetUpLinuxModel.otherWaysIntro).foregroundStyle(.secondary)
            }
            .listRowBackground(Color.clear)
            Section {
                ForEach(ways, id: \.kind) { way in
                    Button { choose(way) } label: { row(way) }
                        .foregroundStyle(.primary)
                        .disabled(!way.enabled)
                }
            }
        }
        .readableWidth()
        .navigationTitle("Other Ways to Allow Linux")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ way: SetUpLinuxModel.OtherWay) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(way.title)
                Text(way.detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if way.done { Image(systemName: "checkmark").foregroundStyle(.green).accessibilityLabel("Chosen") }
            if way.kind != .pairOnDevice {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func choose(_ way: SetUpLinuxModel.OtherWay) {
        switch way.kind {
        case .pairOnDevice:
            jit.method = .builtIn
            refreshFacts()
            path = []
        case .pairingFile: path.append(.pairingFile)
        case .stikDebug: path.append(.stikDebug)
        case .trollStore: path.append(.trollStore)
        case .jailbreak: path.append(.jailbreak)
        }
    }
}

/// Use a Pairing File: three steps, then the file picker.
struct SetUpLinuxFileView: View {
    @Binding var path: [SetUpLinuxView.Route]
    @ObservedObject private var jit = JITCoordinator.shared
    @State private var importing = false
    @Environment(\.dynamicTypeSize) private var type

    private var chooseButton: some View {
        Button { importing = true } label: {
            Text(jit.pairingSource == .imported ? "Choose Another File" : "Choose Pairing File")
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .tuxProminent().controlSize(.large)
        .padding(.horizontal, 20).padding(.vertical, 8)
        .frame(maxWidth: 560).frame(maxWidth: .infinity)
    }

    var body: some View {
        let device = Device.name
        List {
            Section {
                ForEach(Array(SetUpLinuxModel.pairingFileSteps(device: device).enumerated()), id: \.offset) { i, text in
                    Text(text).accessibilityLabel("Step \(i + 1), \(text)")
                }
                Link("StikDebug pairing-file guide", destination: URL(string: "https://github.com/StikDebug/StikDebug-Guide/blob/main/pairing_file.md")!)
            } footer: {
                Text(SetUpLinuxModel.pairingFileFooter)
            }
            if let error = jit.error {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            // Large text: the button scrolls with the page, so it never covers a line.
            if type.isAccessibilitySize { Section { chooseButton }.listRowBackground(Color.clear) }
        }
        .readableWidth()
        .softBottomEdge()
        .navigationTitle("Use a Pairing File")
        .navigationBarTitleDisplayMode(.inline)
        .bottomBar(pinned: !type.isAccessibilitySize) { chooseButton }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .data]) { result in
            switch result {
            case .success(let url):
                jit.importPairingFile(url)
                if jit.error == nil {
                    refreshFacts()
                    path = []
                }
            case .failure(let failure):
                TuxLog.log("jit", "pairing import failed: \(failure.localizedDescription)")
            }
        }
        .onAppear { jit.refreshPairingStatus() }
    }
}

/// Use StikDebug, Use TrollStore, Use a Jailbreak: their steps, then the choice.
struct SetUpLinuxMethodView: View {
    enum Kind { case stikDebug, trollStore, jailbreak }
    let kind: Kind
    @Binding var path: [SetUpLinuxView.Route]
    @ObservedObject private var jit = JITCoordinator.shared
    @Environment(\.dynamicTypeSize) private var type

    private var chooseButton: some View {
        Button { choose() } label: { Text(title).frame(maxWidth: .infinity, minHeight: 28) }
            .tuxProminent().controlSize(.large)
            .padding(.horizontal, 20).padding(.vertical, 8)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
    }

    private var title: String {
        switch kind {
        case .stikDebug: return "Use StikDebug"
        case .trollStore: return "Use TrollStore"
        case .jailbreak: return "Use a Jailbreak"
        }
    }

    private var steps: [String] {
        switch kind {
        case .stikDebug: return SetUpLinuxModel.stikDebugSteps(device: Device.name)
        case .trollStore: return SetUpLinuxModel.trollStoreSteps
        case .jailbreak: return SetUpLinuxModel.jailbreakSteps
        }
    }

    private var note: String? {
        switch kind {
        case .stikDebug: return nil
        case .trollStore:
            return Readiness.shared.trollStoreInstalled ? nil : SetUpLinuxModel.trollStoreNote(device: Device.name)
        case .jailbreak:
            return SetUpLinuxModel.jailbreakNote(jailbroken: Readiness.shared.jailbroken,
                                                 debuggedAtLaunch: JITBootstrap.debuggedAtLaunch, device: Device.name)
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(Array(steps.enumerated()), id: \.offset) { i, text in
                    Text(text).accessibilityLabel("Step \(i + 1), \(text)")
                }
            } footer: {
                if let note { Text(note) }
            }
            if type.isAccessibilitySize { Section { chooseButton }.listRowBackground(Color.clear) }
        }
        .readableWidth()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .bottomBar(pinned: !type.isAccessibilitySize) { chooseButton }
    }

    private func choose() {
        switch kind {
        case .stikDebug: jit.method = .stikDebug
        case .trollStore: jit.method = .trollStore
        case .jailbreak: jit.method = .jailbreak
        }
        TuxLog.log("ui", "JIT method set to \(jit.method.rawValue)")
        refreshFacts()
        path = []
    }
}
