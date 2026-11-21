// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct RootView: View {
    @ObservedObject var model: ScreenModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            ZStack {
                switch model.screen {
                case .pairing: PairingView(model: model)
                case .waiting: WaitingView(model: model)
                case .picture: PictureScreen(model: model)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { model.updateMetrics(points: geo.size, scale: displayScale) }
            .onChange(of: geo.size) { _, size in model.updateMetrics(points: size, scale: displayScale) }
        }
        .ignoresSafeArea()
        .background(model.screen == .picture ? Color.black : Desk.page)
    }
}

struct PairingView: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        VStack(spacing: 18) {
            switch model.pairingStage {
            case .list: list
            case let .connecting(phone): progress("Connecting to \(phone)")
            case let .code(code, phone): codeCard(code, phone: phone)
            case let .failed(message): failed(message)
            }
        }
        .padding(.horizontal, 24)
        .deskColumn()
        .frame(maxHeight: .infinity)
    }

    private var list: some View {
        VStack(spacing: 18) {
            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Desk.accentLight)
            Text("Pair with your iPhone").font(.system(size: 28, weight: .bold)).foregroundStyle(Desk.text)
            Text("Open Tuxedo on your iPhone and choose to pair a screen. Your iPhone then shows up here.")
                .font(.system(size: 16)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
            if model.phones.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for an iPhone").font(.system(size: 15)).foregroundStyle(Desk.dim)
                }
                .padding(.top, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.phones, id: \.deviceID) { phone in
                        Button { model.pair(with: phone) } label: {
                            HStack {
                                Text(phone.name).font(.system(size: 17, weight: .medium)).foregroundStyle(Desk.text)
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Desk.dim)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 15)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if phone.deviceID != model.phones.last?.deviceID { Rectangle().fill(Desk.hairline).frame(height: 0.5) }
                    }
                }
                .deskCard()
            }
            if !model.peers.isEmpty {
                Button("Back") { model.leavePairing() }.buttonStyle(DeskLinkStyle())
            }
        }
    }

    private func progress(_ text: String) -> some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(text).font(.system(size: 20, weight: .semibold)).foregroundStyle(Desk.text)
            Button("Cancel") { model.retryPairing() }.buttonStyle(DeskLinkStyle())
        }
    }

    private func codeCard(_ code: String, phone: String) -> some View {
        VStack(spacing: 18) {
            Text(Self.spaced(code))
                .font(.system(size: 76, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Desk.text)
                .accessibilityLabel("Code " + code.map(String.init).joined(separator: " "))
            Text("The same code must show on \(phone). If it does, accept it on the iPhone.")
                .font(.system(size: 17)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
            Button("Cancel") { model.retryPairing() }.buttonStyle(DeskLinkStyle())
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .deskCard(radius: 30)
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(Desk.bad)
            Text(message).font(.system(size: 17)).foregroundStyle(Desk.text).multilineTextAlignment(.center)
            Button("Try again") { model.retryPairing() }.buttonStyle(DeskButtonStyle())
        }
    }

    static func spaced(_ code: String) -> String {
        code.count == 6 ? code.prefix(3) + " " + code.suffix(3) : code
    }
}

struct WaitingView: View {
    @ObservedObject var model: ScreenModel

    private var title: String {
        if !model.autoConnect { return "Disconnected" }
        if model.peers.count == 1, let name = model.peers.first?.name, !name.isEmpty { return "Looking for \(name)" }
        return "Looking for your iPhone"
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "display")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Desk.accentLight)
            Text(title).font(.system(size: 28, weight: .bold)).foregroundStyle(Desk.text).multilineTextAlignment(.center)
            if model.autoConnect {
                Text("Open Tuxedo on your iPhone and start your machine. The picture comes here by itself.")
                    .font(.system(size: 16)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
                ProgressView().padding(.top, 4)
            } else {
                Button("Connect") { model.connectNow() }.buttonStyle(DeskButtonStyle()).padding(.top, 8)
            }
            BitratePicker(model: model).padding(16).deskCard().padding(.top, 8)
            DirectLinkSwitch().padding(16).deskCard()
            if !model.windowFillsScreen {
                Text(WindowHint.text).font(.system(size: 15)).foregroundStyle(Desk.dim).multilineTextAlignment(.center)
            }
            if model.showsCornerHint { CornerHintCard(model: model) }
            VStack(spacing: 2) {
                Button("Pair with another iPhone") { model.beginPairing() }.buttonStyle(DeskLinkStyle())
                forget
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 24)
        .deskColumn()
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var forget: some View {
        if model.peers.count > 1 {
            Menu {
                ForEach(model.peers, id: \.id) { peer in
                    Button(peer.name.isEmpty ? "This iPhone" : peer.name, role: .destructive) { model.forget(peer) }
                }
            } label: {
                Text("Forget an iPhone").font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.bad).padding(.vertical, 6)
            }
        } else if let peer = model.peers.first {
            Button("Forget this iPhone") { model.forget(peer) }.buttonStyle(DeskLinkStyle(tint: Desk.bad))
        }
    }
}

