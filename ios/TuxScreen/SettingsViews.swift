// SPDX-License-Identifier: GPL-2.0-or-later
import AVKit
import SwiftUI

/// The settings as a card in the middle of the screen. A tap outside it, or Done, closes it. It sits over the Waiting screen and the picture.
struct SettingsModal: View {
    @ObservedObject var model: ScreenModel
    let available: CGSize

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .contentShape(Rectangle())
                .onTapGesture { model.closeSettings() }
                .accessibilityLabel("Close settings")
                .accessibilityAddTraits(.isButton)
            VStack(spacing: 0) {
                HStack {
                    Text("Settings").font(.system(size: 26, weight: .bold)).foregroundStyle(Desk.text)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Done") { model.closeSettings() }
                        .buttonStyle(DeskLinkStyle())
                        .accessibilityLabel("Done")
                }
                .padding(.horizontal, 22).padding(.vertical, 14)
                Divider()
                ScrollView {
                    SettingsContent(model: model)
                        .padding(18)
                }
            }
            .frame(maxWidth: 640)
            .frame(maxHeight: max(available.height - 80, 320))
            .background(Desk.page, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 30, y: 10)
            .padding(.horizontal, 24)
        }
        .environment(\.colorScheme, model.screen == .picture ? .dark : colorScheme)
    }

    @Environment(\.colorScheme) private var colorScheme
}

struct SettingsContent: View {
    @ObservedObject var model: ScreenModel

    private func bind<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> { Binding(get: get, set: set) }

    var body: some View {
        VStack(spacing: 18) {
            mouseAndKeyboard
            onScreenKeyboard
            picture
            sound
            link
        }
    }

    // MARK: sections

    private var mouseAndKeyboard: some View {
        SettingsSection(title: "Mouse and keyboard") {
            SettingsToggle(title: "Send mouse to the computer", detail: "Off leaves the mouse to iPadOS.",
                           isOn: bind({ model.settings.sendMouse }, { model.setSendMouse($0) }))
            SettingsDivider()
            VStack(spacing: 6) {
                HStack {
                    Text("Pointer speed").settingTitle()
                    Spacer()
                    Text(String(format: "%.2fx", model.settings.pointerSpeed)).settingValue()
                }
                Slider(value: bind({ Double(model.settings.pointerSpeed) }, { model.setPointerSpeed(Float($0)) }),
                       in: Double(PointerSpeed.range.lowerBound)...Double(PointerSpeed.range.upperBound), step: 0.05)
                    .tint(Desk.accent)
                    .accessibilityLabel("Pointer speed")
                    .accessibilityValue(String(format: "%.2f times", model.settings.pointerSpeed))
            }
            SettingsDivider()
            SettingsChoice(title: "Scroll direction", selection: bind({ model.settings.scrollDirection }, { model.setScrollDirection($0) }),
                           options: ScrollDirectionChoice.allCases.map { ($0, $0.title) })
            SettingsDivider()
            SettingsToggle(title: "Swap scroll axes", detail: nil, isOn: bind({ model.settings.swapScrollAxes }, { model.setSwapScrollAxes($0) }))
            SettingsDivider()
            SettingsToggle(title: "Send keyboard to the computer", detail: nil,
                           isOn: bind({ model.settings.sendKeyboard }, { model.setSendKeyboard($0) }))
        }
    }

    private var onScreenKeyboard: some View {
        SettingsSection(title: "On-screen keyboard") {
            SettingsChoice(title: "Show keyboard on", selection: bind({ model.settings.keyboardWish }, { model.setKeyboardWish($0) }),
                           options: [(KeyboardPlacement.Wish.phone, "iPhone"), (KeyboardPlacement.Wish.pad, "This iPad")])
            SettingsDivider()
            SettingsToggle(title: "Hide when a hardware keyboard is connected", detail: nil,
                           isOn: bind({ model.settings.hideKeyboardWithHardware }, { model.setHideKeyboardWithHardware($0) }))
        }
    }

