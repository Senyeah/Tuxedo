// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The backpressure decision: which presented frames go to the encoder. Pure, with a clock the test moves.

typealias Flow = VideoFlow<Int>

@main
struct ScreenLinkFlowTests {
    static func check(_ c: Bool, _ m: String) { if !c { fatalError(m) } }

    static func main() {
        // A free link and an empty pipeline: every frame goes in until two are in flight.
        do {
            var f = Flow()
            let a = f.offer(1, linkBusy: false, encoderDropped: 0, now: 0)
            check(a.submit == 1 && a.discard == nil, "first frame goes in")
            let b = f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.016)
            check(b.submit == 2, "second frame goes in: two in flight is allowed")
            let c = f.offer(3, linkBusy: false, encoderDropped: 0, now: 0.032)
            check(c.submit == nil && f.stale == 3 && f.skipped == 1, "third is skipped and kept")
            let d = f.offer(4, linkBusy: false, encoderDropped: 0, now: 0.048)
            check(d.submit == nil && d.discard == 3 && f.stale == 4 && f.replaced == 1, "the newest skipped frame replaces the older one")
        }

        // The link has a video frame waiting: nothing goes in, whatever the pipeline holds.
        do {
            var f = Flow()
            let a = f.offer(1, linkBusy: true, encoderDropped: 0, now: 0)
            check(a.submit == nil && f.stale == 1 && f.submitted == 0, "busy link: skipped")
            check(f.takeStale(linkBusy: true, encoderDropped: 0, now: 0.01) == nil, "still busy: still stale")
            check(f.takeStale(linkBusy: false, encoderDropped: 0, now: 0.02) == 1 && f.stale == nil && f.submitted == 1, "link free: the stale frame goes in")
            check(f.takeStale(linkBusy: false, encoderDropped: 0, now: 0.03) == nil, "nothing stale: nothing")
        }

