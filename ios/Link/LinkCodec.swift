// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

enum LinkCodecError: Error, Equatable {
    case unknownType(UInt8)
    case badPayloadSize(type: UInt8)
    case payloadTooLarge(Int)
    case badValue(type: UInt8)
    case failed // an earlier error ended this decoder
}

/// Wire format: 1-byte type, 4-byte big-endian payload length, payload. All integers are big-endian.
enum LinkCodec {
    static let maxPayload = 8 * 1024 * 1024
    static let headerSize = 5
    static let maxParameterSets = 16

    enum Kind {
        static let hello: UInt8 = 1, touch: UInt8 = 2, touchFrame: UInt8 = 3, touchCancel: UInt8 = 4
        static let mouse: UInt8 = 5, key: UInt8 = 6, needKeyframe: UInt8 = 7, videoBitrate: UInt8 = 8
        static let videoChroma: UInt8 = 9, keyboardPrefs: UInt8 = 10, soundDefault: UInt8 = 11, displayAttached: UInt8 = 12
        static let videoFormat: UInt8 = 16, videoFrame: UInt8 = 17, audioFormat: UInt8 = 18, audio: UInt8 = 19
        static let state: UInt8 = 20, videoAck: UInt8 = 21, cursorImage: UInt8 = 22, cursorMove: UInt8 = 23
        static let peerIdentity: UInt8 = 24, fallbackKey: UInt8 = 25, keyboardState: UInt8 = 26, soundDevices: UInt8 = 27, ping: UInt8 = 32
    }

    /// A device ID is a UUID text. Names are cut at a character boundary to fit.
    static let maxIDBytes = 64
    static let maxNameBytes = 255

    static func isKnown(_ type: UInt8) -> Bool {
        switch type {
        case Kind.hello, Kind.touch, Kind.touchFrame, Kind.touchCancel, Kind.mouse, Kind.key, Kind.needKeyframe, Kind.videoBitrate, Kind.videoChroma, Kind.keyboardPrefs, Kind.soundDefault, Kind.displayAttached,
             Kind.videoFormat, Kind.videoFrame, Kind.audioFormat, Kind.audio, Kind.state, Kind.videoAck, Kind.cursorImage, Kind.cursorMove,
             Kind.peerIdentity, Kind.fallbackKey, Kind.keyboardState, Kind.soundDevices, Kind.ping: return true
        default: return false
        }
    }

    static func encode(_ m: LinkMessage) -> Data {
        var p = Data()
        let type: UInt8
        switch m {
        case let .hello(version, width, height, scale, hevc):
            type = Kind.hello
            p.put(version); p.put(width); p.put(height); p.put(scale.bitPattern); p.put(UInt8(hevc ? 1 : 0))
        case let .touch(slot, phase, x, y):
            type = Kind.touch
            p.put(slot); p.put(phase); p.put(x); p.put(y)
        case .touchFrame: type = Kind.touchFrame
        case .touchCancel: type = Kind.touchCancel
        case let .mouse(dx, dy, buttons, wheel, pan):
            type = Kind.mouse
            p.put(UInt16(bitPattern: dx)); p.put(UInt16(bitPattern: dy)); p.put(buttons)
            p.put(UInt16(bitPattern: wheel)); p.put(UInt16(bitPattern: pan))
        case let .key(usage, down):
            type = Kind.key
            p.put(usage); p.put(UInt8(down ? 1 : 0))
        case .needKeyframe: type = Kind.needKeyframe
        case let .videoBitrate(bps):
            type = Kind.videoBitrate
            p.put(bps)
        case let .videoChroma(mode):
            type = Kind.videoChroma
            p.put(mode)
        case let .keyboardPrefs(wish, hide, hardware):
            type = Kind.keyboardPrefs
            p.put(wish); p.put(UInt8(hide ? 1 : 0)); p.put(UInt8(hardware ? 1 : 0))
        case let .keyboardState(hardware, wanted):
            type = Kind.keyboardState
            p.put(UInt8(hardware ? 1 : 0)); p.put(UInt8(wanted ? 1 : 0))
        case let .soundDefault(device):
            type = Kind.soundDefault
            p.put(device)
        case let .displayAttached(on):
            type = Kind.displayAttached
            p.put(UInt8(on ? 1 : 0))
        case let .soundDevices(devices, current, helper):
            type = Kind.soundDevices
            p.put(devices); p.put(current); p.put(UInt8(helper ? 1 : 0))
        case let .videoFormat(width, height, sets):
            type = Kind.videoFormat
            p.put(width); p.put(height); p.put(UInt8(min(sets.count, 255)))
            for s in sets.prefix(255) { p.put(UInt32(s.count)); p.append(s) }
        case let .videoFrame(pts, keyframe, data):
            type = Kind.videoFrame
            p.put(pts); p.put(UInt8(keyframe ? 1 : 0)); p.append(data)
        case let .audioFormat(rate, channels, device):
            type = Kind.audioFormat
            p.put(rate); p.put(channels); p.put(device)
        case let .audio(data):
            type = Kind.audio
            p.append(data)
        case let .state(s):
            type = Kind.state
            p.put(s.rawValue)
        case let .videoAck(pts):
            type = Kind.videoAck
            p.put(pts)
        case let .cursorImage(serial, width, height, hotX, hotY, bgra):
            type = Kind.cursorImage
            p.put(serial); p.put(width); p.put(height); p.put(hotX); p.put(hotY); p.append(bgra)
        case let .cursorMove(x, y, visible, serial):
            type = Kind.cursorMove
            p.put(UInt32(bitPattern: x)); p.put(UInt32(bitPattern: y)); p.put(UInt8(visible ? 1 : 0)); p.put(serial)
        case let .peerIdentity(deviceID, name):
            type = Kind.peerIdentity
            p.put(string: deviceID, max: maxIDBytes); p.put(string: name, max: maxNameBytes)
        case let .fallbackKey(deviceID, name, key):
            type = Kind.fallbackKey
            p.put(string: deviceID, max: maxIDBytes); p.put(string: name, max: maxNameBytes); p.append(key)
        case let .ping(n):
            type = Kind.ping
            p.put(n)
        }
        var out = Data(capacity: headerSize + p.count)
        out.put(type); out.put(UInt32(p.count)); out.append(p)
        return out
    }

