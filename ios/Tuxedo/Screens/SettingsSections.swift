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

struct SetUpLinuxSection: View {
    @ObservedObject var readiness: Readiness
    @Environment(\.dynamicTypeSize) private var type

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
                Button { JITCoordinator.shared.showSetup = true } label: {
                    HStack(spacing: 8) {
                        if type.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 4) { title; badge }
                            Spacer(minLength: 0)
                        } else {
                            title
                            Spacer(minLength: 8)
                            badge
                        }
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.primary)
                .accessibilityValue(valueText)
            }
        }
    }

    private var title: some View { Text("Set Up Linux").fixedSize(horizontal: false, vertical: true) }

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
        case .ready: tag("Ready", "checkmark", .green)
        case .needsSetup: tag("Needs Setup", "exclamationmark.triangle.fill", .orange)
        case .checking: Text("Checking…").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .unsupported: EmptyView()
        }
    }

    /// The icon carries the colour; the words never break inside a word.
    private func tag(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label {
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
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

struct MemorySection: View {
    var body: some View {
        group("Memory", footer: Entitlements.increasedMemory ? nil : "Reinstall Tuxedo with extra memory to raise this limit.") {
            LabeledContent("Extra Memory", value: Entitlements.increasedMemory ? "On" : "Off")
            LabeledContent("Tuxedo's Limit", value: SizeText.reading(UInt64(max(Entitlements.memoryLimitAtLaunch, 0))))
            LabeledContent("Free for Tuxedo", value: SizeText.reading(UInt64(max(tux_available_memory(), 0))))
        }
    }
}

struct ExternalDisplaySection: View {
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

struct LookSection: View {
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
            Toggle(isOn: $matchScreenColors) { Captioned("Match Screen Colors", "Off uses the screen's own colors.") }
        }
    }

    private var options: some View {
        ForEach(DeskAppearance.allCases) { Text($0.title).tag($0) }
    }
}

struct PhoneMouseSection: View {
    @AppStorage(MouseScroll.swapKey) private var swapScrollAxes = false
    @AppStorage(PhonePointerLock.offKey) private var phoneLockOff = false

    var body: some View {
        group("Mouse") {
            Toggle(isOn: $swapScrollAxes) { Captioned("Swap Scroll Axes", "Applies at the next restart.") }
            Toggle(isOn: Binding(get: { !phoneLockOff }, set: { phoneLockOff = !$0 })) {
                Captioned("Capture an External Mouse", "Applies when Tuxedo next opens.")
            }
        }
    }
}

struct PadMouseSection: View {
    @AppStorage(HardwareMouse.speedKey) private var mouseSpeed = 1.0
    @AppStorage(HardwareMouse.reverseKey) private var reverseScrolling = false
    @AppStorage(HardwareMouse.scrollSpeedKey) private var scrollSpeed = 0.3
    @AppStorage(PhysicalMouseButtons.swapKey) private var swapMouseButtons = false
    @AppStorage(MouseScroll.swapKey) private var swapScrollAxes = false

    var body: some View {
        group("Mouse and Trackpad") {
            slider("Pointer Speed", "Applies when a machine next starts.", $mouseSpeed, 0.5...3,
                   value: String(format: "%.1f times normal", mouseSpeed))
            slider("Scroll Speed", nil, $scrollSpeed, 0.1...1.5, value: "\(Int(scrollSpeed / 1.5 * 100)) percent of the top speed")
            Toggle("Reverse Scrolling", isOn: $reverseScrolling)
            Toggle(isOn: $swapMouseButtons) { Captioned("Swap Right and Middle Buttons", "Applies at the next restart.") }
            Toggle(isOn: $swapScrollAxes) { Captioned("Swap Scroll Axes", "Applies at the next restart.") }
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

struct TrackpadSections: View {
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(VolumeClicks.modeKey) private var volumeMode = VolumeClicks.Mode.delayHold
    @AppStorage(VolumeClicks.swapKey) private var swapButtons = false
    @AppStorage(TrackpadFeel.hapticsKey) private var haptics = PadHaptics.Level.all
    @AppStorage(TrackpadFeel.motionKey) private var motionFeel = PadTuning.Motion().style

    private var inputFooter: String {
        if inputMode == .touchscreen { return "Tap to click, hold to drag, two-finger tap to right-click." }
        switch volumeMode {
        case .delayHold: return "Every click lasts about half a second."
        case .tapThenDrag: return "Clicks are shorter; a click comes before a hold."
        case .intercept: return "Keeps the camera on, which warms the \(Device.name)."
        }
    }

    var body: some View {
        group("Trackpad", footer: inputFooter) {
            Picker("Input Mode", selection: $inputMode) {
                Text("Touchscreen").tag(VolumeClicks.InputMode.touchscreen)
                Text("Volume Buttons").tag(VolumeClicks.InputMode.volumeButtons)
            }.adaptivePicker()
            if inputMode == .volumeButtons {
                Picker("Button Mode", selection: $volumeMode) {
                    Text("Delay Hold").tag(VolumeClicks.Mode.delayHold)
                    Text("Tap Then Drag").tag(VolumeClicks.Mode.tapThenDrag)
                    Text("Camera Intercept").tag(VolumeClicks.Mode.intercept)
                }.adaptivePicker()
                Toggle("Swap Buttons", isOn: $swapButtons)
            }
        }
        group(nil) {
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
}

struct KeyboardSection: View {
    @AppStorage(KeyboardFollow.storageKey) private var keyboardFollows = true
    @AppStorage(Sharing.PasteKeys.storageKey) private var pasteKeys = Sharing.PasteKeys.control.rawValue

    var body: some View {
        group("Keyboard", footer: "Older programs may still need the keyboard button.") {
            Toggle("Show the Keyboard When Linux Needs Text", isOn: $keyboardFollows)
            Picker("Paste With", selection: $pasteKeys) {
                Text("Ctrl+V").tag(Sharing.PasteKeys.control.rawValue)
                Text("Ctrl+Shift+V (terminals)").tag(Sharing.PasteKeys.controlShift.rawValue)
            }.adaptivePicker()
        }
    }
}
