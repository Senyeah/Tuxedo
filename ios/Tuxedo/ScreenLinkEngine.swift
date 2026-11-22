// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import IOSurface
import os

/// ScreenLink's calls into the engine: remote input, the frame sink with its HEVC encoder, and the sound tap.
@MainActor
final class TuxScreenEngine: ScreenLinkEngine {
    /// A presented frame that was skipped: kept, with its use count, until the link has room.
    private struct Held {
        let surface: IOSurfaceRef
        let time: UInt64
    }

    /// Everything the callbacks share, under one lock. The encoder is only called with the lock held and `closed` false.
    private struct Flow {
        var flow = VideoFlow<Held>()
        var encoder: OpaquePointer?
        var closed = false
        var sinkFrames: UInt64 = 0
        var encoderOut: UInt64 = 0
        var keyFrames: UInt64 = 0
        var outBytes: UInt64 = 0
        var largest = 0
        var sinkAt: [UInt64: TimeInterval] = [:]
        var sinkToOutput = DelayStats()
    }

    /// The guest's cursor as the sink last gave it, and what went to the link. Under `Media.cursor`.
    private struct Cursor {
        var x: Int32 = 0, y: Int32 = 0
        var visible = false
        var serial: UInt32 = 0
        var width: UInt16 = 0, height: UInt16 = 0, hotX: UInt16 = 0, hotY: UInt16 = 0
        var image: Data?
        var sentSerial: UInt32?
        var hideSent = false
        var images: UInt64 = 0
        var moves: UInt64 = 0
    }

    /// The sink of one guest sound device. Held by `Media.taps`, which outlives every call: the sinks are cleared first.
    private final class AudioTap {
        unowned let media: Media
        let device: UInt8
        init(_ media: Media, device: UInt8) { self.media = media; self.device = device }
    }

    /// What the C callbacks see. Held by an Unmanaged reference from the encoder and both sinks.
    private final class Media {
        let output: ScreenLinkMedia
        let flow = OSAllocatedUnfairLock(initialState: Flow())
        let sending = OSAllocatedUnfairLock(initialState: false)
        let cursor = OSAllocatedUnfairLock(initialState: Cursor())
        /// The device, rate and channels of the sound the link was last told about. The sound threads of the pad's devices share it.
        let audioSent = OSAllocatedUnfairLock<(device: UInt8, rate: UInt32, channels: UInt32)?>(initialState: nil)
        /// One per guest sound device that plays on the iPad. Each C sink gets its own, so it knows its device.
        var taps: [AudioTap] = []
        // Main actor only.
        var hardware: Int32 = -1
        var lowLatency: Int32 = -1
        var chroma: Int32 = -1

        init(_ output: ScreenLinkMedia) { self.output = output }

        static func release(_ held: Held?) {
            guard let held else { return }
            IOSurfaceDecrementUseCount(held.surface)
        }

        /// Sends the cursor from the cache: the image if the link has not got this one, then the position. Under `cursor`.
        /// While not sending, one move with visible false goes out and nothing more.
        func emit(_ c: inout Cursor, sending: Bool) {
            guard sending else {
                if !c.hideSent, c.sentSerial != nil {
                    c.hideSent = true
                    c.moves += 1
                    output.cursorMove(c.x, c.y, false, c.serial)
                }
                return
            }
            c.hideSent = false
            if let img = c.image, c.sentSerial != c.serial {
                c.sentSerial = c.serial
                c.images += 1
                output.cursorImage(c.serial, c.width, c.height, c.hotX, c.hotY, img)
            }
            c.moves += 1
            output.cursorMove(c.x, c.y, c.visible && c.sentSerial == c.serial, c.serial)
        }

