// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Heap floats that a value type can share. One owner writes at a time.
final class AudioSamples {
    let p: UnsafeMutablePointer<Float>
    let count: Int

    init(count: Int) {
        self.count = max(count, 1)
        p = .allocate(capacity: self.count)
        p.initialize(repeating: 0, count: self.count)
    }

    deinit { p.deallocate() }
}

/// The jitter buffer's target delay. It follows the largest gap between chunk arrivals in the last 10 s.
struct AudioJitterTarget {
    static let startMs = 120.0
    static let minMs = 80.0
    static let maxMs = 400.0
    static let windowSeconds = 10
    static let shrinkMsPerSecond = 10.0

    private(set) var targetMs = startMs
    private var gapMax = [Double](repeating: 0, count: windowSeconds)
    private var gapSecond = [Int](repeating: -1, count: windowSeconds)
    private var lastArrival: TimeInterval?
    private var lastTick: TimeInterval?

    /// The delay that survives a gap: a quarter more, plus 20 ms.
    static func required(forGapMs gap: Double) -> Double { min(max(gap * 1.25 + 20, minMs), maxMs) }

    /// The largest gap of the last 10 s, in ms.
    func largestGapMs(now: TimeInterval) -> Double {
        let sec = Int(now)
        var m = 0.0
        for i in 0..<Self.windowSeconds where gapSecond[i] > sec - Self.windowSeconds && gapSecond[i] <= sec { m = max(m, gapMax[i]) }
        return m
    }

    /// A chunk arrived. A larger gap grows the target at once.
    mutating func arrival(at now: TimeInterval) {
        defer { lastArrival = now }
        guard let last = lastArrival, now >= last else { return }
        let gap = (now - last) * 1000
        let i = Int(now) % Self.windowSeconds
        if gapSecond[i] != Int(now) {
            gapSecond[i] = Int(now)
            gapMax[i] = 0
        }
        gapMax[i] = max(gapMax[i], gap)
        targetMs = max(targetMs, Self.required(forGapMs: gap))
    }

    /// The buffer ran dry: grow at once, with 20 ms more than the gaps ask for.
    mutating func underrun(now: TimeInterval?) {
        let need = Self.required(forGapMs: now.map { largestGapMs(now: $0) } ?? 0)
        targetMs = min(max(targetMs, need) + 20, Self.maxMs)
    }

    /// Call often. When the link is calm the target falls by 10 ms each second, never below what the gaps ask for.
    mutating func tick(now: TimeInterval) {
        defer { lastTick = now }
        guard let last = lastTick, now > last else { return }
        let floor = Self.required(forGapMs: largestGapMs(now: now))
        guard targetMs > floor else { return }
        targetMs = max(floor, targetMs - Self.shrinkMsPerSecond * min(now - last, 1))
    }
}

/// The pure decisions of the jitter buffer.
enum AudioFillPolicy {
    static let fadeMs = 5.0
    /// More than the target plus this in the buffer is an overrun.
    static let overrunMarginMs = 150.0
    static let driftDeadbandMs = 15.0
    static let driftPPMPerMs = 20.0
    static let driftMaxPPM = 3000.0

    static func frames(ms: Double, rate: Int) -> Int { Int((ms * Double(rate) / 1000).rounded()) }

    /// Frames to drop from the oldest end: down to the target when more than target + 150 ms waits.
    static func overrunDrop(fill: Int, targetFrames: Int, rate: Int) -> Int {
        fill > targetFrames + frames(ms: overrunMarginMs, rate: rate) ? fill - targetFrames : 0
    }

    /// Speed change in parts per million for a smoothed fill error in ms. Positive: drop frames, fill is too high.
    static func driftPPM(errorMs: Double) -> Double {
        let over = abs(errorMs) - driftDeadbandMs
        guard over > 0 else { return 0 }
        return min(over * driftPPMPerMs, driftMaxPPM) * (errorMs < 0 ? -1 : 1)
    }

    /// A linear ramp: step 1...n of n.
    static func ramp(_ step: Int, of n: Int) -> Float { n <= 0 ? 1 : min(Float(step) / Float(n), 1) }
}

/// A ring of interleaved float frames with the jitter logic. `push` is for the network side, `render` for the audio thread.
/// A lock around both is the caller's work. The render path does not allocate.
struct AudioJitterCore {
    let rate: Int
    let channels: Int
    let fadeFrames: Int
    private let ring: AudioSamples
    private let last: AudioSamples
    private let capacity: Int
    private var readPos = 0
    private var fill = 0
    private var playing = false
    private var fadeInDone = 0
    private var tailLeft = 0
    private var crossOld = 0
    private var crossLeft = 0
    private var fillAvg = 0.0
    private var adjust = 0.0
    private var sinceAdjust = 0
    private var jitter = AudioJitterTarget()
    private var lastPush: TimeInterval?

    private(set) var underruns = 0
    private(set) var overruns = 0
    private(set) var droppedFrames = 0
    private(set) var repeatedFrames = 0

    init(rate: Int, channels: Int) {
        self.rate = max(rate, 1)
        self.channels = max(channels, 1)
        fadeFrames = max(AudioFillPolicy.frames(ms: AudioFillPolicy.fadeMs, rate: self.rate), 1)
        capacity = self.rate // one second: far above the largest target plus the overrun margin
        ring = AudioSamples(count: capacity * self.channels)
        last = AudioSamples(count: self.channels)
    }

