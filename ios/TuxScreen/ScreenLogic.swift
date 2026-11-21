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
