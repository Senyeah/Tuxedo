// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
#if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
import WiFiAware
import DeviceDiscoveryUI
#endif

struct RootView: View {
    @ObservedObject var model: ScreenModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            ZStack {
                switch model.screen {
                case .waiting: WaitingView(model: model)
                case .picture:
                    if model.target == .externalDisplay {
                        RelayScreen(model: model, safe: geo.safeAreaInsets)
                    } else {
                        PictureScreen(model: model, safe: geo.safeAreaInsets)
                    }
                }
            }
            .sheet(isPresented: Binding(get: { model.settingsOpen }, set: { if !$0 { model.closeSettings() } })) {
                SettingsSheet(model: model)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { model.updateMetrics(points: geo.size, scale: displayScale) }
            .onChange(of: geo.size) { _, size in model.updateMetrics(points: size, scale: displayScale) }
        }
        .ignoresSafeArea()
        .background(model.screen == .picture ? Color.black : Desk.page)
    }
}

struct WaitingView: View {
    @ObservedObject var model: ScreenModel

    private var names: [String] {
        model.aware.supported ? model.awareDevices.compactMap { $0.name } : model.peers.map { $0.name }
    }
    private var pairedCount: Int { model.aware.supported ? model.awareDevices.count : model.peers.count }
    private var needsPairing: Bool { model.aware.supported && pairedCount == 0 }

    private var title: String {
        if !model.autoConnect { return "Disconnected" }
        if needsPairing { return "Pair with your iPhone" }
        if pairedCount == 1, let name = names.first, !name.isEmpty { return "Looking for \(name)" }
        return "Looking for your iPhone"
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "display")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Desk.accentLight)
            Text(title).font(.system(size: 28, weight: .bold)).foregroundStyle(Desk.text).multilineTextAlignment(.center)
            if needsPairing {
                Text("Open Tuxedo on your iPhone, go to Settings, then iPad screens, and choose Pair an iPad. Then choose Pair with iPhone here.")
                    .font(.system(size: 16)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                PairWithPhoneButton(model: model, prominent: true).padding(.top, 8)
            } else if model.autoConnect {
                Text("Open Tuxedo on your iPhone and start your machine. The picture comes here by itself.")
                    .font(.system(size: 16)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                ProgressView().padding(.top, 4)
            } else {
                Button("Connect") { model.connectNow() }.buttonStyle(DeskButtonStyle()).padding(.top, 8)
            }
            Button("Settings") { model.openSettings() }
                .buttonStyle(DeskLinkStyle())
                .accessibilityLabel("Settings")
            if model.showsCornerHint { CornerHintCard(model: model) }
            VStack(spacing: 2) {
                if model.aware.supported {
                    if !needsPairing { PairWithPhoneButton(model: model, prominent: false) }
                    Text("To remove a paired iPhone, use the system Settings app.")
                        .font(.system(size: 13)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                } else {
                    Text("This iPad cannot use Wi-Fi Aware, so it cannot pair with an iPhone.")
                        .font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                }
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 24)
        .deskColumn()
        .frame(maxHeight: .infinity)
    }
}

/// "Pair with iPhone": the system shows the list of iPhones, and the PIN typed here is the one the iPhone shows.
struct PairWithPhoneButton: View {
    @ObservedObject var model: ScreenModel
    let prominent: Bool

    var body: some View {
        #if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
        if #available(iOS 26.0, *), let service = WASubscribableService.allServices[LinkAware.serviceName] {
            let provider: WASubscriberBrowser = .wifiAware(.connecting(to: .userSpecifiedDevices, from: service))
            DevicePicker(provider, onSelect: { endpoint in
                model.awarePicked(AwareEndpoint(deviceID: endpoint.device.id, name: endpoint.device.name ?? endpoint.device.pairingInfo?.pairingName, raw: endpoint))
            }, label: {
                if prominent {
                    Text("Pair with iPhone")
                        .font(.system(size: 19, weight: .bold)).foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity).frame(height: 58)
                        .background(Desk.accent, in: Capsule())
                } else {
                    Text("Pair with another iPhone")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.accentLight).padding(.vertical, 6)
                }
            }, fallback: {
                Text("This iPad cannot pair with an iPhone.").font(.system(size: 15)).foregroundStyle(Desk.dim)
            })
        }
        #endif
    }
}