    var targetMs: Double { jitter.targetMs }
    var targetFrames: Int { AudioFillPolicy.frames(ms: jitter.targetMs, rate: rate) }
    var fillFrames: Int { fill }
    var fillMs: Double { Double(fill) * 1000 / Double(rate) }
    var droppedMs: Double { Double(droppedFrames) * 1000 / Double(rate) }
    var isPlaying: Bool { playing }

    /// Interleaved s16le from the link. A tail of less than one frame is cut off. `now` is the arrival time in seconds.
    mutating func pushS16(_ raw: UnsafeRawBufferPointer, now: TimeInterval) {
        var frames = raw.count / (2 * channels)
        guard frames > 0 else { return }
        lastPush = now
        jitter.arrival(at: now)
        jitter.tick(now: now)
        var skip = 0
        if frames > capacity { skip = frames - capacity; frames = capacity } // keep the newest
        if fill + frames > capacity { discard(fill + frames - capacity) }
        var w = (readPos + fill) % capacity
        let ch = channels, p = ring.p
        for f in 0..<frames {
            for c in 0..<ch {
                let v = raw.loadUnaligned(fromByteOffset: ((skip + f) * ch + c) * 2, as: Int16.self)
                p[w * ch + c] = Float(Int16(littleEndian: v)) / 32768
            }
            w += 1
            if w == capacity { w = 0 }
        }
        fill += frames
        guard playing else { return }
        let drop = AudioFillPolicy.overrunDrop(fill: fill, targetFrames: targetFrames, rate: rate)
        if drop > 0 {
            overruns += 1
            crossOld = readPos
            crossLeft = min(fadeFrames, drop)
            discard(drop)
        }
    }

    /// The oldest frames go. The reader moves on.
    private mutating func discard(_ n: Int) {
        let n = min(n, fill)
        readPos = (readPos + n) % capacity
        fill -= n
        droppedFrames += n
    }

    /// Fills `out` (interleaved) with `frames` frames. Silence, with a fade, while it waits for `targetMs` of sound.
    mutating func render(_ out: UnsafeMutablePointer<Float>, frames n: Int) {
        let ch = channels, p = ring.p, l = last.p
        if !playing, fill > 0, fill >= targetFrames {
            playing = true
            fadeInDone = 0
            tailLeft = 0
            adjust = 0
            fillAvg = Double(fill)
        }
        if playing {
            let a = min(1, Double(n) / Double(rate)) // smoothed over about one second
            fillAvg += (Double(fill) - fillAvg) * a
            let errMs = fillAvg * 1000 / Double(rate) - jitter.targetMs
            adjust += Double(n) * AudioFillPolicy.driftPPM(errorMs: errMs) / 1e6
        }
        var i = 0
        while i < n {
            if playing, fill == 0 {
                playing = false
                underruns += 1
                jitter.underrun(now: lastPush)
                tailLeft = fadeFrames
            }
            if !playing {
                let g = Float(tailLeft) / Float(fadeFrames)
                for c in 0..<ch { out[i * ch + c] = l[c] * g }
                if tailLeft > 0 { tailLeft -= 1 }
                i += 1
                continue
            }
            sinceAdjust += 1
            // A drift step: drop one frame (blend two) or repeat one (blend), at most every 16 frames.
            let dropStep = adjust >= 1 && sinceAdjust >= 16 && fill >= 2
            let repeatStep = adjust <= -1 && sinceAdjust >= 16 && i + 1 < n && fill >= 1
            let f0 = readPos, f1 = (readPos + 1) % capacity
            for c in 0..<ch {
                var v = p[f0 * ch + c]
                if dropStep { v = (v + p[f1 * ch + c]) / 2 }
                out[i * ch + c] = v
            }
            advance(by: dropStep ? 2 : 1)
            if dropStep {
                adjust -= 1
                sinceAdjust = 0
                droppedFrames += 1
            }
            shape(out + i * ch)
            if repeatStep {
                adjust += 1
                sinceAdjust = 0
                repeatedFrames += 1
                i += 1
                for c in 0..<ch { out[i * ch + c] = (out[(i - 1) * ch + c] + p[readPos * ch + c]) / 2 }
                for c in 0..<ch { l[c] = out[i * ch + c] }
            }
            i += 1
        }
    }

    private mutating func advance(by k: Int) {
        let k = min(k, fill)
        readPos = (readPos + k) % capacity
        fill -= k
    }

    /// The fade-in after silence and the cross-fade after an overrun drop, on the frame just made. Keeps the last frame.
    private mutating func shape(_ frame: UnsafeMutablePointer<Float>) {
        let ch = channels, p = ring.p, l = last.p
        if crossLeft > 0 {
            let t = AudioFillPolicy.ramp(fadeFrames - crossLeft + 1, of: fadeFrames)
            for c in 0..<ch { frame[c] = p[crossOld * ch + c] * (1 - t) + frame[c] * t }
            crossOld = (crossOld + 1) % capacity
            crossLeft -= 1
        }
        if fadeInDone < fadeFrames {
            fadeInDone += 1
            let g = AudioFillPolicy.ramp(fadeInDone, of: fadeFrames)
            for c in 0..<ch { frame[c] *= g }
        }
        for c in 0..<ch { l[c] = frame[c] }
    }
}
