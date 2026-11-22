// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

enum LinkState: UInt8 {
    case running, paused, hidden, stopped
}

/// One message of the screen link. The wire format is in LinkCodec.
enum LinkMessage: Equatable {
    static let protocolVersion: UInt16 = 1

    // iPad to phone
    /// scale: the guest's UI scale the iPad wants (1, 1.5 or 2). Sent again with a new size or scale in a running link.
    case hello(version: UInt16, width: UInt32, height: UInt32, scale: Float, hevc: Bool)
    /// phase 0 down, 1 move, 2 up. x and y are 0...32767 of the picture.
    case touch(slot: UInt8, phase: UInt8, x: UInt16, y: UInt16)
    case touchFrame
    case touchCancel
    /// buttons: bit 0 left, 1 right, 2 middle, 3 back, 4 forward. wheel and pan in 1/120 steps.
    case mouse(dx: Int16, dy: Int16, buttons: UInt8, wheel: Int16, pan: Int16)
    case key(usage: UInt8, down: Bool)
    case needKeyframe
    /// The video bitrate the iPad wants, in bit/s. The phone clamps it.
    case videoBitrate(bps: UInt32)
    /// The colour mode the iPad wants: 0 is 4:2:0, 1 is 4:2:2. The phone goes back to 0 if its encoder cannot make 1.
    case videoChroma(mode: UInt8)
    /// The iPad's keyboard settings: wish 0 is the iPhone, 1 is this iPad. hardware: a hardware keyboard is on the iPad.
    case keyboardPrefs(wish: UInt8, hideWithHardware: Bool, hardware: Bool)
    /// The guest sound output the iPad's "Play sound on" picked, as `SoundDevice.rawValue`: the guest makes it its default.
    case soundDefault(device: UInt8)
    /// A display is connected to the iPad, so the guest may have the "iPad display" sound output. Sent when it changes.
    case displayAttached(Bool)

    // Phone to iPad
    /// parameterSets: HEVC VPS, SPS, PPS in this order.
    case videoFormat(width: UInt32, height: UInt32, parameterSets: [Data])
    /// data: NAL units, each with a 4-byte length prefix.
    case videoFrame(ptsNanos: UInt64, keyframe: Bool, data: Data)
    /// device: the guest sound output the PCM that follows belongs to (`SoundDevice.rawValue`). Sent again when it changes.
    case audioFormat(rate: UInt32, channels: UInt8, device: UInt8)
    /// Signed 16-bit little-endian PCM.
    case audio(Data)
    case state(LinkState)
    /// The guest's cursor image, BGRA premultiplied, at most `maxCursorSide` square. Moves name it by serial.
    case cursorImage(serial: UInt32, width: UInt16, height: UInt16, hotX: UInt16, hotY: UInt16, bgra: Data)
    /// The cursor image's top left in scanout pixels (may be negative). Only the newest waiting one is sent.
    case cursorMove(x: Int32, y: Int32, visible: Bool, serial: UInt32)
    /// The phone's keyboard state: a hardware keyboard is on the iPhone, and the guest wants text input.
    case keyboardState(hardware: Bool, textWanted: Bool)
    /// The guest's sound outputs, for the iPad's "Play sound on". devices: the outputs the guest lists, bit n for
    /// `SoundDevice` n. current: the guest's default output, or `soundNone`. helper: the guest can switch its output
    /// (it has the Tuxedo sound helper); if not, `devices` is only what the phone plugged.
    case soundDevices(devices: UInt8, current: UInt8, helper: Bool)

    // iPad to phone
    /// The iPad handled the video frame with this pts (it enqueued or dropped it). Covers every earlier frame too.
    case videoAck(ptsNanos: UInt64)

    // Key exchange for the fallback link. Sent on a Wi-Fi Aware link only: the system encrypts that link, so the key is safe on it.
    /// iPad to phone, first on a Wi-Fi Aware link: the iPad's device ID and name.
    case peerIdentity(deviceID: String, name: String)
    /// Phone to iPad, as the answer to `peerIdentity`: the phone's device ID and name, and the 32-byte key of the fallback link.
    case fallbackKey(deviceID: String, name: String, key: Data)

    // Both
    /// The top bit marks a reply (`pingReplyBit`). A ping without it is echoed with the bit set. The low 31 bits are the counter.
    case ping(UInt32)

    static let pingReplyBit: UInt32 = 0x8000_0000
    static let soundNone: UInt8 = 255
    static let maxCursorSide = 256
    static let fallbackKeyBytes = 32

    var isVideoFrame: Bool {
        if case .videoFrame = self { return true }
        return false
    }
}