        /// Gives a frame to the encoder, with the key frame the link asked for. Under the lock.
        func encode(_ f: inout Flow, _ held: Held) {
            guard let e = f.encoder else { return }
            if output.wantsKeyframe() {
                LinkLog.log("keyframe requested source=queue-drop (the link queue dropped a video frame)")
                hv_screen_encoder_keyframe(e)
            }
            hv_screen_encoder_encode(e, held.surface, held.time)
        }

        func encoderDropped(_ f: Flow) -> UInt64 {
            guard let e = f.encoder else { return 0 }
            var done: UInt64 = 0, dropped: UInt64 = 0
            hv_screen_encoder_stats(e, &done, &dropped)
            return dropped
        }

        /// The link, the encoder or the ack freed room: the stale frame goes in.
        func pump() {
            let now = LinkConnection.clock()
            var taken: Held?
            flow.withLock { f in
                guard !f.closed, f.encoder != nil else { return }
                let busy = output.videoBusy()
                guard let h = f.flow.takeStale(linkBusy: busy, encoderDropped: encoderDropped(f), now: now) else { return }
                encode(&f, h)
                taken = h
            }
            Media.release(taken) // the encoder holds its own use count
        }
    }

    private var media: (state: Media, ref: UnsafeMutableRawPointer)?
    /// The guest sound devices that play on the iPad (their sinks are set while media runs).
    private var padSound: [SoundDevice] = []
    private var soundHookOwner = false
    var onSoundReport: (() -> Void)? {
        didSet {
            soundHookOwner = onSoundReport != nil
            if onSoundReport == nil { tux_vm_sound_set_hook(nil, nil); return }
            tux_vm_sound_set_hook({ user in
                guard let user else { return }
                let engine = Unmanaged<TuxScreenEngine>.fromOpaque(user).takeUnretainedValue()
                DispatchQueue.main.async { MainActor.assumeIsolated { engine.onSoundReport?() } }
            }, Unmanaged.passUnretained(self).toOpaque())
        }
    }
    var onSoundLocal: ((SoundDevice?) -> Void)? {
        didSet {
            let handler = onSoundLocal
            TuxScreenEngine.localHandler.withLock { $0 = handler }
            tux_vm_audio_set_local_hook(handler == nil ? nil : { dev in
                // Under an engine lock: only note it, on the main actor.
                DispatchQueue.main.async {
                    let h = TuxScreenEngine.localHandler.withLock { $0 }
                    MainActor.assumeIsolated { h?(SoundDevice(rawValue: Int(dev))) }
                }
            })
        }
    }
    private nonisolated(unsafe) static let localHandler = OSAllocatedUnfairLock<((SoundDevice?) -> Void)?>(initialState: nil)

    init() {
        tux_vm_audio_set_log { line in
            guard let line else { return }
            TuxLog.log("sound", String(cString: line))
        }
    }

    deinit {
        if soundHookOwner { tux_vm_sound_set_hook(nil, nil) }
    }

    func plug(_ on: Bool) { tux_vm_remote_plug(on ? 1 : 0) }

    func applySound(_ plan: SoundPlan) {
        for d in SoundDevice.allCases {
            if d != .iphone { tux_vm_sound_set_present(Int32(d.rawValue), plan.has(d) ? 1 : 0) }
            tux_vm_audio_set_route(Int32(d.rawValue), plan.destination(of: d) == .phone ? 0 : 1)
            tux_vm_audio_set_group(Int32(d.rawValue), plan.destination(of: d) == .padLink ? 1 : 0)
        }
        padSound = SoundDevice.allCases.filter { plan.has($0) && plan.destination(of: $0) == .padLink }
        if let m = media { setAudioSinks(m.state, m.ref) }
    }

    func soundView() -> SoundGuestView? {
        var plugged: UInt8 = 0, has: UInt8 = 0
        var def: Int32 = -1, helper: Int32 = 0
        tux_vm_sound_view(&plugged, &has, &def, &helper)
        return SoundGuestView(plugged: plugged, guestHas: has, current: SoundDevice(rawValue: Int(def)), helper: helper != 0)
    }

