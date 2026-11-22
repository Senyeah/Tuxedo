// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

typealias P = ScreenLinkPolicy

@main
struct ScreenLinkPolicyTests {
    static func check(_ c: Bool, _ m: String) { if !c { fatalError(m) } }

    /// A policy with a running machine, one paired peer, and one linked iPad (1488 x 2266).
    static func linked(now: TimeInterval = 100) -> P {
        var p = P()
        _ = p.machine(running: true, now: now)
        _ = p.peers(count: 1)
        check(p.incoming(), "accepts the first connection")
        check(p.listenCommands() == [.listen(false)], "a link stops the listeners")
        _ = p.hello(version: LinkMessage.protocolVersion, width: 1488, height: 2266, hevc: true, now: now)
        return p
    }

    static func main() {
        let v = LinkMessage.protocolVersion

        // Listening: only while a machine runs, a peer is paired, and the picture is not taken back.
        do {
            var p = P()
            check(p.peers(count: 1).isEmpty, "no listener before the machine runs")
            check(p.machine(running: true, now: 0) == [.listen(true)], "machine starts: listen")
            check(p.machine(running: true, now: 0).isEmpty, "no repeat")
            check(p.peers(count: 0) == [.listen(false)], "last peer forgotten: stop")
            check(p.peers(count: 2) == [.listen(true)], "peer paired: listen")
            check(p.takeBack(true, now: 1) == [.listen(false)], "taken back: stop listening")
            check(!p.incoming(), "taken back refuses")
            check(p.takeBack(false, now: 2) == [.listen(true)], "sent again: listen")
            check(p.machine(running: false, now: 3) == [.listen(false)], "machine stops: stop")
            check(!p.incoming(), "no machine refuses")
        }

        // The log's reasons: why input is dropped and why a connection is refused. The phone's input mode plays no part.
        do {
            var p = P()
            check(p.refusalReason == "machine not running" && p.inputGateReason == "link not active (idle)", "idle reasons")
            _ = p.machine(running: true, now: 0)
            check(p.refusalReason == "no paired iPad", "no peers")
            _ = p.peers(count: 1)
            check(p.refusalReason == nil, "would accept")
            _ = p.incoming()
            check(p.refusalReason == "a link is already waitingHello", "busy")
            _ = p.hello(version: LinkMessage.protocolVersion, width: 100, height: 100, hevc: true, now: 1)
            check(p.acceptsInput && p.inputGateReason == nil, "input flows on an active link")
            _ = p.guestHidden(true, now: 2)
            check(!p.acceptsInput && p.inputGateReason == "guest hidden", "hidden guest gates input")
            check(p.input(.touchFrame).isEmpty, "gated input makes no command")
            _ = p.guestHidden(false, now: 3)
            _ = p.appActive(false, now: 4)
            check(p.acceptsInput, "a phone in the background does not gate input")
        }

        // One iPad at a time.
        do {
            var p = P()
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1)
            check(p.incoming(), "first accepted")
            check(!p.incoming(), "second refused while the first handshakes")
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 1)
            check(!p.incoming(), "second refused while active")
            _ = p.closed(now: 2)
            check(p.incoming(), "accepted again after the end")
        }

        // No listener while linked: it stops when a connection is taken, and starts again when the link ends.
        do {
            var p = P()
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1)
            check(p.listening, "listening before a link")
            check(p.incoming(), "accepted")
            check(p.listenCommands() == [.listen(false)] && !p.listening, "listeners stop at once")
            check(p.listenCommands().isEmpty, "no repeat")
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 1)
            check(!p.listening, "none while active")
            check(p.peers(count: 2).isEmpty && !p.listening, "a new peer does not start a listener while linked")
            let c = p.closed(now: 2)
            check(c.last == .listen(true) && p.listening, "the link ends: listen again \(c)")
            // A hello that fails ends the link too.
            check(p.incoming(), "again")
            _ = p.listenCommands()
            let f = p.hello(version: 99, width: 1000, height: 800, hevc: true, now: 3)
            check(f.last == .listen(true), "a refused hello ends the link and listens again: \(f)")
            // The owner takes the picture back: the link ends and no listener starts.
            check(p.incoming(), "again 2")
            _ = p.listenCommands()
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 4)
            let t = p.takeBack(true, now: 5)
            check(!t.contains(.listen(true)) && !p.listening, "taken back: stays off")
            check(p.takeBack(false, now: 6) == [.listen(true)], "sent again: listens")
            // The machine stops while linked: no listener command is needed, none is running.
            check(p.incoming(), "again 3")
            _ = p.listenCommands()
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 7)
            let m = p.machine(running: false, now: 8)
            check(!m.contains(.listen(true)) && !p.listening, "machine stop while linked")
        }

        // The bitrate: the iPad's value, clamped, for this link only.
        do {
            var p = P()
            check(p.bitrate == 12_000_000, "default 12 Mbit/s")
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1)
            check(p.videoBitrate(20_000_000).isEmpty, "no link, no command")
            _ = p.incoming(); _ = p.listenCommands()
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 1)
            check(p.videoBitrate(20_000_000) == [.setBitrate(20_000_000)] && p.bitrate == 20_000_000, "set")
            check(p.videoBitrate(20_000_000).isEmpty, "same value: no command")
            check(p.videoBitrate(0) == [.setBitrate(1_000_000)], "clamped up")
            check(p.videoBitrate(UInt32.max) == [.setBitrate(60_000_000)] && p.bitrate == 60_000_000, "clamped down")
            _ = p.closed(now: 2)
            check(p.bitrate == 12_000_000, "the next link starts at the default")
        }

        // The colour mode: 4:2:0 until the iPad asks, any non-zero value is 4:2:2, for this link only.
        do {
            var p = P()
            check(p.chroma == 0, "default 4:2:0")
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1)
            check(p.videoChroma(1).isEmpty && p.chroma == 0, "no link, no command")
            _ = p.incoming(); _ = p.listenCommands()
            _ = p.hello(version: v, width: 1000, height: 800, hevc: true, now: 1)
            check(p.videoChroma(0).isEmpty, "same mode: no command")
            check(p.videoChroma(1) == [.setChroma(1)] && p.chroma == 1, "4:2:2")
            check(p.videoChroma(1).isEmpty, "same mode again: no command")
            check(p.videoChroma(7).isEmpty && p.chroma == 1, "any non-zero value is 4:2:2")
            check(p.videoChroma(0) == [.setChroma(0)] && p.chroma == 0, "back to 4:2:0")
            _ = p.videoChroma(1)
            _ = p.closed(now: 2)
            check(p.chroma == 0, "the next link starts at 4:2:0")
        }

        // The fast input path: tracking only, and the same gate.
        do {
            var p = linked()
            check(p.track(.key(usage: 7, down: true)) && p.heldKeys == [7], "tracked")
            check(p.track(.touch(slot: 2, phase: 0, x: 1, y: 1)) && p.contacts == [2], "contact tracked")
            _ = p.guestHidden(true, now: 5)
            check(!p.track(.touchFrame), "gated")
        }

        // Connect: target, plug, media, running, key frame, in this order.
        do {
            var p = P()
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1); _ = p.incoming()
            let c = p.hello(version: v, width: 2266, height: 1488, hevc: true, now: 5)
            check(c == [.addTarget(width: 2266, height: 1488, scale: 0), .plug(true), .startMedia, .sending(true), .send(.state(.running)), .keyframe], "connect: \(c)")
            check(p.hasPicture && p.plugged && p.mediaOn, "state after connect")
            // A new hello with another size only moves the target.
            check(p.hello(version: v, width: 1488, height: 2266, hevc: true, now: 6) == [.updateTarget(width: 1488, height: 2266, scale: 0)], "size change")
            check(p.hello(version: v, width: 1488, height: 2266, hevc: true, now: 7).isEmpty, "same size: nothing")
            // The scale alone changes the target too, and a bad scale counts as none.
            check(p.hello(version: v, width: 1488, height: 2266, scale: 1.5, hevc: true, now: 8) == [.updateTarget(width: 1488, height: 2266, scale: 1.5)], "scale change")
            check(p.scale == 1.5 && p.hello(version: v, width: 1488, height: 2266, scale: 1.5, hevc: true, now: 9).isEmpty, "same scale: nothing")
            check(p.hello(version: v, width: 1000, height: 800, scale: 2, hevc: true, now: 10) == [.updateTarget(width: 1000, height: 800, scale: 2)], "size and scale together")
            check(p.hello(version: v, width: 1000, height: 800, scale: .nan, hevc: true, now: 11) == [.updateTarget(width: 1000, height: 800, scale: 0)], "NaN is no scale")
            check(P.validScale(0.5) == 0 && P.validScale(5) == 0 && P.validScale(1) == 1 && P.validScale(4) == 4, "scale range")
            _ = p.closed(now: 12)
            check(p.scale == 0, "the scale resets with the link")
        }
        do {
            var p = P()
            _ = p.machine(running: true, now: 0); _ = p.peers(count: 1); _ = p.incoming()
            let c = p.hello(version: v, width: 2064, height: 2752, scale: 2, hevc: true, now: 5)
            check(c.first == .addTarget(width: 2064, height: 2752, scale: 2), "the first hello carries the scale")
        }

        // An unsupported version, no HEVC, or an empty size ends the link before it starts.
        do {
            for (ver, w, h, hevc) in [(UInt16(9), UInt32(10), UInt32(10), true), (v, 10, 10, false), (v, 0, 10, true)] {
                var p = P()
                _ = p.machine(running: true, now: 0); _ = p.peers(count: 1); _ = p.incoming()
                check(p.hello(version: ver, width: w, height: h, hevc: hevc, now: 1) == [.closeConnection(flush: false)], "bad hello closes")
                check(p.phase == .idle && !p.plugged, "idle again")
            }
        }

        // Session lock: frames stop, hidden is sent, input is released and then dropped. Unlock: running and a key frame.
        do {
            var p = linked()
            _ = p.input(.key(usage: 4, down: true)); _ = p.input(.key(usage: 5, down: true))
            _ = p.input(.mouse(dx: 1, dy: 1, buttons: 3, wheel: 0, pan: 0))
            _ = p.input(.touch(slot: 2, phase: 0, x: 1, y: 1))
            let c = p.guestHidden(true, now: 110)
            check(c == [.sending(false), .send(.state(.hidden)),
                        .input(.key(usage: 4, down: false)), .input(.key(usage: 5, down: false)),
                        .input(.mouse(dx: 0, dy: 0, buttons: 0, wheel: 0, pan: 0)), .input(.touchCancel)], "hidden: \(c)")
            check(p.input(.key(usage: 4, down: true)).isEmpty && p.input(.touch(slot: 0, phase: 0, x: 0, y: 0)).isEmpty, "input dropped while hidden")
            check(p.heldKeys.isEmpty, "nothing tracked while hidden")
            check(p.guestHidden(false, now: 111) == [.sending(true), .send(.state(.running)), .keyframe], "unhidden")
            check(!p.input(.key(usage: 4, down: true)).isEmpty, "input again")
        }

        // Phone app not active: paused, then running with a key frame. After 30 s the link closes.
        do {
            var p = linked()
            check(p.appActive(false, now: 200) == [.sending(false), .send(.state(.paused))], "inactive: paused")
            check(p.nextWake == 230, "wake at 30 s")
            check(p.tick(now: 229.9).isEmpty, "not yet")
            check(p.appActive(true, now: 210) == [.sending(true), .send(.state(.running)), .keyframe], "active again")
            check(p.nextWake == nil, "no wake")
            _ = p.appActive(false, now: 300)
            let c = p.tick(now: 330)
            check(c.suffix(2) == [.closeConnection(flush: false), .listen(true)] && c.contains(.plug(false)) && c.contains(.removeTarget), "30 s closes: \(c)")
            check(p.phase == .idle, "idle after the timeout")
        }

        // Hidden while inactive, then active: still hidden.
        do {
            var p = linked()
            _ = p.appActive(false, now: 1)
            _ = p.guestHidden(true, now: 2)
            check(p.appActive(true, now: 3).isEmpty, "back to active, but hidden: nothing to send")
            check(p.guestHidden(false, now: 4) == [.sending(true), .send(.state(.running)), .keyframe], "then running")
        }

        // A wired monitor takes the picture: media stops, the iPad is paused. It returns: media, running, key frame.
        do {
            var p = linked()
            _ = p.input(.key(usage: 7, down: true))
            let c = p.routed(false, now: 20)
            check(c == [.stopMedia, .sending(false), .send(.state(.paused)), .input(.key(usage: 7, down: false))], "routed away: \(c)")
            check(!p.hasPicture && p.plugged, "no picture, still plugged")
            check(p.routed(true, now: 21) == [.startMedia, .sending(true), .send(.state(.running)), .keyframe], "routed back")
        }

        // Disconnect order: input released, unplug, media stopped, target removed, then the connection closes.
        do {
            var p = linked(now: 100)
            _ = p.input(.key(usage: 9, down: true))
            _ = p.input(.mouse(dx: 0, dy: 0, buttons: 1, wheel: 0, pan: 0))
            _ = p.input(.touch(slot: 1, phase: 1, x: 5, y: 5))
            let c = p.closed(now: 150)
            check(c == [.input(.key(usage: 9, down: false)), .input(.mouse(dx: 0, dy: 0, buttons: 0, wheel: 0, pan: 0)), .input(.touchCancel),
                        .plug(false), .stopMedia, .removeTarget, .closeConnection(flush: false), .listen(true)], "disconnect: \(c)")
            check(p.closed(now: 151).isEmpty, "a second close does nothing")
        }

        // Machine stop: stopped first, then the rest, and the close waits for the message.
        do {
            var p = linked()
            let c = p.machine(running: false, now: 300)
            check(c.first == .send(.state(.stopped)) && c.contains(.plug(false)) && c.contains(.stopMedia) && c.contains(.removeTarget)
                  && c.last == .closeConnection(flush: true), "machine stop: \(c)")
        }

        // Take the picture back: a close, and no new connection until it is sent again.
        do {
            var p = linked()
            let c = p.takeBack(true, now: 50)
            check(c.contains(.closeConnection(flush: false)) && c.contains(.removeTarget) && c.last == .closeConnection(flush: false), "take back: \(c)")
            check(!p.incoming(), "refused while taken back")
            _ = p.takeBack(false, now: 51)
            check(p.incoming(), "accepted after sending again")
        }

        // At least 500 ms between an unplug and the next plug.
        do {
            var p = linked(now: 100)
            _ = p.closed(now: 200)
            check(p.incoming(), "reconnect")
            let c = p.hello(version: v, width: 800, height: 600, hevc: true, now: 200.2)
            check(!c.contains(.plug(true)) && p.plugPending && !p.plugged, "plug waits: \(c)")
            check(p.nextWake == 200.5, "wake at the end of the gap")
            check(p.tick(now: 200.4).isEmpty, "too early")
            check(p.tick(now: 200.5) == [.plug(true)] && p.plugged && !p.plugPending, "plugs after the gap")
            _ = p.closed(now: 300)
            check(p.incoming(), "again")
            let e = p.hello(version: v, width: 800, height: 600, hevc: true, now: 300.3)
            check(!e.contains(.plug(true)) && p.plugPending, "gap counts from the unplug at 300")
            // Closed while the plug waits: nothing to unplug, and the gap still counts from the last real unplug.
            let f = p.closed(now: 300.35)
            check(!f.contains(.plug(false)), "no unplug for a plug that never happened")
            check(p.tick(now: 400).isEmpty, "no leftover work")
            check(p.incoming(), "again 2")
            let g = p.hello(version: v, width: 800, height: 600, hevc: true, now: 301)
            check(g.contains(.plug(true)), "plugs at once when the gap has passed")
        }

        // Input: dropped before a link; tracked while held.
        do {
            var p = P()
            check(p.input(.key(usage: 4, down: true)).isEmpty, "no link, no input")
            p = linked()
            check(p.input(.key(usage: 4, down: true)) == [.input(.key(usage: 4, down: true))], "key down passes")
            check(p.heldKeys == [4], "held")
            _ = p.input(.key(usage: 4, down: false))
            check(p.heldKeys.isEmpty, "released")
            _ = p.input(.touch(slot: 3, phase: 0, x: 0, y: 0)); _ = p.input(.touch(slot: 3, phase: 1, x: 1, y: 1))
            check(p.contacts == [3], "contact down")
            _ = p.input(.touch(slot: 3, phase: 2, x: 1, y: 1))
            check(p.contacts.isEmpty, "contact up")
            _ = p.input(.mouse(dx: 1, dy: 2, buttons: 5, wheel: 120, pan: 0))
            check(p.buttons == 5, "mask kept")
            _ = p.input(.mouse(dx: 0, dy: 0, buttons: 0, wheel: 0, pan: 0))
            check(p.closed(now: 500).first == .plug(false), "nothing to release when nothing is held")
        }
        print("screen link policy: ok")
    }
}
