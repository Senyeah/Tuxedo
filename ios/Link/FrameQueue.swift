// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The sender's outgoing queue. Other messages keep their order and go before the waiting video frame.
/// One video frame at most waits. After a drop, delta frames are discarded at push until a key frame arrives.
struct FrameQueue {
    private var others: [LinkMessage] = []
    private var video: LinkMessage?
    /// A video frame was dropped, so later delta frames cannot decode until a key frame comes.
    private var chainBroken = false

    /// The encoder must make the next frame a key frame.
    private(set) var needsKeyframe = false
    /// Video frames lost to the one-frame rule or to a broken chain.
    private(set) var droppedVideo = 0
    /// Cursor moves replaced by a newer one before they went out.
    private(set) var droppedCursor = 0

    var isEmpty: Bool { others.isEmpty && video == nil }
    var count: Int { others.count + (video == nil ? 0 : 1) }

    /// The pts of the one video frame that waits.
    var waitingVideoPts: UInt64? {
        if case let .videoFrame(pts, _, _)? = video { return pts }
        return nil
    }

    mutating func push(_ m: LinkMessage) {
        switch m {
        case let .videoFrame(_, keyframe, _):
            if video != nil {
                video = nil
                droppedVideo += 1
                if !keyframe { breakChain() }
            }
            if keyframe {
                chainBroken = false
                needsKeyframe = false
            } else if chainBroken {
                droppedVideo += 1
                needsKeyframe = true // the last request may have been lost
                return
            }
            video = m
        case .cursorMove:
            // Only the newest matters. It goes last, so it stays after the image it names.
            if let i = others.lastIndex(where: { if case .cursorMove = $0 { return true } else { return false } }) {
                others.remove(at: i)
                droppedCursor += 1
            }
            others.append(m)
        case .videoFormat:
            // A frame that waits belongs to the old format. It would go after the new format now.
            if video != nil {
                video = nil
                droppedVideo += 1
            }
            others.append(m)
        default:
            others.append(m)
        }
    }

    private mutating func breakChain() {
        chainBroken = true
        needsKeyframe = true
    }

    mutating func pop() -> LinkMessage? {
        if !others.isEmpty { return others.removeFirst() }
        defer { video = nil }
        return video
    }

    /// The encoder reads and clears the flag.
    mutating func takeNeedsKeyframe() -> Bool {
        defer { needsKeyframe = false }
        return needsKeyframe
    }
}
