// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// A form section with a sentence-case header and an optional footer of one short sentence.
func group<Content: View>(_ title: String?, footer: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
    Section {
        content()
    } header: {
        if let title { Text(title).textCase(nil) }
    } footer: {
        if let footer { Text(footer) }
    }
}

/// A row title with one short caption under it.
struct Captioned: View {
    var title: String
    var caption: String

    init(_ title: String, _ caption: String) { self.title = title; self.caption = caption }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(caption).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// A menu picker, or a pushed list at accessibility sizes, where a menu cuts its value short.
private struct AdaptivePicker: ViewModifier {
    @Environment(\.dynamicTypeSize) private var type

    func body(content: Content) -> some View {
        if type.isAccessibilitySize { content.pickerStyle(.navigationLink) } else { content.pickerStyle(.menu) }
    }
}

extension View {
    func adaptivePicker() -> some View { modifier(AdaptivePicker()) }
}

/// Tells the walkthrough sheet and the root which of them presents it: Settings while it is up as a sheet.
@MainActor
final class SetupPresenter: ObservableObject {
    static let shared = SetupPresenter()
    @Published var settingsUp = false
}

struct SettingsPresenterMark: ViewModifier {
    var active: Bool

    func body(content: Content) -> some View {
        if active {
            content
                .walkthroughSheet(inSettings: true)
                .onAppear { SetupPresenter.shared.settingsUp = true }
                .onDisappear { SetupPresenter.shared.settingsUp = false }
        } else {
            content
        }
    }
}

/// The JIT walkthrough follows `JITCoordinator.showSetup`, which the engine also sets. The top-most presenter shows it:
/// Settings while it is up as a sheet, else the root (`walkthroughSheet()` on the root view).
struct WalkthroughSheet: ViewModifier {
    var inSettings: Bool
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var presenter = SetupPresenter.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { jit.showSetup && (inSettings ? presenter.settingsUp : !presenter.settingsUp) },
            set: { jit.showSetup = $0 }
        )) { SetUpLinuxView().setUpLinuxSheetSize() }
    }
}

extension View {
    func walkthroughSheet(inSettings: Bool = false) -> some View { modifier(WalkthroughSheet(inSettings: inSettings)) }
}

/// "Linux on This iPhone" and how ready it is. It opens the setup pages.
struct LinuxStatusRow: View {
    @ObservedObject var readiness: Readiness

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
        if status == .unsupported {
            VStack(alignment: .leading, spacing: 2) {
                LabeledContent { Text("Not Supported") } label: { label }
                Text(Device.chipTooOldText).font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Button { JITCoordinator.shared.showSetup = true } label: {
                HStack(spacing: 8) {
                    LabeledContent { badge } label: { label }
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            .foregroundStyle(.primary)
        }
    }

    private var label: some View { Label { Text("JIT") } icon: { Image(systemName: "bolt").foregroundStyle(.tint) } }

    @ViewBuilder private var badge: some View {
        switch status {
        case .ready: Text("Ready").foregroundStyle(.green)
        case .needsSetup: Text("Needs Setup").foregroundStyle(.orange)
        case .checking: Text("Checking…")
        case .unsupported: EmptyView()
        }
    }
}

/// Fingers, keys and mouse on one page. On iPad the mouse keeps the iPad's settings.
struct InputSettingsScreen: View {
    @AppStorage(KeyboardFollow.storageKey) private var keyboardFollows = true
    @AppStorage(Sharing.PasteKeys.storageKey) private var pasteKeys = Sharing.PasteKeys.control.rawValue
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(TrackpadFeel.hapticsKey) private var haptics = PadHaptics.Level.all
    @AppStorage(TrackpadFeel.motionKey) private var motionFeel = PadTuning.Motion().style
    @AppStorage(HardwareMouse.speedKey) private var mouseSpeed = 1.0
    @AppStorage(HardwareMouse.reverseKey) private var reverseScrolling = false
    @AppStorage(HardwareMouse.scrollSpeedKey) private var scrollSpeed = 0.3
    @AppStorage(PhysicalMouseButtons.swapKey) private var swapMouseButtons = false
    @AppStorage(MouseScroll.swapKey) private var swapScrollAxes = false
    @AppStorage(PhonePointerLock.offKey) private var phoneLockOff = false

    var body: some View {
        Form {
            group("Keyboard") {
                Toggle("Open Keyboard for Text Fields", isOn: $keyboardFollows)
                Picker("Paste With", selection: $pasteKeys) {
                    Text("Ctrl+V").tag(Sharing.PasteKeys.control.rawValue)
                    Text("Ctrl+Shift+V (terminals)").tag(Sharing.PasteKeys.controlShift.rawValue)
                }
                .pickerStyle(.navigationLink)
            }
            if !Device.isPad {
                group("Trackpad") {
                    NavigationLink(value: SettingsScreen.Route.clickWith) {
                        LabeledContent("Click With", value: inputMode == .touchscreen ? "Screen" : "Volume Buttons")
                    }
                    NavigationLink(value: SettingsScreen.Route.vibration) { LabeledContent("Vibration", value: vibration) }
                }
            }
            group("Mouse") {
                if Device.isPad {
                    slider("Pointer Speed", "Applies at the next machine start", $mouseSpeed, 0.5...3, value: String(format: "%.1f times normal", mouseSpeed))
                }
                slider("Scroll Speed", nil, $scrollSpeed, 0.1...1.5, value: "\(Int(scrollSpeed / 1.5 * 100)) percent")
                if Device.isPad {
                    Toggle("Reverse Scrolling", isOn: $reverseScrolling)
                    Toggle(isOn: $swapMouseButtons) { Captioned("Swap Right and Middle Buttons", "Applies at the next machine start") }
                }
                Toggle(isOn: $swapScrollAxes) { Captioned("Swap Scroll Directions", "Applies at the next machine start") }
                if !Device.isPad {
                    Toggle(isOn: Binding(get: { !phoneLockOff }, set: { phoneLockOff = !$0 })) { Captioned("Capture the Mouse", "Pointer lock. Applies at the next app launch") }
                }
            }
        }
        .readableWidth()
        .navigationTitle("Input")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var vibration: String {
        switch haptics {
        case .all: return motionFeel == "none" ? "Clicks" : "Clicks and motion"
        case .clicksOnly: return "Clicks"
        case .off: return "Off"
        }
    }

    private func slider(_ title: String, _ caption: String?, _ binding: Binding<Double>, _ range: ClosedRange<Double>, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).accessibilityHidden(true)
            Slider(value: binding, in: range) { Text(title) }
                .accessibilityValue(value)
            if let caption { Text(caption).font(.footnote).foregroundStyle(.secondary) }
        }
    }
}

struct ClickWithScreen: View {
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(VolumeClicks.modeKey) private var volumeMode = VolumeClicks.Mode.delayHold
    @AppStorage(VolumeClicks.swapKey) private var swapButtons = false

