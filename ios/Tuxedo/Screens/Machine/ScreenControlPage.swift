// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Touch or pointer, the size of Linux's screen, and how it shows on this phone.
struct ScreenControlPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @AppStorage("tux.display.brightness") private var brightness = 1.0
    @AppStorage(Sharing.PasteKeys.storageKey) private var pasteKeys = Sharing.PasteKeys.control.rawValue

    /// What a Linux machine can pick on a phone, and on an iPad.
    private enum Size: Hashable { case phone, external, qhd, fhd, performance, fit, wide }

    private var held: Bool { owner.core.machine == id && owner.phase != .off }

    var body: some View {
        if let m = c.machine(id) { page(m) }
    }

    private func page(_ m: VirtualMachine) -> some View {
        List {
            controlSection(m)
            sizeSection(m)
            viewSection(m)
            if held, !owner.consoleShown {
                Section {
                    LabeledContent("Clipboard", value: owner.helperRunning ? "On" : "Not running")
                    Picker("Paste With", selection: $pasteKeys) {
                        Text("Ctrl+V").tag(Sharing.PasteKeys.control.rawValue)
                        Text("Ctrl+Shift+V").tag(Sharing.PasteKeys.controlShift.rawValue)
                    }
                } footer: {
                    Text(owner.helperRunning ? "Copy in Linux to copy on this \(Device.name)."
                         : "The clipboard needs a Linux desktop. Without it, Paste types the text.")
                }
            }
            if held { ScreenLinkDetails(link: owner.screenLink) }
        }
        .listStyle(.insetGrouped)
        .pageColumn()
        .pageTitle("Screen and Control")
    }

    private func controlSection(_ m: VirtualMachine) -> some View {
        Section {
            Picker("Control Linux With", selection: Binding(get: { m.usesTouch }, set: { v in PageEdit.machine(id) { $0.touchInput = v } })) {
                Text("Touch").tag(true)
                Text("Pointer").tag(false)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            Text(m.usesTouch ? "Tap where you want to click. Hold for a right click." : "Slide to move the pointer. Tap to click.")
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("Control Linux With")
        }
    }

    // MARK: Size

    private func choice(_ m: VirtualMachine) -> Size? {
        if Device.isPad {
            if m.screenFollowsExternal == true { return .external }
            if m.screen.width == Device.performanceScreen.width, m.screen.height == Device.performanceScreen.height { return .performance }
            if m.screen.width == 1920, m.screen.height == 1080, Device.fittingScreen.height != 1080 { return .wide }
            return .fit
        }
        if m.screenWidth == nil { return m.screenFollowsExternal == true ? .external : .phone }
        switch PixelSize(width: m.screenWidth ?? 0, height: m.screenHeight ?? 0) {
        case ScreenPreset.qhd: return .qhd
        case ScreenPreset.fhd: return .fhd
        default: return nil
        }
    }

    private var sizes: [ChoiceRows<Size>.Item] {
        guard Device.isPad else {
            return [.init(value: .phone, title: "This \(Device.name)"), .init(value: .external, title: "External Display"),
                    .init(value: .qhd, title: "2560 × 1440"), .init(value: .fhd, title: "1920 × 1080")]
        }
        var items: [ChoiceRows<Size>.Item] = [.init(value: .performance, title: "Performance"), .init(value: .fit, title: "Fit This \(Device.name)")]
        if Device.fittingScreen.height != 1080 { items.append(.init(value: .wide, title: "16:9")) }
        items.append(.init(value: .external, title: "External Display"))
        return items
    }

    private func pick(_ size: Size) {
        PageEdit.machine(id) { m in
            m.screenFollowsExternal = size == .external ? true : nil
            switch size {
            case .phone, .external: (m.screenWidth, m.screenHeight) = (nil, nil)
            case .qhd: (m.screenWidth, m.screenHeight) = (ScreenPreset.qhd.width, ScreenPreset.qhd.height)
            case .fhd, .wide: (m.screenWidth, m.screenHeight) = (ScreenPreset.fhd.width, ScreenPreset.fhd.height)
            case .performance: (m.screenWidth, m.screenHeight) = Device.performanceScreen
            case .fit: (m.screenWidth, m.screenHeight) = Device.fittingScreen
            }
        }
    }

    private func sizeNote(_ m: VirtualMachine) -> String {
        let remembered = m.lastExternalScreen.map { "\($0.width) × \($0.height) when last connected" }
        if Device.isPad {
            let size = "\(m.screen.width) × \(m.screen.height)."
            let external = choice(m) == .external ? remembered.map { " The display was \($0)." } ?? " Connect a display once to save its size." : ""
            let about = choice(m) == .performance ? " About 30% fewer pixels." : ""
            return size + external + about + " Applies at the next start."
        }
        switch choice(m) {
        case .phone?: return "A connected display always takes over."
        case .external?: return remembered.map { "The display's size, \($0)." } ?? "Connect a display once to save its size."
        default: return "\(m.screen.width) × \(m.screen.height), whatever screen is connected."
        }
    }

    private func sizeSection(_ m: VirtualMachine) -> some View {
        let locked = ConfigPolicy.availability(.screenChoice, c.lockContext(m, state: c.state(of: m))) == .locked
        return Section {
            ChoiceRows(items: sizes, selected: choice(m), pick: pick).disabled(locked)
        } header: {
            Text("Size")
        } footer: {
            Text(locked ? MachineText.lockedSetting : sizeNote(m))
        }
    }

    // MARK: View

    private func viewSection(_ m: VirtualMachine) -> some View {
        Section {
            if m.followsPhoneScreen {
                let scale = TextScale.clamped(m.textScale)
                let i = TextScale.choices.firstIndex(of: scale) ?? 0
                SettingRow(title: "Text Size in Linux") {
                    ValueStepper(label: "Text Size in Linux", value: PageText.zoom(scale), canLower: i > 0, canRaise: i < TextScale.choices.count - 1,
                                 lower: { setScale(TextScale.choices[i - 1]) }, raise: { setScale(TextScale.choices[i + 1]) })
                }
            }
            if held {
                let levels = SessionGeometry.zoomLevels
                let z = levels.lastIndex { $0 <= owner.zoom + 0.01 } ?? 0
                SettingRow(title: "Zoom") {
                    ValueStepper(label: "Zoom", value: PageText.zoom(owner.zoom), canLower: z > 0, canRaise: z < levels.count - 1,
                                 lower: { owner.zoom = levels[z - 1] }, raise: { owner.zoom = levels[z + 1] })
                }
            }
            if !Device.isPad, choice(m) == .phone {
                SwitchRow(title: "Use the Whole Screen", subtitle: "Goes under the camera and the corners",
                          on: Binding(get: { m.wholeScreen == true }, set: { v in PageEdit.machine(id) { $0.wholeScreen = v ? true : nil } }))
            }
            VStack(alignment: .leading) {
                Text("Brightness")
                Slider(value: $brightness, in: 0.4...1) { Text("Brightness") }
                    .accessibilityValue(PageText.zoom(brightness))
            }
        }
    }

    private func setScale(_ s: Double) { PageEdit.machine(id) { $0.textScale = s } }
}
