// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The sender's outgoing queue. Other messages keep their order. One video frame at most waits.
struct FrameQueue {
    private var items: [LinkMessage] = []

    /// The encoder must make the next frame a key frame.
    private(set) var needsKeyframe = false

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    mutating func push(_ m: LinkMessage) {
        if case let .videoFrame(_, keyframe, _) = m, let old = items.firstIndex(where: { $0.isVideoFrame }) {
            items.remove(at: old)
            // A dropped frame breaks the chain unless the new one is a key frame.
            needsKeyframe = !keyframe
        }
        items.append(m)
    }

    mutating func pop() -> LinkMessage? {
        items.isEmpty ? nil : items.removeFirst()
    }

    /// The encoder reads and clears the flag.
    mutating func takeNeedsKeyframe() -> Bool {
        defer { needsKeyframe = false }
        return needsKeyframe
    }
}
