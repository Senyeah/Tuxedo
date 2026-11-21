// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Pairing has its own framing: 1-byte kind, 1-byte length, payload (see PairingMachine).
/// Kinds 1 and 2 are the key exchange. The other kinds are in this file:
/// kind 5, screen to phone, right after the screen has the code: the screen's device ID and name (PairingIdentityFrame).
/// kind 3, length 0, phone to screen: the owner accepted the code. Kind 4, length 0: the owner rejected it.
/// Bytes on the wire for a verdict: `03 00` accepted, `04 00` rejected.
/// The phone sends its verdict only after it has both the code and kind 5.
enum PairingVerdict: Equatable {
    case accepted, rejected
}

enum PairingVerdictFrame {
    static let acceptedKind: UInt8 = 3
    static let rejectedKind: UInt8 = 4

    static func frame(_ v: PairingVerdict) -> Data {
        Data([v == .accepted ? acceptedKind : rejectedKind, 0])
    }
}

/// What the screen tells the phone about itself.
struct PairingIdentity: Equatable {
    let deviceID: String
    let name: String
}

/// Payload: UTF-8 "<deviceID>\n<name>", 255 bytes at most. The name is cut at a character boundary to fit.
enum PairingIdentityFrame {
    static let kind: UInt8 = 5
    static let maxPayload = 255

    static func frame(deviceID: String, name: String) -> Data {
        let id = deviceID.replacingOccurrences(of: "\n", with: " ")
        var body = Data((id + "\n").utf8)
        var n = name.replacingOccurrences(of: "\n", with: " ")
        while body.count + n.utf8.count > maxPayload, !n.isEmpty { n.removeLast() }
        body.append(Data(n.utf8))
        return Data([kind, UInt8(min(body.count, maxPayload))]) + body.prefix(maxPayload)
    }

    static func parse(_ payload: Data) -> PairingIdentity? {
        guard let s = String(data: payload, encoding: .utf8), let nl = s.firstIndex(of: "\n") else { return nil }
        let id = String(s[..<nl]), name = String(s[s.index(after: nl)...])
        guard !id.isEmpty else { return nil }
        return PairingIdentity(deviceID: id, name: name)
    }
}

/// Screen side: splits the pairing bytes from the phone. Key-exchange frames go on to PairingMachine, the verdict frame is read here.
/// PairingMachine ends after the key exchange and would reject the verdict, so it never sees it.
struct PairingStream {
    struct Output: Equatable {
        /// Whole key-exchange frames, in order.
        var machine = Data()
        var verdict: PairingVerdict?
        /// A verdict frame with a payload. The stream ignores all bytes after it.
        var malformed = false
    }

    private var buffer = Data()
    private var finished = false

    mutating func feed(_ bytes: Data) -> Output {
        var out = Output()
        if finished { return out }
        buffer.append(bytes)
        while buffer.count >= 2 {
            let s = buffer.startIndex
            let kind = buffer[s], len = Int(buffer[s + 1])
            guard buffer.count >= 2 + len else { break }
            let frame = Data(buffer[s..<(s + 2 + len)])
            buffer = Data(buffer[(s + 2 + len)...])
            switch kind {
            case PairingVerdictFrame.acceptedKind, PairingVerdictFrame.rejectedKind:
                finished = true
                buffer = Data()
                if len != 0 { out.malformed = true } else { out.verdict = kind == PairingVerdictFrame.acceptedKind ? .accepted : .rejected }
                return out
            default:
                out.machine.append(frame)
            }
        }
        return out
    }
}

/// Phone side: splits the pairing bytes from the screen into key-exchange frames and the identity frame.
struct PairingPhoneStream {
    struct Output: Equatable {
        /// Whole key-exchange frames, in order.
        var machine = Data()
        var identity: PairingIdentity?
        /// A bad identity frame, or a second one. The stream ignores all bytes after it.
        var malformed = false
    }

    private var buffer = Data()
    private var finished = false
    private var gotIdentity = false

    mutating func feed(_ bytes: Data) -> Output {
        var out = Output()
        if finished { return out }
        buffer.append(bytes)
        while buffer.count >= 2 {
            let s = buffer.startIndex
            let kind = buffer[s], len = Int(buffer[s + 1])
            guard buffer.count >= 2 + len else { break }
            let payload = Data(buffer[(s + 2)..<(s + 2 + len)])
            let frame = Data(buffer[s..<(s + 2 + len)])
            buffer = Data(buffer[(s + 2 + len)...])
            if kind == PairingIdentityFrame.kind {
                guard !gotIdentity, let id = PairingIdentityFrame.parse(payload) else {
                    finished = true
                    buffer = Data()
                    out.malformed = true
                    return out
                }
                gotIdentity = true
                out.identity = id
            } else {
                out.machine.append(frame)
            }
        }
        return out
    }
}
