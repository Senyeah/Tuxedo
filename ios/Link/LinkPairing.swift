// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CryptoKit

enum PairingRole {
    case phone, screen
}

enum PairingError: Error, Equatable {
    case badMessage
    case unexpectedMessage
    case commitmentMismatch // the key does not match the hash sent first
    case badKey
    case finished
}

/// What the owner and the app do after one input.
struct PairingStep: Equatable {
    var send: [Data] = []
    /// Six digits. Both screens show the same text.
    var code: String?
    /// 32-byte link key. Store it only after the owner confirms the code.
    var key: Data?
    var error: PairingError?
}

/// Pairing as a pure state machine, with no network.
/// Both sides call `start()` and send its bytes. Each side then feeds in the bytes it receives.
/// Each side sends the hash of its key first and the key only after it has the other hash.
/// Messages: 1-byte kind, 1-byte length, payload (own framing, not LinkMessage).
struct PairingMachine {
    private static let commitKind: UInt8 = 1
    private static let revealKind: UInt8 = 2
    private static let info = Data("tuxedo-screen-link v1".utf8)

    let role: PairingRole
    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private var buffer = Data()
    private var peerCommit: Data?
    private var done = false

    var publicKey: Data { privateKey.publicKey.rawRepresentation }

    init(role: PairingRole, privateKey: Curve25519.KeyAgreement.PrivateKey = .init()) {
        self.role = role
        self.privateKey = privateKey
    }

    /// The first bytes to send: the hash of the public key.
    func start() -> PairingStep {
        PairingStep(send: [Self.frame(Self.commitKind, Data(SHA256.hash(data: publicKey)))])
    }

    mutating func receive(_ bytes: Data) -> PairingStep {
        if done { return PairingStep(error: .finished) }
        buffer.append(bytes)
        var step = PairingStep()
        while buffer.count >= 2 {
            let s = buffer.startIndex
            let kind = buffer[s], len = Int(buffer[s + 1])
            guard buffer.count >= 2 + len else { break }
            let payload = Data(buffer[(s + 2)..<(s + 2 + len)])
            buffer = Data(buffer[(s + 2 + len)...])
            let r = handle(kind, payload)
            step.send += r.send
            if r.code != nil { step.code = r.code; step.key = r.key }
            if let e = r.error { step.error = e; fail(); return step }
            if done { break }
        }
        return step
    }

    private mutating func fail() {
        done = true
        buffer = Data()
    }

    private mutating func handle(_ kind: UInt8, _ payload: Data) -> PairingStep {
        guard payload.count == 32 else { return PairingStep(error: .badMessage) }
        switch kind {
        case Self.commitKind:
            guard peerCommit == nil else { return PairingStep(error: .unexpectedMessage) }
            peerCommit = payload
            return PairingStep(send: [Self.frame(Self.revealKind, publicKey)])
        case Self.revealKind:
            guard let commit = peerCommit else { return PairingStep(error: .unexpectedMessage) }
            guard Data(SHA256.hash(data: payload)) == commit else { return PairingStep(error: .commitmentMismatch) }
            guard let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: payload),
                  let secret = try? privateKey.sharedSecretFromKeyAgreement(with: peer) else {
                return PairingStep(error: .badKey)
            }
            done = true
            // The order is by role, so both sides hash the same bytes.
            let phoneKey = role == .phone ? publicKey : payload
            let screenKey = role == .phone ? payload : publicKey
            let key = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Self.info + phoneKey + screenKey,
                                                     outputByteCount: 32)
            return PairingStep(code: Self.code(phoneKey, screenKey), key: key.withUnsafeBytes { Data($0) })
        default:
            return PairingStep(error: .badMessage)
        }
    }

    static func code(_ phoneKey: Data, _ screenKey: Data) -> String {
        let h = SHA256.hash(data: info + phoneKey + screenKey)
        let n = h.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let digits = String(n % 1_000_000)
        return String(repeating: "0", count: 6 - digits.count) + digits
    }

    private static func frame(_ kind: UInt8, _ payload: Data) -> Data {
        Data([kind, UInt8(payload.count)]) + payload
    }
}
