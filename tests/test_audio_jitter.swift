// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct AudioJitterTests {
    static func check(_ c: Bool, _ m: String) { guard c else { fatalError(m) } }

    /// Interleaved s16le: a constant value, `frames` frames.
    static func chunk(_ frames: Int, channels: Int = 2, value: Int16 = 8192) -> Data {
        var d = Data()
        for _ in 0..<(frames * channels) { withUnsafeBytes(of: value.littleEndian) { d.append(contentsOf: $0) } }
        return d
    }

    static func push(_ c: inout AudioJitterCore, _ d: Data, at t: TimeInterval) {
        d.withUnsafeBytes { c.pushS16($0, now: t) }
    }

    static func render(_ c: inout AudioJitterCore, _ frames: Int) -> [Float] {
        var out = [Float](repeating: 9, count: frames * c.channels)
        out.withUnsafeMutableBufferPointer { c.render($0.baseAddress!, frames: frames) }
        return out
    }

    static func main() {
        target()
        policy()
        core()
        print("audio jitter tests passed")
    }

    static func target() {
        var t = AudioJitterTarget()
        check(t.targetMs == 120, "starts at 120 ms")
        check(AudioJitterTarget.required(forGapMs: 10) == 80, "floor 80")
        check(AudioJitterTarget.required(forGapMs: 200) == 270, "200 ms gap: 270")
        check(AudioJitterTarget.required(forGapMs: 5000) == 400, "cap 400")
        // calm: 10 ms chunks, the target falls 10 ms a second to 80
        var now = 1000.0
        for _ in 0..<100 { t.arrival(at: now); t.tick(now: now); now += 0.01 }
        check(abs(t.targetMs - 110) < 0.5, "1 s calm: -10 ms (\(t.targetMs))")
        for _ in 0..<1000 { t.arrival(at: now); t.tick(now: now); now += 0.01 }
        check(t.targetMs == 80, "calm: 80 (\(t.targetMs))")
        // a 200 ms gap grows it at once
        now += 0.19
        t.arrival(at: now)
        check(abs(t.targetMs - 270) < 0.01, "gap grows at once (\(t.targetMs))")
        check(abs(t.largestGapMs(now: now) - 200) < 1, "largest gap")
        // it holds for 10 s, then falls
        for _ in 0..<500 { now += 0.01; t.arrival(at: now); t.tick(now: now) }
        check(abs(t.targetMs - 270) < 0.01, "held while the gap is in the window (\(t.targetMs))")
        for _ in 0..<1200 { now += 0.01; t.arrival(at: now); t.tick(now: now) }
        check(t.targetMs < 270 && t.targetMs >= 80, "falls after the window (\(t.targetMs))")
        var u = AudioJitterTarget()
        u.underrun(now: nil)
        check(u.targetMs == 140, "underrun: +20 ms (\(u.targetMs))")
        for _ in 0..<30 { u.underrun(now: nil) }
        check(u.targetMs == 400, "underrun cap")
    }

    static func policy() {
        check(AudioFillPolicy.overrunDrop(fill: 7200, targetFrames: 5760, rate: 48000) == 0, "at target + 150 ms: no drop")
        check(AudioFillPolicy.overrunDrop(fill: 13000, targetFrames: 5760, rate: 48000) == 7240, "above: down to the target")
        check(AudioFillPolicy.driftPPM(errorMs: 10) == 0 && AudioFillPolicy.driftPPM(errorMs: -15) == 0, "dead band")
        check(AudioFillPolicy.driftPPM(errorMs: 25) == 200 && AudioFillPolicy.driftPPM(errorMs: -25) == -200, "sign and size")
        check(AudioFillPolicy.driftPPM(errorMs: 1000) == 3000, "cap")
        check(AudioFillPolicy.ramp(1, of: 4) == 0.25 && AudioFillPolicy.ramp(9, of: 4) == 1, "ramp")
    }

    static func core() {
        let rate = 48000
        var c = AudioJitterCore(rate: rate, channels: 2)
        check(c.fadeFrames == 240, "5 ms is 240 frames")
        // buffering: silence until 120 ms
        var t = 100.0
        push(&c, chunk(480), at: t)
        check(render(&c, 100).allSatisfy { $0 == 0 } && !c.isPlaying, "silence while it fills")
        for _ in 0..<11 { t += 0.01; push(&c, chunk(480), at: t) }
        check(c.fillFrames == 5760, "12 chunks = 120 ms")
        let first = render(&c, 480)
        check(c.isPlaying, "plays at the target")
        check(first[0] < 0.01 && abs(first[2 * 239] - 0.25) < 0.01 && abs(first[2 * 400] - 0.25) < 1e-6, "fade-in over 5 ms, then full")
        // steady play: push and render 10 ms at a time keeps the fill, no underrun
        for _ in 0..<200 { t += 0.01; push(&c, chunk(480), at: t); _ = render(&c, 480) }
        check(c.underruns == 0 && c.overruns == 0, "steady: no underrun, no overrun")
        check(abs(c.fillMs - 120) < 25, "fill near the target (\(c.fillMs))")

        // 200 ms radio gap: the target was 120 ms, so it runs dry
        var d = AudioJitterCore(rate: rate, channels: 1)
        t = 200
        for _ in 0..<13 { t += 0.01; push(&d, chunk(480, channels: 1), at: t) }
        _ = render(&d, 480)
        for _ in 0..<5 { t += 0.01; push(&d, chunk(480, channels: 1), at: t); _ = render(&d, 480) }
        for _ in 0..<20 { _ = render(&d, 480) } // 200 ms with no push
        check(d.underruns == 1, "one underrun (\(d.underruns))")
        check(d.targetMs > 130, "target grew after the underrun (\(d.targetMs))")
        t += 0.2
        push(&d, chunk(480, channels: 1), at: t)
        check(d.targetMs >= 269, "the late chunk shows the gap: target covers it (\(d.targetMs))")

        // the fade out: no jump larger than the 5 ms ramp allows
        var e = AudioJitterCore(rate: rate, channels: 1)
        t = 300
        for _ in 0..<13 { t += 0.01; push(&e, chunk(480, channels: 1, value: 16384), at: t) }
        _ = render(&e, 1000)
        _ = render(&e, 5240) // drains to empty
        check(e.fillFrames == 0, "empty")
        let tail = render(&e, 600)
        check(abs(tail[0] - 0.5) < 0.01 && tail[239] < 0.01 && tail[240] == 0 && tail.last == 0, "held value ramps to zero in 5 ms, then silence")
        for i in 1..<tail.count { check(abs(tail[i] - tail[i - 1]) < 0.5 / 200, "no click at \(i)") }
        // rebuffer to the target before it resumes
        for _ in 0..<10 { t += 0.01; push(&e, chunk(480, channels: 1, value: 16384), at: t) }
        check(render(&e, 480).allSatisfy { $0 == 0 } && !e.isPlaying, "waits for the new target")
        for _ in 0..<10 { t += 0.01; push(&e, chunk(480, channels: 1, value: 16384), at: t) }
        _ = render(&e, 480)
        check(e.isPlaying, "resumes at the target")

        // overrun: a big burst while playing drops to the target with a cross-fade
        var o = AudioJitterCore(rate: rate, channels: 1)
        t = 400
        for _ in 0..<12 { t += 0.01; push(&o, chunk(480, channels: 1, value: 8192), at: t) }
        _ = render(&o, 480)
        let before = o.droppedFrames
        t += 0.01
        push(&o, chunk(30000, channels: 1, value: -8192), at: t)
        check(o.overruns == 1, "overrun counted")
        check(o.fillFrames == o.targetFrames, "down to the target (\(o.fillFrames) vs \(o.targetFrames))")
        check(o.droppedFrames > before + 20000, "dropped counted")
        let x = render(&o, 600)
        check(abs(x[0] - 0.25) < 0.01, "starts at the old sound")
        check(abs(x[239] + 0.25) < 0.02 && abs(x[300] + 0.25) < 1e-6, "ends at the new sound after 5 ms")
        for i in 1..<x.count { check(abs(x[i] - x[i - 1]) < 0.01, "cross-fade is smooth at \(i)") }

        // drift: a fill held 40 ms above the target drops a few frames a second, never a jump
        var g = AudioJitterCore(rate: rate, channels: 1)
        t = 500
        for _ in 0..<16 { t += 0.01; push(&g, chunk(480, channels: 1), at: t) } // 160 ms, target 120
        var maxStep: Float = 0
        var prev: Float = 0
        for k in 0..<100 { // 1 s of 10 ms ticks, the sender at the exact rate
            let out = render(&g, 480)
            t += 0.01
            push(&g, chunk(480, channels: 1), at: t)
            if k > 0 { for v in out { maxStep = max(maxStep, abs(v - prev)); prev = v } }
            prev = out.last!
        }
        check(g.droppedFrames > 0 && g.droppedFrames < 120, "a few frames dropped (\(g.droppedFrames))")
        check(maxStep < 0.01, "constant tone has no jump (\(maxStep))")
        check(g.underruns == 0 && g.overruns == 0, "no underrun or overrun from drift correction")

        // too low: a 100 ms gap raised the target above the fill, so frames repeat and nothing runs dry
        var h = AudioJitterCore(rate: rate, channels: 1)
        t = 600
        for _ in 0..<12 { t += 0.01; push(&h, chunk(480, channels: 1), at: t) }
        _ = render(&h, 480)
        t += 0.1
        push(&h, chunk(480, channels: 1), at: t)
        check(h.targetMs > 140, "target grew to \(h.targetMs)")
        for _ in 0..<300 { _ = render(&h, 480); t += 0.01; push(&h, chunk(480, channels: 1), at: t) }
        check(h.repeatedFrames > 0 && h.repeatedFrames < 300 && h.underruns == 0, "repeats instead of running dry (\(h.repeatedFrames), \(h.underruns))")

        // s16 conversion: stereo order, a cut tail, an empty push, the capacity
        var s = AudioJitterCore(rate: 100, channels: 2)
        var d2 = Data()
        for f in 0..<20 {
            withUnsafeBytes(of: Int16(f * 100).littleEndian) { d2.append(contentsOf: $0) }
            withUnsafeBytes(of: Int16(-f * 100).littleEndian) { d2.append(contentsOf: $0) }
        }
        push(&s, d2 + Data([1]), at: 1)
        check(s.fillFrames == 20, "trailing byte cut")
        let r = render(&s, 4)
        check(r[2 * 3] > 0 && r[2 * 3 + 1] < 0 && abs(r[2 * 3] + r[2 * 3 + 1]) < 1e-6, "left then right")
        var m = AudioJitterCore(rate: 100, channels: 1)
        push(&m, Data(), at: 1)
        check(m.fillFrames == 0, "empty push")
        var big = AudioJitterCore(rate: 100, channels: 1)
        var data = Data()
        for f in 0..<300 { withUnsafeBytes(of: Int16(f).littleEndian) { data.append(contentsOf: $0) } }
        push(&big, data, at: 1)
        check(big.fillFrames <= 100, "capacity is one second (\(big.fillFrames))")
    }
}
