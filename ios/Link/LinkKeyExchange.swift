// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Security

/// The key of the fallback link, handed over on the first Wi-Fi Aware link. Pure steps on a key store, with no network.
/// The iPad names itself. The phone answers with the key it holds for that iPad, or makes one. Both keep it under the other's device ID.
enum LinkKeyExchange {
    static func randomKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: LinkMessage.fallbackKeyBytes)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "no random bytes")
        return Data(bytes)
    }

    static func cleanName(_ s: String, fallback: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : t
    }

    /// Phone side. nil when `m` is not a `peerIdentity`. The reply is sent on the same link.
    static func phoneAnswer(to m: LinkMessage, store: LinkKeyStoring, phoneName: String, makeKey: () -> Data = randomKey) -> (reply: LinkMessage, peer: LinkPeer, madeKey: Bool)? {
        guard case let .peerIdentity(id, name) = m else { return nil }
        let peer = LinkPeer(id: id, name: cleanName(name, fallback: "iPad"))
        var madeKey = false
        var key = store.key(peerID: id)
        if key?.count != LinkMessage.fallbackKeyBytes {
            key = makeKey()
            madeKey = true
        }
        store.save(key: key!, peerID: id, peerName: peer.name)
        return (.fallbackKey(deviceID: store.localDeviceID(), name: phoneName, key: key!), peer, madeKey)
    }

    /// iPad side. Saves the phone's key. nil when `m` is not a usable `fallbackKey`.
    static func screenReceive(_ m: LinkMessage, store: LinkKeyStoring) -> LinkPeer? {
        guard case let .fallbackKey(id, name, key) = m, key.count == LinkMessage.fallbackKeyBytes else { return nil }
        let peer = LinkPeer(id: id, name: cleanName(name, fallback: "iPhone"))
        store.save(key: key, peerID: id, peerName: peer.name)
        return peer
    }
}
