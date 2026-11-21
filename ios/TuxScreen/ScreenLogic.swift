// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The screen's size as the phone needs it: whole pixels in the current orientation.
enum ScreenMetrics {
    /// The window's size in points times the screen's scale, at least 1 pixel on each side.
    static func pixels(points: CGSize, scale: CGFloat) -> (width: UInt32, height: UInt32) {
        func px(_ v: CGFloat) -> UInt32 {
            let n = (v * scale).rounded()
            return n.isFinite ? UInt32(min(max(n, 1), CGFloat(UInt16.max))) : 1
        }
        return (px(points.width), px(points.height))
    }
}

/// Pairing has its own framing: 1-byte kind, 1-byte length, payload (see PairingMachine).
/// Kinds 1 and 2 are the key exchange. This app adds two frames that the phone sends after its owner decides:
/// kind 3, length 0: the owner accepted the code. Kind 4, length 0: the owner rejected it.
/// Bytes on the wire: `03 00` accepted, `04 00` rejected.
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

/// Splits the pairing bytes: key-exchange frames go on to PairingMachine, the verdict frame is read here.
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

/// Decides what to do with each video frame. A decoder needs a key frame after a format and after any loss.
struct KeyframeGate {
    enum Action: Equatable {
        case enqueue
        /// Drop the frame. `request` is true when the app should send needKeyframe.
        case drop(request: Bool)
    }

    static let retryInterval: TimeInterval = 1

    private var waiting = true
    private var lastRequest: TimeInterval?

    var isWaiting: Bool { waiting }

    /// A new format, or a layer that failed: the next frame must be a key frame.
    mutating func reset() {
        waiting = true
        lastRequest = nil
    }

    mutating func frame(keyframe: Bool, now: TimeInterval) -> Action {
        if keyframe {
            waiting = false
            lastRequest = nil
            return .enqueue
        }
        guard waiting else { return .enqueue }
        // One request, then one more each second, so a lost request does not stall the picture.
        if let last = lastRequest, now - last < Self.retryInterval { return .drop(request: false) }
        lastRequest = now
        return .drop(request: true)
    }
}

/// The sound queue: about 60 ms goes to the player, the rest waits here, and more than about 200 ms in all drops the oldest.
struct AudioBacklog {
    static let targetMillis = 60
    static let maxMillis = 200

    struct Chunk: Equatable {
        let frames: Int
        let data: Data
    }

    let rate: Int
    let bytesPerFrame: Int
    private var waiting: [Chunk] = []
    private(set) var scheduledFrames = 0

    init(rate: Int, channels: Int) {
        self.rate = max(rate, 1)
        bytesPerFrame = max(channels, 1) * 2
    }

    var waitingFrames: Int { waiting.reduce(0) { $0 + $1.frames } }
    var targetFrames: Int { rate * Self.targetMillis / 1000 }
    var maxFrames: Int { rate * Self.maxMillis / 1000 }

    /// Returns how many old chunks it dropped. A tail of less than one frame is cut off.
    @discardableResult
    mutating func push(_ data: Data) -> Int {
        let frames = data.count / bytesPerFrame
        guard frames > 0 else { return 0 }
        waiting.append(Chunk(frames: frames, data: data.prefix(frames * bytesPerFrame)))
        var dropped = 0
        while scheduledFrames + waitingFrames > maxFrames, !waiting.isEmpty {
            waiting.removeFirst()
            dropped += 1
        }
        return dropped
    }

    /// The next chunk to give the player, while it holds less than the target.
    mutating func next() -> Chunk? {
        guard scheduledFrames < targetFrames, !waiting.isEmpty else { return nil }
        let c = waiting.removeFirst()
        scheduledFrames += c.frames
        return c
    }

    /// The player finished a chunk.
    mutating func played(_ frames: Int) {
        scheduledFrames = max(0, scheduledFrames - frames)
    }

    mutating func reset() {
        waiting.removeAll()
        scheduledFrames = 0
    }
}
