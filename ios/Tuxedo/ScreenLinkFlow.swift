// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Which presented frames go to the encoder. Pure: the caller gives the facts and the clock.
/// A frame goes in only when the link has no video frame waiting and fewer than `maxInFlight` frames are between the
/// encoder and the iPad's acknowledgement. Else the frame is skipped and kept as the stale picture, and the newest
/// skipped frame is encoded when the link frees. No frame is dropped by the link queue in normal use.
struct VideoFlow<Frame> {
    /// Frames in the encoder, on the way, or waiting for the iPad's ack.
    static var maxInFlight: Int { 2 }
    /// An ack that does not come in this time is taken as lost.
    static var ackTimeout: TimeInterval { 1 }
    /// A frame that does not leave the encoder in this time is taken as lost.
    static var encoderTimeout: TimeInterval { 0.5 }

    private struct Sent {
        let pts: UInt64
        let at: TimeInterval
    }

    /// The newest skipped frame: the picture on the iPad is older than this.
    private(set) var stale: Frame?
    private(set) var submitted: UInt64 = 0
    private(set) var skipped: UInt64 = 0
    /// `skipped` by reason. Link: a frame was not yet handed to the network. Window: acks alone fill the window.
    /// Encoder: else, frames in the encoder take part of the window.
    private(set) var skippedLink: UInt64 = 0
    private(set) var skippedWindow: UInt64 = 0
    private(set) var skippedEncoder: UInt64 = 0
    private(set) var replaced: UInt64 = 0
    private(set) var ackTimeouts: UInt64 = 0
    private(set) var encoderStalls: UInt64 = 0
    /// False once acks timed out and none ever came: an iPad that does not ack. The ack window is then not used.
    private(set) var acksWork = true
    /// Send to ack, for the window since `takeAckWindow`.
    private(set) var ackDelay = DelayStats()
    private var delivered: UInt64 = 0
    private var pendingSince: TimeInterval?
    private var unacked: [Sent] = []
    private var anyAck = false

    /// Frames given to the encoder and not yet out of it.
    private func inEncoder(dropped: UInt64) -> Int {
        let n = Int64(submitted) - Int64(delivered) - Int64(dropped)
        return Int(max(n, 0))
    }

    /// Frames between the encoder and the iPad, from the sink call to the ack.
    func inFlight(encoderDropped: UInt64) -> Int {
        inEncoder(dropped: encoderDropped) + (acksWork ? unacked.count : 0)
    }

    private mutating func refresh(encoderDropped: UInt64, now: TimeInterval) {
        if let since = pendingSince, inEncoder(dropped: encoderDropped) > 0, now - since > Self.encoderTimeout {
            delivered = submitted &- encoderDropped
            encoderStalls += 1
            pendingSince = nil
        }
        let before = unacked.count
        unacked.removeAll { now - $0.at > Self.ackTimeout }
        if unacked.count != before {
            ackTimeouts += 1
            if !anyAck { acksWork = false }
        }
    }

    private mutating func submit(_ f: Frame, encoderDropped: UInt64, now: TimeInterval) -> Frame {
        if inEncoder(dropped: encoderDropped) == 0 { pendingSince = now }
        submitted += 1
        return f
    }

    /// A frame was presented. `submit` goes to the encoder. `discard` is an older stale frame that the caller releases.
    mutating func offer(_ f: Frame, linkBusy: Bool, encoderDropped: UInt64, now: TimeInterval) -> (submit: Frame?, discard: Frame?) {
        refresh(encoderDropped: encoderDropped, now: now)
        let old = stale
        if !linkBusy, inFlight(encoderDropped: encoderDropped) < Self.maxInFlight {
            stale = nil
            return (submit(f, encoderDropped: encoderDropped, now: now), old)
        }
        skipped += 1
        if linkBusy {
            skippedLink += 1
        } else if acksWork, unacked.count >= Self.maxInFlight {
            skippedWindow += 1
        } else {
            skippedEncoder += 1
        }
        stale = f
        if old != nil { replaced += 1 }
        return (nil, old)
    }

    /// The link or the encoder or the ack freed room: the stale frame, if one waits and there is room. Else nil.
    mutating func takeStale(linkBusy: Bool, encoderDropped: UInt64, now: TimeInterval) -> Frame? {
        refresh(encoderDropped: encoderDropped, now: now)
        guard let f = stale, !linkBusy, inFlight(encoderDropped: encoderDropped) < Self.maxInFlight else { return nil }
        stale = nil
        return submit(f, encoderDropped: encoderDropped, now: now)
    }

    /// The stale frame, taken away to release it (the media stops, or frames stop passing).
    mutating func clearStale() -> Frame? {
        defer { stale = nil }
        return stale
    }

    /// A frame left the encoder and went to the link.
    mutating func encoderOutput(pts: UInt64, now: TimeInterval) {
        delivered += 1
        pendingSince = now
        unacked.append(Sent(pts: pts, at: now))
    }

    /// The iPad handled the frame with this pts and every one before it. Returns the delay of the acked frame.
    @discardableResult
    mutating func ack(pts: UInt64, now: TimeInterval) -> TimeInterval? {
        anyAck = true
        acksWork = true
        guard let i = unacked.lastIndex(where: { $0.pts <= pts }) else { return nil }
        let delay = now - unacked[i].at
        unacked.removeSubrange(0...i)
        ackDelay.add(delay)
        return delay
    }

    /// The ack delays since the last call.
    mutating func takeAckWindow() -> DelayStats {
        defer { ackDelay = DelayStats() }
        return ackDelay
    }
}