    func wantSoundDefault(_ device: SoundDevice?) { tux_vm_sound_want_default(Int32(device?.rawValue ?? -1)) }

    /// A sink for each device that plays on the iPad; none for the others. The state's taps are replaced.
    private func setAudioSinks(_ state: Media, _ ref: UnsafeMutableRawPointer) {
        for d in SoundDevice.allCases { tux_vm_audio_set_dev_sink(Int32(d.rawValue), nil, nil) } // each call returns with no old call running
        state.taps = padSound.map { AudioTap(state, device: UInt8($0.rawValue)) }
        for tap in state.taps {
            tux_vm_audio_set_dev_sink(Int32(tap.device), { opaque, frames, count, channels, rate in
                guard let opaque, let frames else { return }
                let t = Unmanaged<AudioTap>.fromOpaque(opaque).takeUnretainedValue()
                let m = t.media
                guard m.sending.withLock({ $0 }), count > 0, channels > 0 else { return }
                let announce = m.audioSent.withLock { last -> Bool in
                    if let l = last, l.device == t.device, l.rate == rate, l.channels == channels { return false }
                    last = (t.device, rate, channels)
                    return true
                }
                if announce { m.output.audioFormat(rate, UInt8(truncatingIfNeeded: channels), t.device) }
                m.output.audio(Data(bytes: frames, count: Int(count) * Int(channels) * 2))
            }, Unmanaged.passUnretained(tap).toOpaque())
        }
    }

    private func clearAudioSinks() {
        for d in SoundDevice.allCases { tux_vm_audio_set_dev_sink(Int32(d.rawValue), nil, nil) }
    }

    // Input: the C calls take the engine's read lock, so any thread may call them.
    nonisolated func touch(slot: Int, phase: Int, x: Int, y: Int) {
        tux_vm_remote_touch(Int32(slot), Int32(phase), Int32(x), Int32(y))
    }

    nonisolated func touchFrame() { tux_vm_remote_touch_frame() }
    nonisolated func touchCancel() { tux_vm_remote_touch_cancel() }

    nonisolated func mouse(dx: Int, dy: Int, buttons: UInt, wheel: Int, pan: Int) {
        tux_vm_remote_mouse(Int32(dx), Int32(dy), UInt32(buttons), Int32(wheel), Int32(pan))
    }

    nonisolated func key(usage: UInt8, down: Bool) { tux_vm_key_hid(usage, down ? 1 : 0) }

    func setBitrate(_ bps: UInt32) {
        media?.state.flow.withLock { f in
            if let e = f.encoder, !f.closed { hv_screen_encoder_set_bitrate(e, bps) }
        }
    }

    func setChroma(_ mode: UInt8) {
        media?.state.flow.withLock { f in
            if let e = f.encoder, !f.closed { hv_screen_encoder_set_chroma(e, Int32(mode)) }
        }
    }