struct PictureScreen: View {
    @ObservedObject var model: ScreenModel
    let safe: EdgeInsets

    var body: some View {
        ZStack {
            Color.black
            PictureRepresentable(model: model, videoSize: model.videoSize, phoneState: model.phoneState, controlsVisible: model.controlsVisible,
                                 settingsOpen: model.settingsOpen, sendsMouse: model.settings.sendMouse, keyboardOpen: model.padKeyboardOpen)
            switch model.phoneState {
            case .paused:
                Color.black.opacity(0.55).allowsHitTesting(false)
                note("Open Tuxedo on the iPhone")
            case .hidden:
                // No hit testing: the four-finger tap must still reach the touch surface to show the cog.
                Color.black.allowsHitTesting(false)
                note("Unlock Tuxedo on the iPhone")
            case .running, .stopped:
                EmptyView()
            }
            if model.controlsVisible && !model.settingsOpen {
                // Only the buttons take touches: the rest of the picture still goes to the guest.
                ControlButtons(model: model, safe: safe)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.controlsVisible)
        .persistentSystemOverlays(.hidden)
        .statusBarHidden(true)
        .defersSystemGestures(on: .all)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 26).padding(.vertical, 14)
            .deskGlass(in: Capsule())
            .allowsHitTesting(false)
    }
}

/// The cog and the keyboard button, at the bottom right.
struct ControlButtons: View {
    @ObservedObject var model: ScreenModel
    let safe: EdgeInsets

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 14) {
                Spacer()
                if model.settings.keyboardWish == .pad {
                    ControlButton(symbol: model.padKeyboardOpen ? "keyboard.chevron.compact.down" : "keyboard", label: "Keyboard") { model.toggleKeyboard() }
                }
                ControlButton(symbol: "gearshape.fill", label: "Settings") { model.openSettings() }
            }
            .padding(.trailing, max(safe.trailing, 0) + 24)
            .padding(.bottom, max(safe.bottom, 0) + 24)
        }
        .transition(.opacity)
    }
}

/// This iPad's screen while the picture is on a display: a trackpad, a short line, and the buttons for a few seconds.
struct RelayScreen: View {
    @ObservedObject var model: ScreenModel
    let safe: EdgeInsets

    var body: some View {
        ZStack {
            Color(TrackpadUIView.ground)
            TrackpadRepresentable(model: model, settingsOpen: model.settingsOpen, sendsMouse: model.settings.sendMouse, keyboardOpen: model.padKeyboardOpen)
            Text("The picture is on the display. Use this screen as a trackpad.")
                .font(.system(size: 17))
                .foregroundStyle(Desk.dim)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
                .allowsHitTesting(false)
            if model.controlsVisible && !model.settingsOpen {
                ControlButtons(model: model, safe: safe)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.controlsVisible)
        .persistentSystemOverlays(.hidden)
        .statusBarHidden(true)
        .defersSystemGestures(on: .all)
    }
}

/// Words for corner touches: the iPadOS windowing mode may take them. Not confirmed by Apple's documentation.
enum CornerHint {
    static let dismissedKey = "screen.cornerHintDismissed"
    static let text = "If touches in the screen corners do not work, set iPadOS to Full Screen Apps. Open Settings, then Multitasking & Gestures, then choose Full Screen Apps."
}

struct CornerHintCard: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        VStack(spacing: 8) {
            Text(CornerHint.text).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
            Button("Don't show again") { model.dismissCornerHint() }.buttonStyle(DeskLinkStyle())
        }
        .padding(16)
        .deskCard()
    }
}

/// A round glass button over the picture.
struct ControlButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 58, height: 58)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .deskGlass(in: Circle(), interactive: true)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(label)
    }
}
