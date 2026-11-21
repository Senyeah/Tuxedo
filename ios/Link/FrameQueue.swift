// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The sender's outgoing queue. Other messages keep their order. One video frame at most waits.
/// After a drop, delta frames are discarded at push until a key frame arrives.
struct FrameQueue {
    private var items: [LinkMessage] = []
    /// A video frame was dropped, so later delta frames cannot decode until a key frame comes.
    private var chainBroken = false

    /// The encoder must make the next frame a key frame.
    private(set) var needsKeyframe = false

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    mutating func push(_ m: LinkMessage) {
        if case let .videoFrame(_, keyframe, _) = m {
            if let old = items.firstIndex(where: { $0.isVideoFrame }) {
                items.remove(at: old)
                if !keyframe { breakChain() }
            }
            if keyframe {
                chainBroken = false
                needsKeyframe = false
            } else if chainBroken {
                return
            }
        }
        items.append(m)
    }

    private mutating func breakChain() {
        chainBroken = true
        needsKeyframe = true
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
