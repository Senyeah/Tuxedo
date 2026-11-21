// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The iPads this phone can show a screen on. Shared by Settings and every session's ScreenLink. Main thread only.
/// The system pairs a device (Wi-Fi Aware). The fallback link has its own key for each iPad, handed over on the first Wi-Fi Aware link.
@MainActor
final class ScreenPeers: ObservableObject {
    /// iPads with a fallback key.
    @Published private(set) var peers: [LinkPeer]
    /// The devices the system paired with this iPhone. Empty until the first reading.
    @Published private(set) var awareDevices: [AwareDevice] = []
    @Published private(set) var aware: AwareStatus

    let store: LinkKeyStoring
    let deviceName: String
    /// False in tests: no Bonjour, a port to dial.
    let advertise: Bool
    private var stopWatch: (() -> Void)?

    init(store: LinkKeyStoring, deviceName: String, advertise: Bool = true) {
        self.store = store
        self.deviceName = deviceName
        self.advertise = advertise
        peers = store.peers()
        aware = LinkAware.status(.publish)
        LinkLog.log("aware capability supported=\(aware.supported) (\(aware.reason)) fallbackKeys=\(peers.count)")
        stopWatch = LinkAware.watchDevices(.publish, onChange: { [weak self] list in
            MainActor.assumeIsolated { self?.devicesChanged(list) }
        }, onError: { why in
            LinkLog.log("aware paired devices FAILED error=\(why)")
        })
    }

    #if canImport(UIKit)
    static let shared = ScreenPeers(store: KeychainLinkKeyStore(), deviceName: UIDevice.current.name)
    #endif

    var localDeviceID: String { store.localDeviceID() }

    func key(for peerID: String) -> Data? { store.key(peerID: peerID) }

    /// Reads the store again, after something else changed it.
    func reload() { peers = store.peers() }

    func forget(_ peer: LinkPeer) {
        store.forget(peerID: peer.id)
        peers = store.peers()
    }

    /// How many iPads can link now: the paired devices, or with no Wi-Fi Aware (or the network link forced) the fallback keys.
    func pairedCount(override: LinkTransportOverride) -> Int {
        aware.supported && override != .network ? awareDevices.count : peers.count
    }

    private func devicesChanged(_ list: [AwareDevice]) {
        let names = list.map { "\($0.name ?? "unnamed")/\($0.id)" }
        LinkLog.log("aware paired devices count=\(list.count) \(names)")
        awareDevices = list
        // No pairing left: the fallback keys go too. The next Wi-Fi Aware link hands them over again.
        if list.isEmpty, !peers.isEmpty {
            LinkLog.log("aware no paired device: fallback keys removed (\(peers.count))")
            for p in peers { store.forget(peerID: p.id) }
            peers = store.peers()
        }
    }

    /// The first Wi-Fi Aware link to an iPad: its identity came in, and the key goes back.
    func answerIdentity(_ m: LinkMessage) -> (reply: LinkMessage, peer: LinkPeer, madeKey: Bool)? {
        guard let a = LinkKeyExchange.phoneAnswer(to: m, store: store, phoneName: deviceName) else { return nil }
        peers = store.peers()
        return a
    }
}