    private var footer: String {
        if inputMode == .touchscreen { return "Tap to click, hold to drag, two-finger tap to right-click." }
        switch volumeMode {
        case .delayHold: return "Each press holds the button for at least 0.5 s."
        case .tapThenDrag: return "Each press sends one click. A repeat within 0.7 s starts a drag."
        case .intercept: return "Runs a capture session for real press and release events. The camera indicator stays on and the \(Device.name) gets warmer."
        }
    }

    var body: some View {
        Form {
            group(nil, footer: footer) {
                Picker("Click With", selection: $inputMode) {
                    Text("Screen").tag(VolumeClicks.InputMode.touchscreen)
                    Text("Volume Buttons").tag(VolumeClicks.InputMode.volumeButtons)
                }
                .pickerStyle(.inline).labelsHidden()
                if inputMode == .volumeButtons {
                    Picker("Button Mode", selection: $volumeMode) {
                        Text("Delay Hold").tag(VolumeClicks.Mode.delayHold)
                        Text("Tap Then Drag").tag(VolumeClicks.Mode.tapThenDrag)
                        Text("Camera Intercept").tag(VolumeClicks.Mode.intercept)
                    }.adaptivePicker()
                    Toggle("Swap Buttons", isOn: $swapButtons)
                }
            }
        }
        .readableWidth()
        .navigationTitle("Click With")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VibrationScreen: View {
    @AppStorage(TrackpadFeel.hapticsKey) private var haptics = PadHaptics.Level.all
    @AppStorage(TrackpadFeel.motionKey) private var motionFeel = PadTuning.Motion().style

    var body: some View {
        Form {
            Section {
                Picker("Haptics", selection: $haptics) {
                    Text("All").tag(PadHaptics.Level.all)
                    Text("Clicks Only").tag(PadHaptics.Level.clicksOnly)
                    Text("Off").tag(PadHaptics.Level.off)
                }.adaptivePicker()
                if haptics == .all {
                    Picker("Motion Feel", selection: $motionFeel) {
                        Text("Texture").tag("texture")
                        Text("Ticks").tag("ticks")
                        Text("Off").tag("none")
                    }.adaptivePicker()
                }
            }
        }
        .readableWidth()
        .navigationTitle("Vibration")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AppearanceScreen: View {
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    @AppStorage("tux.matchScreenColors") private var matchScreenColors = true

    var body: some View {
        Form {
            group(nil, footer: "A machine session is always dark.") {
                Picker("Appearance", selection: $appearance) { ForEach(DeskAppearance.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.inline).labelsHidden()
            }
            Section {
                Toggle(isOn: $matchScreenColors) { Captioned("sRGB Color Matching", "Off shows guest values in the panel's native gamut") }
            }
        }
        .readableWidth()
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AboutScreen: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: SettingsScreen.versionText)
                if let v = SettingsScreen.additionsVersion { LabeledContent("Tuxedo Additions", value: v) }
            }
            Section {
                NavigationLink("Open Source Licences", value: SettingsScreen.Route.licences)
                NavigationLink("Get the Source Code", value: SettingsScreen.Route.source)
            }
        }
        .readableWidth()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
