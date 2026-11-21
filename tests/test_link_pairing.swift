// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CryptoKit

@main
struct LinkPairingTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    /// Runs both machines to the end. `tamper` may change the bytes going from the screen to the phone.
    static func run(_ phone: inout PairingMachine, _ screen: inout PairingMachine, chunk: Int = 1000,
                    tamper: ((Data) -> Data)? = nil) -> (PairingStep, PairingStep) {
        var toPhone = screen.start().send, toScreen = phone.start().send
        var phoneResult = PairingStep(), screenResult = PairingStep()
        for _ in 0..<10 {
            var nextToPhone: [Data] = [], nextToScreen: [Data] = []
            for d in toPhone {
                let t = tamper?(d) ?? d
                for part in split(t, chunk) {
                    let s = phone.receive(part)
                    nextToScreen += s.send
                    if s.code != nil || s.error != nil { phoneResult = s }
                }
            }
            for d in toScreen {
                for part in split(d, chunk) {
                    let s = screen.receive(part)
                    nextToPhone += s.send
                    if s.code != nil || s.error != nil { screenResult = s }
                }
            }
            toPhone = nextToPhone; toScreen = nextToScreen
            if toPhone.isEmpty && toScreen.isEmpty { break }
        }
        return (phoneResult, screenResult)
    }

    static func split(_ d: Data, _ n: Int) -> [Data] {
        stride(from: 0, to: d.count, by: n).map { Data(d[$0..<min($0 + n, d.count)]) }
    }

    static func main() {
        for chunk in [1000, 1, 7] {
            var phone = PairingMachine(role: .phone), screen = PairingMachine(role: .screen)
            let (p, s) = run(&phone, &screen, chunk: chunk)
            check(p.error == nil && s.error == nil, "no error, chunk \(chunk)")
            check(p.code != nil && p.code == s.code, "same code, chunk \(chunk)")
            check(p.code!.count == 6 && p.code!.allSatisfy(\.isNumber), "six digits")
            check(p.key != nil && p.key == s.key && p.key!.count == 32, "same 32-byte key, chunk \(chunk)")
        }

        // Fixed keys give fixed output, and zero padding works.
        let a = Curve25519.KeyAgreement.PrivateKey(), b = Curve25519.KeyAgreement.PrivateKey()
        var p1 = PairingMachine(role: .phone, privateKey: a), s1 = PairingMachine(role: .screen, privateKey: b)
        var p2 = PairingMachine(role: .phone, privateKey: a), s2 = PairingMachine(role: .screen, privateKey: b)
        let r1 = run(&p1, &s1), r2 = run(&p2, &s2)
        check(r1.0.code == r2.0.code && r1.0.key == r2.0.key, "deterministic for same keys")
        check(PairingMachine.code(Data(repeating: 0, count: 32), Data(repeating: 0, count: 32)).count == 6, "code width")

        // A different key pair gives a different code and key.
        var p3 = PairingMachine(role: .phone), s3 = PairingMachine(role: .screen)
        var p4 = PairingMachine(role: .phone), s4 = PairingMachine(role: .screen)
        let r3 = run(&p3, &s3), r4 = run(&p4, &s4)
        check(r3.0.code != r4.0.code && r3.0.key != r4.0.key, "different pairs differ")

        // A tampered key fails the commitment. Frame is [kind, len, 32 bytes]; the reveal is kind 2.
        var p5 = PairingMachine(role: .phone), s5 = PairingMachine(role: .screen)
        let r5 = run(&p5, &s5, tamper: { d in
            guard d.first == 2 else { return d }
            var t = d; t[10] ^= 1; return t
        })
        check(r5.0.error == .commitmentMismatch && r5.0.code == nil && r5.0.key == nil, "tampered key fails the commitment")

        // A man in the middle that swaps in its own key (with a matching hash of its own) cannot match the first hash.
        let mitm = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        var p6 = PairingMachine(role: .phone), s6 = PairingMachine(role: .screen)
        let r6 = run(&p6, &s6, tamper: { d in d.first == 2 ? Data([2, 32]) + mitm : d })
        check(r6.0.error == .commitmentMismatch, "swapped key fails")

        // Reveal before commit, double commit, bad length, and use after the end.
        var m = PairingMachine(role: .phone)
        check(m.receive(Data([2, 32]) + Data(repeating: 1, count: 32)).error == .unexpectedMessage, "reveal first")
        m = PairingMachine(role: .phone)
        _ = m.receive(Data([1, 32]) + Data(repeating: 1, count: 32))
        check(m.receive(Data([1, 32]) + Data(repeating: 1, count: 32)).error == .unexpectedMessage, "double commit")
        m = PairingMachine(role: .phone)
        check(m.receive(Data([1, 5, 1, 2, 3, 4, 5])).error == .badMessage, "short commit")
        m = PairingMachine(role: .phone)
        check(m.receive(Data([9, 32]) + Data(repeating: 0, count: 32)).error == .badMessage, "unknown kind")
        check(m.receive(Data([1, 32])).error == .finished, "dead after error")

        // A low-order key (all zero) with a matching hash is refused.
        let zero = Data(repeating: 0, count: 32)
        m = PairingMachine(role: .phone)
        _ = m.receive(Data([1, 32]) + Data(SHA256.hash(data: zero)))
        check(m.receive(Data([2, 32]) + zero).error == .badKey, "low-order key")

        // Hostile bytes never crash.
        var g = SystemRandomNumberGenerator()
        for _ in 0..<5000 {
            var h = PairingMachine(role: .screen)
            _ = h.receive(Data((0..<Int.random(in: 0...80, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }))
        }

        keyStore()
        print("link pairing tests passed")
    }

    static func exercise(_ s: LinkKeyStoring) {
        let id = s.localDeviceID()
        check(UUID(uuidString: id) != nil && s.localDeviceID() == id, "device id is a stable UUID")
        check(s.peers().isEmpty && s.key(peerID: "a") == nil, "empty")
        s.save(key: Data([1, 2, 3]), peerID: "a", peerName: "iPad Pro")
        s.save(key: Data([4]), peerID: "b", peerName: "iPhone")
        check(s.key(peerID: "a") == Data([1, 2, 3]) && s.key(peerID: "b") == Data([4]), "keys")
        check(s.peers() == [LinkPeer(id: "a", name: "iPad Pro"), LinkPeer(id: "b", name: "iPhone")], "peers")
        s.save(key: Data([9]), peerID: "a", peerName: "iPad Air")
        check(s.key(peerID: "a") == Data([9]) && s.peers().first?.name == "iPad Air" && s.peers().count == 2, "overwrite")
        s.forget(peerID: "a")
        check(s.key(peerID: "a") == nil && s.peers() == [LinkPeer(id: "b", name: "iPhone")], "forget")
        s.forget(peerID: "missing")
        check(s.localDeviceID() == id && !s.peers().contains { $0.id == id }, "device id survives and is not a peer")
        s.forget(peerID: "b")
    }

    static func keyStore() {
        exercise(InMemoryLinkKeyStore())
        let other = InMemoryLinkKeyStore()
        check(other.localDeviceID() != InMemoryLinkKeyStore().localDeviceID(), "ids differ per store")

        // The Keychain store, under a throw-away service name, removed at the end.
        let service = "tuxedo.screen-link.test.\(UUID().uuidString)"
        let kc = KeychainLinkKeyStore(service: service)
        exercise(kc)
        let id = kc.localDeviceID()
        check(KeychainLinkKeyStore(service: service).localDeviceID() == id, "keychain device id persists")
        cleanUp(service + ".device")
    }

    static func cleanUp(_ service: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
    }
}