    static func decode(type: UInt8, payload: Data) throws -> LinkMessage {
        var r = LinkReader(payload)
        func size(_ n: Int) throws {
            if payload.count != n { throw LinkCodecError.badPayloadSize(type: type) }
        }
        switch type {
        case Kind.hello:
            try size(15)
            return .hello(version: r.u16(), width: r.u32(), height: r.u32(), scale: Float(bitPattern: r.u32()), hevc: r.u8() != 0)
        case Kind.touch:
            try size(6)
            return .touch(slot: r.u8(), phase: r.u8(), x: r.u16(), y: r.u16())
        case Kind.touchFrame: try size(0); return .touchFrame
        case Kind.touchCancel: try size(0); return .touchCancel
        case Kind.mouse:
            try size(9)
            return .mouse(dx: Int16(bitPattern: r.u16()), dy: Int16(bitPattern: r.u16()), buttons: r.u8(),
                          wheel: Int16(bitPattern: r.u16()), pan: Int16(bitPattern: r.u16()))
        case Kind.key:
            try size(2)
            return .key(usage: r.u8(), down: r.u8() != 0)
        case Kind.needKeyframe: try size(0); return .needKeyframe
        case Kind.videoBitrate:
            try size(4)
            return .videoBitrate(bps: r.u32())
        case Kind.videoChroma:
            try size(1)
            return .videoChroma(mode: r.u8())
        case Kind.keyboardPrefs:
            try size(3)
            return .keyboardPrefs(wish: r.u8(), hideWithHardware: r.u8() != 0, hardware: r.u8() != 0)
        case Kind.keyboardState:
            try size(2)
            return .keyboardState(hardware: r.u8() != 0, textWanted: r.u8() != 0)
        case Kind.soundDefault:
            try size(1)
            return .soundDefault(device: r.u8())
        case Kind.displayAttached:
            try size(1)
            return .displayAttached(r.u8() != 0)
        case Kind.soundDevices:
            try size(3)
            return .soundDevices(devices: r.u8(), current: r.u8(), helper: r.u8() != 0)
        case Kind.videoFormat:
            guard payload.count >= 9 else { throw LinkCodecError.badPayloadSize(type: type) }
            let w = r.u32(), h = r.u32(), count = Int(r.u8())
            guard count <= maxParameterSets else { throw LinkCodecError.badValue(type: type) }
            var sets: [Data] = []
            for _ in 0..<count {
                guard r.remaining >= 4 else { throw LinkCodecError.badPayloadSize(type: type) }
                let n = Int(r.u32())
                guard n <= r.remaining else { throw LinkCodecError.badPayloadSize(type: type) }
                sets.append(r.bytes(n))
            }
            guard r.remaining == 0 else { throw LinkCodecError.badPayloadSize(type: type) }
            return .videoFormat(width: w, height: h, parameterSets: sets)
        case Kind.videoFrame:
            guard payload.count >= 9 else { throw LinkCodecError.badPayloadSize(type: type) }
            let pts = r.u64(), key = r.u8() != 0
            return .videoFrame(ptsNanos: pts, keyframe: key, data: r.bytes(r.remaining))
        case Kind.audioFormat:
            // A phone from before the sound devices sends 5 bytes: its one stream is the iPad's (device 1).
            guard payload.count == 5 || payload.count == 6 else { throw LinkCodecError.badPayloadSize(type: type) }
            let rate = r.u32(), channels = r.u8()
            return .audioFormat(rate: rate, channels: channels, device: payload.count == 6 ? r.u8() : 1)
        case Kind.audio: return .audio(payload)
        case Kind.state:
            try size(1)
            guard let s = LinkState(rawValue: r.u8()) else { throw LinkCodecError.badValue(type: type) }
            return .state(s)
        case Kind.videoAck:
            try size(8)
            return .videoAck(ptsNanos: r.u64())
        case Kind.cursorImage:
            guard payload.count >= 12 else { throw LinkCodecError.badPayloadSize(type: type) }
            let serial = r.u32(), w = r.u16(), h = r.u16(), hx = r.u16(), hy = r.u16()
            let side = LinkMessage.maxCursorSide
            guard w >= 1, h >= 1, Int(w) <= side, Int(h) <= side else { throw LinkCodecError.badValue(type: type) }
            guard r.remaining == Int(w) * Int(h) * 4 else { throw LinkCodecError.badPayloadSize(type: type) }
            return .cursorImage(serial: serial, width: w, height: h, hotX: hx, hotY: hy, bgra: r.bytes(r.remaining))
        case Kind.cursorMove:
            try size(13)
            return .cursorMove(x: Int32(bitPattern: r.u32()), y: Int32(bitPattern: r.u32()), visible: r.u8() != 0, serial: r.u32())
        case Kind.peerIdentity:
            let id = try r.string(type: type), name = try r.string(type: type)
            guard !id.isEmpty, r.remaining == 0 else { throw LinkCodecError.badValue(type: type) }
            return .peerIdentity(deviceID: id, name: name)
        case Kind.fallbackKey:
            let id = try r.string(type: type), name = try r.string(type: type)
            guard !id.isEmpty, r.remaining == LinkMessage.fallbackKeyBytes else { throw LinkCodecError.badValue(type: type) }
            return .fallbackKey(deviceID: id, name: name, key: r.bytes(r.remaining))
        case Kind.ping:
            try size(4)
            return .ping(r.u32())
        default: throw LinkCodecError.unknownType(type)
        }
    }
}