    func startMedia(bitrate: UInt32, maxFPS: UInt32, chroma: UInt8, output: ScreenLinkMedia) {
        stopMedia()
        let state = Media(output)
        let ref = Unmanaged.passRetained(state).toOpaque()
        var out = HvScreenEncoderOutput(
            format: { opaque, width, height, sets, lens, count in
                guard let opaque, let sets, let lens else { return }
                let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
                var parts: [Data] = []
                for i in 0..<Int(count) {
                    if let p = sets[i] { parts.append(Data(bytes: p, count: lens[i])) }
                }
                m.output.format(width, height, parts)
            },
            frame: { opaque, data, len, keyframe, time in
                guard let opaque, let data else { return }
                let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
                let now = LinkConnection.clock()
                m.output.frame(Data(bytes: data, count: len), keyframe != 0, time)
                m.flow.withLock { f in
                    guard !f.closed else { return }
                    f.flow.encoderOutput(pts: time, now: now)
                    f.encoderOut += 1
                    if keyframe != 0 { f.keyFrames += 1 }
                    f.outBytes += UInt64(len)
                    f.largest = max(f.largest, len)
                    // The encoder may have moved the pts by 1 ns to keep it rising.
                    if let at = f.sinkAt[time] ?? f.sinkAt[time &- 1] { f.sinkToOutput.add(now - at) }
                    f.sinkAt = f.sinkAt.filter { $0.key > time }
                }
                // The connection may have dropped a frame: the next one must be a key frame.
                m.flow.withLock { f in
                    if m.output.wantsKeyframe(), let e = f.encoder, !f.closed {
                        LinkLog.log("keyframe requested source=queue-drop (the link queue dropped a video frame)")
                        hv_screen_encoder_keyframe(e)
                    }
                }
                m.pump()
            })
        guard let encoder = hv_screen_encoder_create(&out, ref, bitrate, maxFPS) else {
            LinkLog.log("encoder create FAILED bitrate=\(bitrate) maxFPS=\(maxFPS)")
            Unmanaged<Media>.fromOpaque(ref).release()
            return
        }
        if chroma != 0 { hv_screen_encoder_set_chroma(encoder, Int32(chroma)) }
        LinkLog.log("encoder created bitrate=\(bitrate) maxFPS=\(maxFPS) chroma wish=\(chroma) (hardware and low-latency are known after the first frame)")
        state.flow.withLock { $0.encoder = encoder }
        media = (state, ref)
        output.setOnFree { [weak state] in state?.pump() }
        setAudioSinks(state, ref)
        // Engine threads call this: no actor hop, no waiting. The sink replays the current cursor with its image at once.
        tux_vm_set_cursor_sink({ opaque, cursor, image in
            guard let opaque, let cursor else { return }
            let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
            let c = cursor.pointee
            m.cursor.withLock { s in
                let sending = m.sending.withLock { $0 } // read under the cursor lock: setSending orders against it
                s.x = c.x
                s.y = c.y
                s.visible = c.visible != 0
                if let image {
                    let side = LinkMessage.maxCursorSide
                    if c.width >= 1, c.height >= 1, Int(c.width) <= side, Int(c.height) <= side {
                        s.image = Data(bytes: image, count: Int(c.width) * Int(c.height) * 4)
                        s.width = UInt16(c.width); s.height = UInt16(c.height)
                        s.hotX = UInt16(truncatingIfNeeded: c.hot_x); s.hotY = UInt16(truncatingIfNeeded: c.hot_y)
                    } else {
                        s.image = nil // too large for the link: the cursor stays hidden on the iPad
                    }
                    s.serial = UInt32(truncatingIfNeeded: c.serial)
                }
                m.emit(&s, sending: sending)
            }
        }, ref)
        tux_vm_set_display_sink({ opaque, surface, _, _, time in
            guard let opaque, let surface else { return }
            let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
            guard m.sending.withLock({ $0 }) else { return }
            let now = LinkConnection.clock()
            let busy = m.output.videoBusy()
            var discard: Held?
            m.flow.withLock { f in
                guard !f.closed, f.encoder != nil else { return }
                f.sinkFrames += 1
                f.sinkAt[time] = now
                let held = Held(surface: surface, time: time)
                let r = f.flow.offer(held, linkBusy: busy, encoderDropped: m.encoderDropped(f), now: now)
                if let s = r.submit {
                    m.encode(&f, s)
                } else {
                    IOSurfaceIncrementUseCount(surface) // kept: the presenter's pool must not reuse it
                }
                discard = r.discard
            }
            Media.release(discard)
        }, ref)
    }

