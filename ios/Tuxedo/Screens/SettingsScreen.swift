// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What is true for the device and for every machine, ten rows. A sheet on the iPhone and the detail column on the iPad: it holds
/// its own `NavigationStack`. Every control keeps the key and the meaning it had before.
struct SettingsScreen: View {
    enum Route: Hashable { case input, appearance, ipadScreens, storage, engine, about, licences, source, clickWith, vibration }
    /// A sheet shows Done and presents the walkthrough itself; a page (a detail column, a tab) has no Done and the root presents it.
    enum Presentation { case sheet, page }

    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var peers = ScreenPeers.shared
    @StateObject private var storage = StorageModel()
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage(JITCoordinator.autoEnableKey) private var connectAtLaunch = false
    @State private var path: [Route] = ScreensDebug.route
    @State private var confirmReset = ScreensDebug.wants("reset-settings") || ScreensDebug.wants("reset-warnings")
    @State private var resetNote: String?
    private let presentation: Presentation
    @Environment(\.dismiss) private var dismiss

    init(presentation: Presentation = .sheet) { self.presentation = presentation }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    LinuxStatusRow(readiness: readiness)
                    Toggle(isOn: $connectAtLaunch) { Captioned("Attach JIT at App Launch", "Start then skips the JIT attach. LocalDevVPN may open first.") }
                }
                Section {
                    link(.input, "Input", "computermouse", value: Device.isPad ? "Keyboard, mouse" : "Keyboard, mouse, pad")
                    link(.appearance, "Appearance", "sun.max", value: appearance.title)
                    if !Device.isPad {
                        let paired = peers.pairedCount(override: .current)
                        link(.ipadScreens, "iPad Screens", "ipad", value: paired == 0 ? "None" : "\(paired) paired")
                    }
                    NavigationLink(value: Route.storage) {
                        LabeledContent {
                            if let r = storage.report { Text(r.unreadable ? "Unknown" : SizeText.string(r.total)) } else { ProgressView().accessibilityLabel("Counting storage") }
                        } label: { Label("Storage", systemImage: "internaldrive") }
                    }
                }
                FaceIDSection()
                Section {
                    NavigationLink(value: Route.engine) { Label("Engine", systemImage: "cpu") }
                    ShareLink(item: TuxLog.logFileURL) { Label { Text("Share Log").foregroundStyle(Color.primary) } icon: { Image(systemName: "doc.text").foregroundStyle(.tint) } }
                    link(.about, "About", "info.circle", value: Self.shortVersion)
                } footer: {
                    Text("The log contains machine names, iPad names and file paths.")
                }
                resetSection
            }
            .readableWidth()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if presentation == .sheet {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .input: InputSettingsScreen()
                case .appearance: AppearanceScreen()
                case .ipadScreens: IPadScreensScreen()
                case .storage: StorageScreen(model: storage)
                case .engine: EngineScreen()
                case .about: AboutScreen()
                case .licences: LicencesScreen()
                case .source: SourceCodeScreen()
                case .clickWith: ClickWithScreen()
                case .vibration: VibrationScreen()
                }
            }
            .task { storage.load() }
        }
        .modifier(SettingsPresenterMark(active: presentation == .sheet))
    }

    private func link(_ route: Route, _ title: String, _ symbol: String, value: String) -> some View {
        NavigationLink(value: route) {
            LabeledContent { Text(value) } label: { Label(title, systemImage: symbol) }
        }
    }

    private var resetSection: some View {
        Section {
            Button("Reset Settings", role: .destructive) { confirmReset = true }
                .alert("Reset All Settings?", isPresented: $confirmReset) {
                    Button("Reset Settings", role: .destructive) { SettingsReset.resetSettings(); note("Settings reset.") }
                    Button("Reset Warnings") { SettingsReset.resetWarnings(); note("Warnings reset.") }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Reset Settings restores the display, mouse, trackpad and keyboard defaults. Reset Warnings restores the hints.")
                }
        } footer: {
            if let resetNote { Text(resetNote) }
        }
    }

    private func note(_ text: String) {
        resetNote = text
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if resetNote == text { resetNote = nil }
        }
    }

    static var shortVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }

    static var versionText: String {
        "\(shortVersion) (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// From versions.json on the bundled media; nil in a build with no media.
    static var additionsVersion: String? {
        guard let url = TuxAdditions.mediaURL, let data = try? Data(contentsOf: url.appendingPathComponent("versions.json")),
              let v = AdditionsVersions.decode(data), !v.additions.isEmpty else { return nil }
        return v.additions
    }
}
