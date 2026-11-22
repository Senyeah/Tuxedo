// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// App-wide settings, regrouped (design 3.20). A sheet on the iPhone and the detail column on the iPad: it holds its own `NavigationStack`.
/// Every control keeps the key and the meaning it had in the old Settings.
struct SettingsScreen: View {
    enum Route: Hashable { case storage, advanced, ipadScreens, licences, source }
    /// A sheet shows Done and presents the walkthrough itself; a page (a detail column, a tab) has no Done and the root presents it.
    enum Presentation { case sheet, page }

    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var peers = ScreenPeers.shared
    @StateObject private var storage = StorageModel()
    @State private var path: [Route] = ScreensDebug.route
    @State private var confirmWarnings = ScreensDebug.wants("reset-warnings")
    @State private var confirmSettings = ScreensDebug.wants("reset-settings")
    @State private var resetNote: String?
    private let presentation: Presentation
    @Environment(\.dismiss) private var dismiss

    init(presentation: Presentation = .sheet) { self.presentation = presentation }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            Form {
                SetUpLinuxSection(readiness: readiness)
                MemorySection()
                ExternalDisplaySection()
                if !Device.isPad { iPadScreensLink }
                LookSection().id("look")
                if Device.isPad { PadMouseSection().id("mouse") } else { PhoneMouseSection().id("mouse"); TrackpadSections().id("trackpad") }
                KeyboardSection().id("keyboard")
                Section {
                    NavigationLink(value: Route.storage) {
                        LabeledContent("Storage") {
                            if let r = storage.report { Text(r.unreadable ? "Unknown" : SizeText.string(r.total)) } else { ProgressView().accessibilityLabel("Counting storage") }
                        }
                    }
                    NavigationLink("Advanced", value: Route.advanced)
                }
                aboutSection.id("about")
                resetSection.id("reset")
            }
            .task {
                if let id = ScreensDebug.scroll {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    proxy.scrollTo(id, anchor: .top)
                }
            }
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
                case .storage: StorageScreen(model: storage)
                case .advanced: AdvancedSettingsScreen()
                case .ipadScreens: IPadScreensScreen()
                case .licences: LicencesScreen()
                case .source: SourceCodeScreen()
                }
            }
            .task { storage.load() }
        }
        .modifier(SettingsPresenterMark(active: presentation == .sheet))
    }

    private var iPadScreensLink: some View {
        Section {
            NavigationLink(value: Route.ipadScreens) {
                LabeledContent("iPad Screens", value: peers.pairedCount(override: .current) == 0 ? "None" : "\(peers.pairedCount(override: .current))")
            }
        }
    }

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: Self.versionText)
            NavigationLink("Open Source Licences", value: Route.licences)
            NavigationLink("Get the Source Code", value: Route.source)
            if let v = Self.additionsVersion { LabeledContent("Tuxedo Additions in This App", value: v) }
        } header: { Text("About").textCase(nil) }
    }

    private var resetSection: some View {
        Section {
            Button("Reset Warnings") { confirmWarnings = true }
                .confirmationDialog("Show all hints again?", isPresented: $confirmWarnings, titleVisibility: .visible) {
                    Button("Reset Warnings") { SettingsReset.resetWarnings(); note("Warnings reset.") }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Tuxedo shows the trackpad and controls hints again.")
                }
            Button("Reset Settings", role: .destructive) { confirmSettings = true }
                .confirmationDialog("Reset All Settings?", isPresented: $confirmSettings, titleVisibility: .visible) {
                    Button("Reset Settings", role: .destructive) { SettingsReset.resetSettings(); note("Settings reset.") }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Look, mouse, trackpad and keyboard settings go back to their defaults.")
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

    static var versionText: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// From versions.json on the bundled media; nil in a build with no media.
    static var additionsVersion: String? {
        guard let url = TuxAdditions.mediaURL, let data = try? Data(contentsOf: url.appendingPathComponent("versions.json")),
              let v = AdditionsVersions.decode(data), !v.additions.isEmpty else { return nil }
        return v.additions
    }
}

