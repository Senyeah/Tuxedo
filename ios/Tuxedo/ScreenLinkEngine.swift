// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import os

/// ScreenLink's calls into the engine: remote input, the frame sink with its HEVC encoder, and the sound tap.
@MainActor
final class TuxScreenEngine: ScreenLinkEngine {
    /// What the C callbacks see. Held by an Unmanaged reference from the encoder and both sinks.
    private final class Media {
        let output: ScreenLinkMedia
        var encoder: OpaquePointer?
        let sending = OSAllocatedUnfairLock(initialState: false)
        // Touched only on the sound thread.
        var audioRate: UInt32 = 0
        var audioChannels: UInt32 = 0

        init(_ output: ScreenLinkMedia) { self.output = output }
    }

    private var media: (state: Media, ref: UnsafeMutableRawPointer)?

    func plug(_ on: Bool) { tux_vm_remote_plug(on ? 1 : 0) }

    func touch(slot: Int, phase: Int, x: Int, y: Int) {
        tux_vm_remote_touch(Int32(slot), Int32(phase), Int32(x), Int32(y))
    }

    func touchFrame() { tux_vm_remote_touch_frame() }
    func touchCancel() { tux_vm_remote_touch_cancel() }

    func mouse(dx: Int, dy: Int, buttons: UInt, wheel: Int, pan: Int) {
        tux_vm_remote_mouse(Int32(dx), Int32(dy), UInt32(buttons), Int32(wheel), Int32(pan))
    }

    func key(usage: UInt8, down: Bool) { tux_vm_key_hid(usage, down ? 1 : 0) }

    func startMedia(bitrate: UInt32, maxFPS: UInt32, output: ScreenLinkMedia) {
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
                m.output.frame(Data(bytes: data, count: len), keyframe != 0, time)
                // The connection may have dropped a frame: the next one must be a key frame.
                if m.output.wantsKeyframe(), let e = m.encoder { hv_screen_encoder_keyframe(e) }
            })
        guard let encoder = hv_screen_encoder_create(&out, ref, bitrate, maxFPS) else {
            Unmanaged<Media>.fromOpaque(ref).release()
            return
        }
        state.encoder = encoder
        media = (state, ref)
        tux_vm_set_audio_sink({ opaque, frames, count, channels, rate in
            guard let opaque, let frames else { return }
            let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
            guard m.sending.withLock({ $0 }), count > 0, channels > 0 else { return }
            if m.audioRate != rate || m.audioChannels != channels {
                m.audioRate = rate
                m.audioChannels = channels
                m.output.audioFormat(rate, UInt8(truncatingIfNeeded: channels))
            }
            m.output.audio(Data(bytes: frames, count: Int(count) * Int(channels) * 2))
        }, ref)
        tux_vm_set_display_sink({ opaque, surface, _, _, time in
            guard let opaque else { return }
            let m = Unmanaged<Media>.fromOpaque(opaque).takeUnretainedValue()
            guard m.sending.withLock({ $0 }), let e = m.encoder else { return }
            if m.output.wantsKeyframe() { hv_screen_encoder_keyframe(e) }
            hv_screen_encoder_encode(e, surface, time)
        }, ref)
    }

    func stopMedia() {
        guard let (state, ref) = media else { return }
        media = nil
        // Each set call returns only after no call into the old sink is running. Then the encoder may go.
        tux_vm_set_display_sink(nil, nil)
        tux_vm_set_audio_sink(nil, nil)
        if let e = state.encoder { hv_screen_encoder_destroy(e) }
        state.encoder = nil
        Unmanaged<Media>.fromOpaque(ref).release()
    }

    func setSending(_ on: Bool) { media?.state.sending.withLock { $0 = on } }

    func requestKeyframe() {
        if let e = media?.state.encoder { hv_screen_encoder_keyframe(e) }
    }
}
