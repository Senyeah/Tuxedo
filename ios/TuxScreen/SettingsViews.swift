// SPDX-License-Identifier: GPL-2.0-or-later
import AVKit
import SwiftUI

/// The settings as a system sheet: the system gives it the glass, the title bar and the grouped rows.
struct SettingsSheet: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        NavigationStack {
            Form {
                mouseAndKeyboard
                onScreenKeyboard
                picture
                sound
                link
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { model.closeSettings() }
                }
            }
        }
        .tint(Desk.accent)
    }

    private func bind<T>(_ get: @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> { Binding(get: get, set: set) }

    // MARK: sections

    private var mouseAndKeyboard: some View {
        Section {
            Toggle(isOn: bind({ model.settings.sendMouse }, { model.setSendMouse($0) })) {
                Label("Send mouse to the computer", systemImage: "computermouse")
            }
            LabeledContent {
                Slider(value: bind({ Double(model.settings.pointerSpeed) }, { model.setPointerSpeed(Float($0)) }),
                       in: Double(PointerSpeed.range.lowerBound)...Double(PointerSpeed.range.upperBound)) {
                    Text("Pointer speed")
                } minimumValueLabel: {
                    Image(systemName: "tortoise").foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Image(systemName: "hare").foregroundStyle(.secondary)
                }
                .frame(maxWidth: 300)
                .accessibilityValue(String(format: "%.2f times", model.settings.pointerSpeed))
            } label: {
                Label("Pointer speed", systemImage: "cursorarrow.motionlines")
            }
            .disabled(!model.settings.sendMouse)
            Picker(selection: bind({ model.settings.scrollDirection }, { model.setScrollDirection($0) })) {
                ForEach(ScrollDirectionChoice.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
                Label("Scroll direction", systemImage: "arrow.up.arrow.down")
            }
            Toggle(isOn: bind({ model.settings.swapScrollAxes }, { model.setSwapScrollAxes($0) })) {
                Label("Swap scroll axes", systemImage: "arrow.left.arrow.right")
            }
            Toggle(isOn: bind({ model.settings.sendKeyboard }, { model.setSendKeyboard($0) })) {
                Label("Send keyboard to the computer", systemImage: "keyboard")
            }
        } header: {
            Text("Mouse and keyboard")
        } footer: {
            Text("When the mouse is not sent, iPadOS keeps it.")
        }
    }

    private var onScreenKeyboard: some View {
        Section("On-screen keyboard") {
            Picker(selection: bind({ model.settings.keyboardWish }, { model.setKeyboardWish($0) })) {
                Text("iPhone").tag(KeyboardPlacement.Wish.phone)
                Text("This iPad").tag(KeyboardPlacement.Wish.pad)
            } label: {
                Label("Show keyboard on", systemImage: "keyboard.badge.ellipsis")
            }
            Toggle(isOn: bind({ model.settings.hideKeyboardWithHardware }, { model.setHideKeyboardWithHardware($0) })) {
                Label("Hide with a hardware keyboard", systemImage: "keyboard.chevron.compact.down")
            }
        }
    }

    private var picture: some View {
        Section {
            Picker(selection: bind({ model.bitrateMbit }, { model.setBitrate(mbit: $0) })) {
                ForEach(BitrateChoice.choices, id: \.self) { Text("\($0) Mbit/s").tag($0) }
            } label: {
                Label("Picture quality", systemImage: "dial.medium")
            }
            LabeledContent {
                Text(model.targetText)
            } label: {
                Label("Showing on", systemImage: model.target == .externalDisplay ? "display" : "ipad")
            }
            Picker(selection: bind({ model.settings.resolution(for: model.target) }, { model.setResolution($0) })) {
                ForEach(ResolutionChoice.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
                Label("Resolution", systemImage: "rectangle.dashed")
            }
            Picker(selection: bind({ model.settings.guestScale(for: model.target) }, { model.setGuestScale($0) })) {
                Text("Automatic (\(Self.scaleText(model.effectiveGuestScale)))").tag(Double?.none)
                ForEach(GuestScaleChoice.choices, id: \.self) { Text(Self.scaleText($0)).tag(Double?.some($0)) }
            } label: {
                Label("Scale", systemImage: "textformat.size")
            }
            Toggle(isOn: bind({ model.settings.chroma422 }, { model.setChroma422($0) })) {
                Label("Sharper colour", systemImage: "paintpalette")
            }
        } header: {
            Text("Picture")
        } footer: {
            Text("Resolution and Scale are for where the picture is now. This iPad and a display each keep their own.\nSharper colour uses 4:2:2 colour. It goes back to standard colour if this iPad cannot decode it.")
        }
    }

    private var sound: some View {
        Section("Sound") {
            Toggle(isOn: bind({ model.settings.soundOn }, { model.setSoundOn($0) })) {
                Label("Sound", systemImage: "speaker.wave.2")
            }
            Slider(value: bind({ Double(model.settings.volume) }, { model.setVolume(Float($0)) }), in: 0...1) {
                Text("Volume")
            } minimumValueLabel: {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
            } maximumValueLabel: {
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
            }
            .disabled(!model.settings.soundOn)
            .accessibilityValue("\(Int((model.settings.volume * 100).rounded())) percent")
            LabeledContent {
                RoutePicker().frame(width: 36, height: 36)
            } label: {
                Label("AirPlay and other speakers", systemImage: "airplay.audio")
            }
            playSoundOn
        }
    }

    /// The guest's outputs, as its own sound settings list them. The choice makes the guest change; the panel shows what the guest says.
    @ViewBuilder private var playSoundOn: some View {
        let panel = SoundRoutePolicy.panel(model.soundDevices)
        Picker(selection: Binding<SoundDevice?>(get: { panel.selected }, set: { if let d = $0 { model.chooseSound(d) } })) {
            if panel.selected == nil { Text("Not chosen").tag(SoundDevice?.none) }
            ForEach(panel.options, id: \.self) { Text($0.title).tag(Optional($0)) }
        } label: {
            Label("Play sound on", systemImage: "hifispeaker")
        }
        .disabled(!panel.enabled)
        if let note = panel.note {
            Text(note).font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var link: some View {
        Section("Link") {
            ForEach(model.linkStatus.lines, id: \.title) { line in
                LabeledContent(line.title, value: line.value).monospacedDigit()
            }
        }
        Section {
            Button("Disconnect", role: .destructive) { model.disconnect() }
                .frame(maxWidth: .infinity)
        } footer: {
            Text("To remove a paired iPhone, use the system Settings app.")
        }
    }

    private static func scaleText(_ v: Double) -> String { v == v.rounded() ? "\(Int(v))x" : "\(v)x" }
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