        // Frames out of the encoder wait for the iPad's ack: two unacked frames close the door.
        do {
            var f = Flow()
            check(f.offer(1, linkBusy: false, encoderDropped: 0, now: 0).submit == 1, "1 in")
            f.encoderOutput(pts: 100, now: 0.005)
            check(f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.016).submit == 2, "2 in")
            f.encoderOutput(pts: 200, now: 0.021)
            check(f.inFlight(encoderDropped: 0) == 2, "two unacked")
            check(f.offer(3, linkBusy: false, encoderDropped: 0, now: 0.032).submit == nil, "no ack yet: 3 is skipped")
            let d = f.ack(pts: 100, now: 0.040)
            check(d != nil && abs(d! - 0.035) < 1e-9, "ack delay is the time from the encoder output")
            check(f.takeStale(linkBusy: false, encoderDropped: 0, now: 0.041) == 3, "after the ack the newest skipped frame goes in")
            // A later ack covers every frame before it.
            f.encoderOutput(pts: 300, now: 0.05)
            check(f.ack(pts: 300, now: 0.06) != nil && f.inFlight(encoderDropped: 0) == 0, "an ack covers the earlier frames")
            let w = f.takeAckWindow()
            check(w.count == 2 && abs(w.max - 0.035) < 1e-9, "window: two delays, max 35 ms")
            check(f.takeAckWindow().count == 0, "the window starts again")
        }

        // The encoder drops a frame: it no longer counts as in flight.
        do {
            var f = Flow()
            _ = f.offer(1, linkBusy: false, encoderDropped: 0, now: 0)
            _ = f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.01)
            check(f.offer(3, linkBusy: false, encoderDropped: 0, now: 0.02).submit == nil, "two in the encoder: skipped")
            check(f.offer(4, linkBusy: false, encoderDropped: 1, now: 0.03).submit == 4, "the encoder dropped one: room")
        }

        // A frame that never leaves the encoder frees its place after 0.5 s.
        do {
            var f = Flow()
            _ = f.offer(1, linkBusy: false, encoderDropped: 0, now: 0)
            _ = f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.01)
            check(f.offer(3, linkBusy: false, encoderDropped: 0, now: 0.4).submit == nil, "not yet")
            check(f.offer(4, linkBusy: false, encoderDropped: 0, now: 0.6).submit == 4 && f.encoderStalls == 1, "stall: the place is freed")
        }

        // An ack that never comes frees its place after 1 s, and an iPad that never acks is not waited for.
        do {
            var f = Flow()
            for i in 0..<2 {
                _ = f.offer(i, linkBusy: false, encoderDropped: 0, now: Double(i) * 0.01)
                f.encoderOutput(pts: UInt64(i + 1) * 100, now: Double(i) * 0.01 + 0.005)
            }
            check(f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.5).submit == nil, "waiting for acks")
            check(f.offer(3, linkBusy: false, encoderDropped: 0, now: 1.2).submit == 3, "ack timeout: the window opens")
            check(f.ackTimeouts == 1 && !f.acksWork, "no ack ever came: acks are off")
            // From now on the window is not used (an old iPad). Only the encoder counts.
            f.encoderOutput(pts: 400, now: 1.21)
            _ = f.offer(4, linkBusy: false, encoderDropped: 0, now: 1.22)
            f.encoderOutput(pts: 500, now: 1.23)
            check(f.offer(5, linkBusy: false, encoderDropped: 0, now: 1.24).submit == 5, "without acks the window is ignored")
            // The first ack turns the window on again.
            f.ack(pts: 500, now: 1.3)
            check(f.acksWork, "an ack turns acks on")
        }

        // Stale frames: clearStale gives the frame back once, to release it.
        do {
            var f = Flow()
            _ = f.offer(1, linkBusy: true, encoderDropped: 0, now: 0)
            check(f.clearStale() == 1 && f.stale == nil && f.clearStale() == nil, "clearStale gives it back once")
        }

        // A throttled link: 600 frames at 60 per second, the link takes one frame per 50 ms, acks 30 ms after the output.
        // No frame is submitted while the link is busy, the newest skipped frame is always the one sent when it frees,
        // and nothing is lost behind it.
        do {
            var f = Flow()
            var t = 0.0
            var nextFree = 0.0 // the link takes a new frame from this time on
            var sentFrames: [Int] = []
            var acks: [(at: Double, pts: UInt64)] = []
            var sentWhileBusy = 0
            func linkBusy(_ now: Double) -> Bool { now < nextFree }
            func send(_ frame: Int, _ now: Double) {
                if linkBusy(now) { sentWhileBusy += 1 }
                nextFree = now + 0.05
                sentFrames.append(frame)
                f.encoderOutput(pts: UInt64(frame), now: now)
                acks.append((now + 0.03, UInt64(frame)))
            }
            var freed = 0.0
            for i in 0..<600 {
                t = Double(i) / 60
                // Acks and the link freeing come before the frame of this tick.
                for a in acks where a.at <= t { f.ack(pts: a.pts, now: a.at) }
                acks.removeAll { $0.at <= t }
                if freed < nextFree, nextFree <= t {
                    freed = nextFree
                    if let s = f.takeStale(linkBusy: false, encoderDropped: 0, now: freed) { send(s, freed) }
                }
                let r = f.offer(i, linkBusy: linkBusy(t), encoderDropped: 0, now: t)
                if let s = r.submit { send(s, t) }
            }
            check(sentWhileBusy == 0, "nothing sent while the link was busy")
            check(sentFrames == sentFrames.sorted() && Set(sentFrames).count == sentFrames.count, "frames go out in order, none twice")
            check(f.skipped > 300, "a slow link makes skips: \(f.skipped)")
            check(sentFrames.count > 100 && sentFrames.count < 300, "about one frame per 50 ms: \(sentFrames.count)")
            // After the last tick the newest frame (599) is either sent or still the stale one.
            check(sentFrames.last == 599 || f.stale == 599, "the newest frame is the one that goes next: last sent \(sentFrames.last ?? -1), stale \(f.stale ?? -1)")
        }
        // Skips by reason: link busy, acks fill the window, or the encoder holds frames.
        do {
            var f = Flow()
            _ = f.offer(1, linkBusy: true, encoderDropped: 0, now: 0)
            check(f.skippedLink == 1 && f.skippedWindow == 0 && f.skippedEncoder == 0, "link busy")
            _ = f.offer(2, linkBusy: false, encoderDropped: 0, now: 0.01)
            _ = f.offer(3, linkBusy: false, encoderDropped: 0, now: 0.02)
            _ = f.offer(4, linkBusy: false, encoderDropped: 0, now: 0.03)
            check(f.skippedEncoder == 1 && f.skippedWindow == 0 && f.skipped == 2, "two frames in the encoder: encoder busy")
            f.encoderOutput(pts: 10, now: 0.04)
            f.encoderOutput(pts: 20, now: 0.05)
            _ = f.offer(5, linkBusy: false, encoderDropped: 0, now: 0.06)
            check(f.skippedWindow == 1 && f.skippedLink == 1 && f.skippedEncoder == 1 && f.skipped == 3, "two unacked: window full")
            check(f.skippedLink + f.skippedWindow + f.skippedEncoder == f.skipped, "the reasons add up")
        }
        print("screen link flow: ok")
    }
}
