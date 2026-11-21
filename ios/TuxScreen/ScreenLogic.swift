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

/// What to do with an arriving frame when the decoder has `pending` frames in front of it.
/// A delta frame cannot be skipped alone: the chain would break. So behind means: drop the queue and wait for a key frame.
enum DecodeBacklog {
    /// Frames that wait for the decoder before it counts as behind. One decodes, so this is about two frames of delay.
    static let maxPending = 3

    enum Decision: Equatable {
        case accept
        /// A key frame while behind: the older queued frames are stale, decode this one next.
        case acceptSkippingOlder
        /// A delta frame while behind: drop the queue and this frame, ask for a key frame.
        case overflow
    }

    static func decide(keyframe: Bool, pending: Int) -> Decision {
        guard pending >= maxPending else { return .accept }
        return keyframe ? .acceptSkippingOlder : .overflow
    }
}

/// The picture quality choices, in Mbit/s, and how the iPad keeps the owner's pick.
enum BitrateChoice {
    static let choices = [4, 8, 12, 20, 30, 40]
    static let defaultMbit = 12
    static let defaultsKey = "screen.bitrateMbit"

    /// The choice nearest to the value. A tie goes to the lower one.
    static func clamp(_ mbit: Int) -> Int {
        choices.min { abs($0 - mbit) < abs($1 - mbit) || (abs($0 - mbit) == abs($1 - mbit) && $0 < $1) } ?? defaultMbit
    }

    static func load(_ d: UserDefaults = .standard) -> Int {
        guard d.object(forKey: defaultsKey) != nil else { return defaultMbit }
        return clamp(d.integer(forKey: defaultsKey))
    }

    static func save(_ mbit: Int, _ d: UserDefaults = .standard) { d.set(clamp(mbit), forKey: defaultsKey) }

    static func bps(_ mbit: Int) -> UInt32 { UInt32(clamp(mbit)) * 1_000_000 }
}

/// An optional margin around the picture. Off by default: it did not fix corner touches.
enum PictureInset {
    static let defaultsKey = "screen.edgeInset"
    static let defaultPoints: CGFloat = 0
    static let maxPoints: CGFloat = 64

    /// The owner's value in points, else the default. Never negative, never above the maximum.
    static func load(_ d: UserDefaults = .standard) -> CGFloat {
        guard d.object(forKey: defaultsKey) != nil else { return defaultPoints }
        return min(max(CGFloat(d.double(forKey: defaultsKey)), 0), maxPoints)
    }

    /// The area inside the margin. The margin shrinks when the window is small: at most a quarter of the smaller side.
    static func area(in size: CGSize, inset: CGFloat) -> CGRect {
        let m = min(max(inset, 0), min(size.width, size.height) / 4)
        return CGRect(x: m, y: m, width: size.width - 2 * m, height: size.height - 2 * m)
    }
}

/// Whether the scene's window covers the whole screen, from their sizes in points (within one point).
enum WindowFit {
    static func fillsScreen(window: CGSize, screen: CGSize) -> Bool {
        abs(window.width - screen.width) <= 1 && abs(window.height - screen.height) <= 1
    }
}

/// Whether a point lies near a corner of a rectangle that starts at the origin. The window resize zones are at the corners.
enum TouchCorner {
    static let radius: CGFloat = 60

    static func isNear(_ p: CGPoint, in size: CGSize, radius: CGFloat = radius) -> Bool {
        let nx = min(p.x, size.width - p.x), ny = min(p.y, size.height - p.y)
        return nx * nx + ny * ny <= radius * radius
    }
}

/// Where the guest's cursor image sits in the view. The picture rect is the video's aspect fit in the view.
enum CursorMapping {
    /// The image's frame in points. Its top left maps like a scanout point and its size scales like the picture.
    /// The corner is snapped to device pixels, so a small image stays sharp. nil when there is nothing to map to.
    static func frame(x: Int32, y: Int32, width: Int, height: Int, scanout: CGSize, picture: CGRect, screenScale: CGFloat) -> CGRect? {
        guard scanout.width > 0, scanout.height > 0, picture.width > 0, picture.height > 0, width > 0, height > 0 else { return nil }
        let kx = picture.width / scanout.width, ky = picture.height / scanout.height
        let s = max(screenScale, 1)
        func snap(_ v: CGFloat) -> CGFloat { (v * s).rounded() / s }
        return CGRect(x: snap(picture.minX + CGFloat(x) * kx), y: snap(picture.minY + CGFloat(y) * ky),
                      width: CGFloat(width) * kx, height: CGFloat(height) * ky)
    }

    /// Nearest filtering when one image pixel covers a whole number of device pixels, else linear.
    static func usesNearest(frame: CGRect, imageWidth: Int, screenScale: CGFloat) -> Bool {
        guard imageWidth > 0 else { return false }
        let per = frame.width / CGFloat(imageWidth) * max(screenScale, 1)
        return per >= 1 && abs(per - per.rounded()) < 0.02
    }
}