    func stopMedia() {
        guard let (state, ref) = media else { return }
        media = nil
        LinkLog.log("encoder stopping")
        state.output.setOnFree(nil)
        // No call uses the encoder after this: each takes the lock and sees `closed`.
        var encoder: OpaquePointer?
        var stale: Held?
        state.flow.withLock { f in
            f.closed = true
            encoder = f.encoder
            f.encoder = nil
            stale = f.flow.clearStale()
        }
        Media.release(stale)
        // Each set call returns only after no call into the old sink is running. Then the encoder may go.
        tux_vm_set_cursor_sink(nil, nil)
        tux_vm_set_display_sink(nil, nil)
        clearAudioSinks()
        if let encoder { hv_screen_encoder_destroy(encoder) }
        Unmanaged<Media>.fromOpaque(ref).release()
    }

    func setSending(_ on: Bool) {
        guard let state = media?.state else { return }
        state.sending.withLock { $0 = on }
        state.cursor.withLock { state.emit(&$0, sending: on) }
        if !on {
            var stale: Held?
            state.flow.withLock { stale = $0.flow.clearStale() }
            Media.release(stale)
        }
    }

    func requestKeyframe() {
        media?.state.flow.withLock { f in
            if let e = f.encoder, !f.closed { hv_screen_encoder_keyframe(e) }
        }
    }

    func videoAck(pts: UInt64) {
        guard let state = media?.state else { return }
        let now = LinkConnection.clock()
        state.flow.withLock { _ = $0.flow.ack(pts: pts, now: now) }
        state.pump()
    }

    func mediaStats() -> ScreenLinkMediaStats? {
        guard let state = media?.state else { return nil }
        var s = ScreenLinkMediaStats()
        var encoder: OpaquePointer?
        let window = state.flow.withLock { f -> DelayStats in
            encoder = f.encoder
            s.sinkFrames = f.sinkFrames
            s.submitted = f.flow.submitted
            s.skipped = f.flow.skipped
            s.replaced = f.flow.replaced
            s.encoderOut = f.encoderOut
            s.keyFrames = f.keyFrames
            s.outBytes = f.outBytes
            s.largestFrame = f.largest
            s.hasStale = f.flow.stale != nil
            s.ackTimeouts = f.flow.ackTimeouts
            s.encoderStalls = f.flow.encoderStalls
            s.skippedLink = f.flow.skippedLink
            s.skippedWindow = f.flow.skippedWindow
            s.skippedEncoder = f.flow.skippedEncoder
            s.acksWork = f.flow.acksWork
            s.sinkToOutput = f.sinkToOutput
            f.sinkToOutput = DelayStats()
            return f.flow.takeAckWindow()
        }
        s.ackDelay = window
        if let e = encoder {
            var done: UInt64 = 0, dropped: UInt64 = 0
            hv_screen_encoder_stats(e, &done, &dropped)
            s.encoderDropped = dropped
            // These wait for the encoder's queue, so ask until the first answer only.
            if state.hardware < 0 { state.hardware = hv_screen_encoder_hardware(e) }
            if state.lowLatency < 0 { state.lowLatency = hv_screen_encoder_low_latency(e) }
            // A 4:2:2 session may run without low-latency rate control: ask again when the colour mode changes.
            let chroma = hv_screen_encoder_chroma(e)
            if chroma != state.chroma, state.chroma != -2 {
                if state.chroma >= 0 || chroma >= 0 { state.hardware = hv_screen_encoder_hardware(e); state.lowLatency = hv_screen_encoder_low_latency(e) }
                state.chroma = chroma
            }
        }
        state.cursor.withLock { s.cursorImages = $0.images; s.cursorMoves = $0.moves }
        s.hardware = Int(state.hardware)
        s.lowLatency = Int(state.lowLatency)
        s.chroma = Int(state.chroma)
        return s
    }

    func remoteCounts() -> ScreenLinkRemoteCounts? {
        var c = [UInt64](repeating: 0, count: 6)
        tux_vm_remote_counts(&c)
        return ScreenLinkRemoteCounts(plug: c[0], touch: c[1], touchFrame: c[2], touchCancel: c[3], mouse: c[4], refused: c[5])
    }
}