    private var picture: some View {
        SettingsSection(title: "Picture") {
            VStack(spacing: 10) {
                HStack {
                    Text("Picture quality").settingTitle()
                    Spacer()
                    Text("\(model.bitrateMbit) Mbit/s").settingValue()
                }
                HStack(spacing: 6) {
                    ForEach(BitrateChoice.choices, id: \.self) { mbit in
                        let selected = mbit == model.bitrateMbit
                        Button { model.setBitrate(mbit: mbit) } label: {
                            VStack(spacing: 0) {
                                Text("\(mbit)").font(.system(size: 20, weight: .bold)).monospacedDigit()
                                Text("Mbit/s").font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(selected ? Color.white : Desk.text)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selected ? Desk.accent : Desk.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(mbit) megabits per second")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            SettingsDivider()
            SettingsChoice(title: "Resolution", selection: bind({ model.settings.resolution }, { model.setResolution($0) }),
                           options: ResolutionChoice.allCases.map { ($0, $0.title) })
            SettingsDivider()
            VStack(spacing: 6) {
                SettingsChoice(title: "Scale", selection: bind({ model.effectiveGuestScale }, { model.setGuestScale($0) }),
                               options: GuestScaleChoice.choices.map { ($0, $0 == $0.rounded() ? "\(Int($0))x" : "\($0)x") })
                HStack {
                    Text(model.settings.guestScale == nil ? "Automatic: the size of the screen decides." : "Chosen by you.")
                        .font(.system(size: 13)).foregroundStyle(Desk.dim)
                    Spacer()
                    if model.settings.guestScale != nil {
                        Button("Use automatic") { model.setGuestScale(nil) }
                            .buttonStyle(DeskLinkStyle())
                            .font(.system(size: 13))
                            .accessibilityLabel("Use automatic scale")
                    }
                }
            }
            SettingsDivider()
            SettingsToggle(title: "Sharper colour", detail: "Uses 4:2:2 colour. Goes back to standard colour if this iPad cannot decode it.",
                           isOn: bind({ model.settings.chroma422 }, { model.setChroma422($0) }))
        }
    }

    private var sound: some View {
        SettingsSection(title: "Sound") {
            SettingsToggle(title: "Sound", detail: nil, isOn: bind({ model.settings.soundOn }, { model.setSoundOn($0) }))
            SettingsDivider()
            VStack(spacing: 6) {
                HStack {
                    Text("Volume").settingTitle()
                    Spacer()
                    Text("\(Int((model.settings.volume * 100).rounded())) %").settingValue()
                }
                Slider(value: bind({ Double(model.settings.volume) }, { model.setVolume(Float($0)) }), in: 0...1)
                    .tint(Desk.accent)
                    .disabled(!model.settings.soundOn)
                    .accessibilityLabel("Volume")
                    .accessibilityValue("\(Int((model.settings.volume * 100).rounded())) percent")
            }
            SettingsDivider()
            HStack {
                Text("AirPlay and other speakers").settingTitle()
                Spacer()
                RoutePicker().frame(width: 44, height: 44)
            }
        }
    }

    private var link: some View {
        SettingsSection(title: "Link") {
            ForEach(model.linkStatus.lines, id: \.title) { line in
                HStack {
                    Text(line.title).font(.system(size: 16)).foregroundStyle(Desk.text)
                    Spacer()
                    Text(line.value).settingValue()
                }
                .accessibilityElement(children: .combine)
            }
            SettingsDivider()
            Button { model.disconnect() } label: {
                Text("Disconnect").font(.system(size: 18, weight: .semibold)).foregroundStyle(Desk.bad)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .background(Desk.raised, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Disconnect")
            Text("To remove a paired iPhone, use the system Settings app.")
                .font(.system(size: 13)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: pieces

private extension Text {
    func settingTitle() -> some View { font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text) }
    func settingValue() -> some View { font(.system(size: 16, weight: .semibold)).monospacedDigit().foregroundStyle(Desk.dim) }
}

/// A group of settings with a plain title.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 20, weight: .bold)).foregroundStyle(Desk.text)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            VStack(spacing: 12) { content }
                .padding(16)
                .deskCard()
        }
    }
}

struct SettingsDivider: View {
    var body: some View { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
}

struct SettingsToggle: View {
    let title: String
    let detail: String?
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text)
                if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(Desk.dim) }
            }
        }
        .tint(Desk.accent)
        .accessibilityLabel(title)
    }
}

/// A title over a segmented choice.
struct SettingsChoice<T: Hashable>: View {
    let title: String
    @Binding var selection: T
    let options: [(T, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text)
            Picker(title, selection: $selection) {
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel(title)
        }
    }
}

/// The system's route button: AirPlay and other speakers.
struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = UIColor(Desk.accentLight)
        v.activeTintColor = UIColor(Desk.accent)
        v.prioritizesVideoDevices = false
        v.isAccessibilityElement = true
        v.accessibilityLabel = "AirPlay and other speakers"
        return v
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