struct PictureScreen: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        ZStack {
            Color.black
            PictureRepresentable(model: model, videoSize: model.videoSize, phoneState: model.phoneState, showsDisconnect: model.showsDisconnect)
            switch model.phoneState {
            case .paused:
                Color.black.opacity(0.55).allowsHitTesting(false)
                note("Open Tuxedo on the iPhone")
            case .hidden:
                // No hit testing: the four-finger tap must still reach the touch surface to show Disconnect.
                Color.black.allowsHitTesting(false)
                note("Unlock Tuxedo on the iPhone")
            case .running, .stopped:
                EmptyView()
            }
            if !model.windowFillsScreen, model.phoneState == .running {
                VStack {
                    Spacer()
                    Text(WindowHint.text)
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
                        .padding(.horizontal, 22).padding(.vertical, 12)
                        .deskGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.bottom, 48)
                }
                .allowsHitTesting(false)
            }
            if model.showsDisconnect {
                VStack {
                    VStack(spacing: 14) {
                        BitratePicker(model: model)
                        Button { model.disconnect() } label: {
                            Text("Disconnect").font(.system(size: 18, weight: .semibold)).foregroundStyle(Desk.text)
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                        }
                        .deskGlass(in: Capsule())
                    }
                    .padding(18)
                    .frame(maxWidth: 520)
                    .deskGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .environment(\.colorScheme, .dark)
                    .padding(.top, 48)
                    .padding(.horizontal, 24)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.showsDisconnect)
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

/// Words for an owner whose window does not fill the screen.
enum WindowHint {
    static let text = "This window does not fill the screen. Tap its full screen button, so touches at the edges reach the picture."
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

/// "Picture quality": the video bitrate target. The same control on the waiting screen and in the panel over the picture.
struct BitratePicker: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Picture quality").font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text)
                Spacer()
                Text("\(model.bitrateMbit) Mbit/s").font(.system(size: 16, weight: .semibold)).monospacedDigit().foregroundStyle(Desk.dim)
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
    }
}

/// The Direct link switch: writes `link.p2p` on, or auto. For an iPhone that is not on the same Wi-Fi network.
struct DirectLinkSwitch: View {
    @AppStorage(LinkP2PMode.defaultsKey) private var mode = LinkP2PMode.auto.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { mode == LinkP2PMode.on.rawValue },
                                 set: { mode = $0 ? LinkP2PMode.on.rawValue : LinkP2PMode.auto.rawValue })) {
                Text("Direct link (no Wi-Fi network)").font(.system(size: 16, weight: .semibold)).foregroundStyle(Desk.text)
            }
            .tint(Desk.accent)
            Text("Turn on when the iPad and iPhone are not on the same Wi-Fi network. It can make the picture stutter on a Wi-Fi network.")
                .font(.system(size: 13)).foregroundStyle(Desk.dim)
        }
    }
}