/// Feed it bytes as they arrive. Partial and joined input both work. After an error it stays failed.
struct LinkDecoder {
    private var buffer = Data()
    private var failed = false

    mutating func feed(_ bytes: Data) throws -> [LinkMessage] {
        if failed { throw LinkCodecError.failed }
        buffer.append(bytes)
        var out: [LinkMessage] = []
        do {
            while buffer.count >= LinkCodec.headerSize {
                let s = buffer.startIndex
                let type = buffer[s]
                guard LinkCodec.isKnown(type) else { throw LinkCodecError.unknownType(type) }
                var len = 0
                for i in 1...4 { len = len << 8 | Int(buffer[s + i]) }
                guard len <= LinkCodec.maxPayload else { throw LinkCodecError.payloadTooLarge(len) }
                guard buffer.count >= LinkCodec.headerSize + len else { break }
                let payload = Data(buffer[(s + LinkCodec.headerSize)..<(s + LinkCodec.headerSize + len)])
                out.append(try LinkCodec.decode(type: type, payload: payload))
                buffer = Data(buffer[(s + LinkCodec.headerSize + len)...])
            }
        } catch {
            failed = true
            buffer = Data()
            throw error
        }
        return out
    }
}

extension Data {
    mutating func put<T: FixedWidthInteger>(_ v: T) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    /// 1-byte length, then UTF-8. Cut at a character boundary when longer than `max` bytes.
    mutating func put(string: String, max: Int) {
        var s = string
        while s.utf8.count > max { s.removeLast() }
        put(UInt8(s.utf8.count))
        append(contentsOf: s.utf8)
    }
}

// Callers check the size first.
struct LinkReader {
    let data: Data
    var pos: Int
    init(_ d: Data) { data = d; pos = d.startIndex }
    var remaining: Int { data.endIndex - pos }
    mutating func u8() -> UInt8 { defer { pos += 1 }; return data[pos] }
    mutating func u16() -> UInt16 { UInt16(u8()) << 8 | UInt16(u8()) }
    mutating func u32() -> UInt32 { UInt32(u16()) << 16 | UInt32(u16()) }
    mutating func u64() -> UInt64 { UInt64(u32()) << 32 | UInt64(u32()) }
    mutating func bytes(_ n: Int) -> Data { defer { pos += n }; return Data(data[pos..<(pos + n)]) }

    /// 1-byte length, then UTF-8. Throws on a short payload or bad UTF-8.
    mutating func string(type: UInt8) throws -> String {
        guard remaining >= 1 else { throw LinkCodecError.badPayloadSize(type: type) }
        let n = Int(u8())
        guard n <= remaining else { throw LinkCodecError.badPayloadSize(type: type) }
        guard let s = String(data: bytes(n), encoding: .utf8) else { throw LinkCodecError.badValue(type: type) }
        return s
    }
}
