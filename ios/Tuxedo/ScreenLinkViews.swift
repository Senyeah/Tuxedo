// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// SessionView's one hook: starts the link when the session appears and follows the machine's state.
struct ScreenLinkHooks: ViewModifier {
    @ObservedObject var link: ScreenLink
    let display: DisplayRouter
    let state: Int32

    func body(content: Content) -> some View {
        content
            .onAppear {
                link.attach(display: display)
                link.machineState(state)
            }
            .onChange(of: state) { _, new in link.machineState(new) }
            .onDisappear { link.end() }
    }
}

/// The Direct link switch: writes `link.p2p` on, or auto. For an iPad that is not on the same Wi-Fi network.
struct DirectLinkToggle: View {
    @AppStorage(LinkP2PMode.defaultsKey) private var mode = LinkP2PMode.auto.rawValue

    var body: some View {
        Toggle("Direct link (no Wi-Fi network)", isOn: Binding(
            get: { mode == LinkP2PMode.on.rawValue },
            set: { mode = $0 ? LinkP2PMode.on.rawValue : LinkP2PMode.auto.rawValue }))
        Text("Turn on when the iPhone and iPad are not on the same Wi-Fi network. It can make the picture stutter on a Wi-Fi network.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

/// Details in a session: which iPad has the picture, and the way to send it back to the iPad after taking it.
struct ScreenLinkDetails: View {
    @ObservedObject var link: ScreenLink
    @ObservedObject private var peers = ScreenPeers.shared

    var body: some View {
        Section("iPad screen") {
            if let name = link.screenName {
                LabeledContent("Showing on", value: name)
            }
            if link.tool != nil {
                Button(link.toolLabel) { link.toggleTakeBack() }
            }
            if link.tool == nil && link.screenName == nil {
                Text(peers.peers.isEmpty
                     ? "No iPad is paired. Pair one in Settings, under iPad screens."
                     : "Open Tuxedo Screen on a paired iPad to show this machine there.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            DirectLinkToggle()
        }
    }
}

/// Settings, iPad screens: the paired iPads and pairing a new one.
struct IPadScreensSection: View {
    @ObservedObject private var peers = ScreenPeers.shared
    @State private var pairing = false
    @State private var forgetting: LinkPeer?

    var body: some View {
        Section("iPad screens") {
            ForEach(peers.peers, id: \.id) { peer in
                HStack {
                    Text(peer.name)
                    Spacer()
                    Button("Forget", role: .destructive) { forgetting = peer }
                        .buttonStyle(.borderless)
                }
            }
            Button("Pair an iPad") { pairing = true }
            DirectLinkToggle()
            Text(peers.peers.isEmpty
                 ? "Tuxedo Screen on an iPad can show a running machine and send its touch, mouse and keyboard input back. Pair the iPad once."
                 : "A paired iPad shows a running machine when Tuxedo Screen opens on it.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .listRowBackground(Desk.card)
        .confirmationDialog("Forget \(forgetting?.name ?? "this iPad")?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
                            titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                if let p = forgetting { peers.forget(p) }
                forgetting = nil
            }
        } message: {
            Text("It can show a machine again only after it is paired again.")
        }
        .sheet(isPresented: $pairing, onDismiss: { peers.cancelPairing() }) {
            PairIPadView(peers: peers, close: { pairing = false })
        }
    }
}

/// Waiting for the iPad, then its code, then the owner's answer.
struct PairIPadView: View {
    @ObservedObject var peers: ScreenPeers
    let close: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                switch peers.pairing {
                case .idle, .waiting:
                    ProgressView()
                    Text("Open Tuxedo Screen on the iPad and choose this iPhone.")
                        .multilineTextAlignment(.center)
                case let .code(code, screen):
                    Text(code.prefix(3) + " " + code.suffix(3))
                        .font(.system(size: 48, weight: .semibold, design: .monospaced))
                        .accessibilityLabel(code.map(String.init).joined(separator: " "))
                    Text("\(screen) must show the same code. Pair only if it does.")
                        .multilineTextAlignment(.center)
                    Button("Pair") { peers.decide(accept: true) }
                        .buttonStyle(.borderedProminent)
                case let .failed(message):
                    Text(message).multilineTextAlignment(.center)
                    Button("Try again") { peers.startPairing() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Desk.page)
            .navigationTitle("Pair an iPad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        peers.cancelPairing()
                        close()
                    }
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear { peers.startPairing() }
        .onChange(of: peers.pairing) { _, new in
            if new == .idle { close() } // the run ended: the iPad is paired, or the owner said no
        }
    }
}
