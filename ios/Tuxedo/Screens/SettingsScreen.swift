// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// App-wide settings, regrouped (design 3.20). A sheet on the iPhone and the detail column on the iPad: it holds its own `NavigationStack`.
/// Every control keeps the key and the meaning it had in the old Settings.
struct SettingsScreen: View {
    enum Route: Hashable { case storage, advanced, ipadScreens, licences, source }

    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var peers = ScreenPeers.shared
    @StateObject private var storage = StorageModel()
    @State private var path: [Route] = ScreensDebug.route
    @State private var showSetup = false
    @State private var confirmWarnings = ScreensDebug.wants("reset-warnings")
    @State private var confirmSettings = ScreensDebug.wants("reset-settings")
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            Form {
                SetUpLinuxSection(readiness: readiness, showSetup: $showSetup)
                MemorySection()
                ExternalDisplaySection()
                if !Device.isPad { iPadScreensLink }
                LookSection().id("look")
                if Device.isPad { PadMouseSection().id("mouse") } else { PhoneMouseSection().id("mouse"); TrackpadSections().id("trackpad") }
                KeyboardSection().id("keyboard")
                Section {
                    NavigationLink(value: Route.storage) {
                        LabeledContent("Storage") {
                            if let r = storage.report { Text(r.total == 0 ? "None" : sizeText(r.total)) } else { ProgressView() }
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
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isPresented {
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
        .sheet(isPresented: $showSetup) { JITSetupFlow() }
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
                    Button("Reset Warnings", role: .destructive) { SettingsReset.resetWarnings() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Tuxedo shows the trackpad and controls hints again.")
                }
            Button("Reset Settings", role: .destructive) { confirmSettings = true }
                .confirmationDialog("Reset All Settings?", isPresented: $confirmSettings, titleVisibility: .visible) {
                    Button("Reset Settings", role: .destructive) { SettingsReset.resetSettings() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Appearance, color, keyboard, mouse and trackpad settings go back to their defaults. Machines, downloads and Advanced settings stay.")
                }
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

// MARK: Sections

/// A form section with a sentence-case header and a footer of one short sentence.
private func group<Content: View>(_ title: String?, footer: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
    Section {
        content()
    } header: {
        if let title { Text(title).textCase(nil) }
    } footer: {
        if let footer { Text(footer) }
    }
}

private struct SetUpLinuxSection: View {
    @ObservedObject var readiness: Readiness
    @Binding var showSetup: Bool

    private enum Status { case ready, needsSetup, checking, unsupported }

    private var status: Status {
        if Device.chipTooOld { return .unsupported }
        if readiness.isLive { return .ready }
        switch readiness.silentCheck {
        case .ready: return .ready
        case .needsSetup: return .needsSetup
        case .unknown: return .checking
        }
    }

    var body: some View {
        group("This \(Device.name)", footer: footer) {
            switch status {
            case .unsupported:
                LabeledContent("Set Up Linux", value: "Not Supported")
            default:
                Button { showSetup = true } label: {
                    HStack {
                        Text("Set Up Linux").foregroundStyle(.primary)
                        Spacer()
                        badge
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.primary)
                .accessibilityValue(valueText)
            }
        }
    }

    private var valueText: String {
        switch status {
        case .ready: return "Ready"
        case .needsSetup: return "Needs Setup"
        case .checking: return "Checking"
        case .unsupported: return "Not Supported"
        }
    }

    @ViewBuilder private var badge: some View {
        switch status {
        case .ready: Label("Ready", systemImage: "checkmark").foregroundStyle(.green)
        case .needsSetup: Label("Needs Setup", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .checking: Text("Checking…").foregroundStyle(.secondary)
        case .unsupported: EmptyView()
        }
    }

    private var footer: String? {
        switch status {
        case .ready: return "Linux can run on this \(Device.name)."
        case .needsSetup: return "Machines cannot start until you set up Linux on this \(Device.name)."
        case .checking: return nil
        case .unsupported: return Device.chipTooOldText
        }
    }
}

private struct MemorySection: View {
    var body: some View {
        group("Memory", footer: Entitlements.increasedMemory
              ? "Linux's memory stays out of this limit. If iOS refuses extra memory, Linux uses free storage."
              : "This copy of Tuxedo has no extra memory. Export your machines, then install it again with extra memory.") {
            LabeledContent("Extra Memory", value: Entitlements.increasedMemory ? "On" : "Off")
            LabeledContent("Tuxedo's Limit", value: ByteText.string(UInt64(Entitlements.memoryLimitAtLaunch)))
            LabeledContent("Free for Tuxedo", value: ByteText.string(UInt64(tux_available_memory())))
        }
    }
}

private struct ExternalDisplaySection: View {
    @ObservedObject private var screen = ExternalScreenReport.shared

    var body: some View {
        group("External Display", footer: screen.facts == nil ? nil : "iOS does not tell apps the display's name or model.") {
            if let f = screen.facts {
                LabeledContent("Screen", value: "\(DisplayReportPolicy.size(f.mode)) px, \(f.hz) Hz")
                if f.native != f.mode { LabeledContent("Panel", value: "\(DisplayReportPolicy.size(f.native)) px") }
                if let range = DisplayReportPolicy.modeRange(f.modes) { LabeledContent("It Offers", value: range) }
                if f.overscan != .zero { LabeledContent("Overscan", value: "The screen cuts off part of the picture") }
                if let g = screen.guest {
                    LabeledContent("Linux", value: "\(DisplayReportPolicy.size(g.mode)), scale \(Int(g.scale))")
                    Text(DisplayReportPolicy.coverage(guest: g.mode, facts: f)).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("No machine is running on it.").foregroundStyle(.secondary)
                }
            } else {
                Text("No external display is connected.").foregroundStyle(.secondary)
            }
        }
        .onAppear { screen.refresh() }
    }
}

private struct LookSection: View {
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage("tux.matchScreenColors") private var matchScreenColors = true
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        group("Look", footer: "A running machine always uses a dark screen.") {
            if type.isAccessibilitySize {
                Picker("Appearance", selection: $appearance) { options }.pickerStyle(.menu)
            } else {
                Picker("Appearance", selection: $appearance) { options }.pickerStyle(.segmented)
            }
            Toggle("Match Screen Colors", isOn: $matchScreenColors)
        }
    }

    private var options: some View {
        ForEach(DeskAppearance.allCases) { Text($0.title).tag($0) }
    }
}

private struct PhoneMouseSection: View {
    @AppStorage(MouseScroll.swapKey) private var swapScrollAxes = false
    @AppStorage(PhonePointerLock.offKey) private var phoneLockOff = false

    var body: some View {
        group("Mouse", footer: "Swap Scroll Axes applies when the machine restarts, and Capture an External Mouse when Tuxedo next opens.") {
            Toggle("Swap Scroll Axes", isOn: $swapScrollAxes)
            Toggle("Capture an External Mouse", isOn: Binding(get: { !phoneLockOff }, set: { phoneLockOff = !$0 }))
        }
    }
}

private struct PadMouseSection: View {
    @AppStorage(HardwareMouse.speedKey) private var mouseSpeed = 1.0
    @AppStorage(HardwareMouse.reverseKey) private var reverseScrolling = false
    @AppStorage(HardwareMouse.scrollSpeedKey) private var scrollSpeed = 0.3
    @AppStorage(PhysicalMouseButtons.swapKey) private var swapMouseButtons = false
    @AppStorage(MouseScroll.swapKey) private var swapScrollAxes = false

    var body: some View {
        group("Mouse and Trackpad",
              footer: "Pointer Speed applies when a machine next starts, the two swaps when it restarts, and Scroll Speed at once.") {
            slider("Pointer Speed", $mouseSpeed, 0.5...3)
            slider("Scroll Speed", $scrollSpeed, 0.1...1.5)
            Toggle("Reverse Scrolling", isOn: $reverseScrolling)
            Toggle("Swap Right and Middle Buttons", isOn: $swapMouseButtons)
            Toggle("Swap Scroll Axes", isOn: $swapScrollAxes)
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Slider(value: value, in: range) { Text(title) }
                .accessibilityValue("\(Int(value.wrappedValue * 100)) percent")
        }
    }
}

private struct TrackpadSections: View {
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(VolumeClicks.modeKey) private var volumeMode = VolumeClicks.Mode.delayHold
    @AppStorage(VolumeClicks.swapKey) private var swapButtons = false
    @AppStorage(TrackpadFeel.hapticsKey) private var haptics = PadHaptics.Level.all
    @AppStorage(TrackpadFeel.motionKey) private var motionFeel = PadTuning.Motion().style

    private var inputFooter: String {
        if inputMode == .touchscreen { return "Tap to click, hold to drag, tap with two fingers to right-click." }
        switch volumeMode {
        case .delayHold: return "Waits to see whether you hold or tap, so every click lasts about half a second."
        case .tapThenDrag: return "Always sends one click, so clicks are shorter and a click comes before a hold."
        case .intercept: return "The camera catches the volume buttons so they work like mouse buttons. The camera stays on and warms the \(Device.name)."
        }
    }

    var body: some View {
        group("Trackpad", footer: inputFooter) {
            Picker("Input Mode", selection: $inputMode) {
                Text("Touchscreen").tag(VolumeClicks.InputMode.touchscreen)
                Text("Volume Buttons").tag(VolumeClicks.InputMode.volumeButtons)
            }
            if inputMode == .volumeButtons {
                Picker("Button Mode", selection: $volumeMode) {
                    Text("Delay Hold").tag(VolumeClicks.Mode.delayHold)
                    Text("Tap Then Drag").tag(VolumeClicks.Mode.tapThenDrag)
                    Text("Camera Intercept").tag(VolumeClicks.Mode.intercept)
                }
                Toggle("Swap Buttons", isOn: $swapButtons)
            }
        }
        group(nil, footer: "All adds a tick on touch and a feel that follows the finger. Clicks Only keeps clicks.") {
            Picker("Haptics", selection: $haptics) {
                Text("All").tag(PadHaptics.Level.all)
                Text("Clicks Only").tag(PadHaptics.Level.clicksOnly)
                Text("Off").tag(PadHaptics.Level.off)
            }
            if haptics == .all {
                Picker("Motion Feel", selection: $motionFeel) {
                    Text("Texture").tag("texture")
                    Text("Ticks").tag("ticks")
                    Text("Off").tag("none")
                }
            }
        }
    }
}

private struct KeyboardSection: View {
    @AppStorage(KeyboardFollow.storageKey) private var keyboardFollows = true
    @AppStorage(Sharing.PasteKeys.storageKey) private var pasteKeys = Sharing.PasteKeys.control.rawValue

    var body: some View {
        group("Keyboard", footer: "The keyboard opens when Linux needs text. Older programs may need the keyboard button.") {
            Toggle("Show the Keyboard When Linux Needs Text", isOn: $keyboardFollows)
            Picker("Paste With", selection: $pasteKeys) {
                Text("Ctrl+V").tag(Sharing.PasteKeys.control.rawValue)
                Text("Ctrl+Shift+V (terminals)").tag(Sharing.PasteKeys.controlShift.rawValue)
            }
        }
    }
}
