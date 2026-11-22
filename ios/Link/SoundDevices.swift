// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The guest's sound outputs, as the engine numbers them (devices/virtio_snd.h). The guest shows `title` in its sound settings.
enum SoundDevice: Int, CaseIterable {
    case iphone, ipad, iphoneDisplay, ipadDisplay

    var title: String {
        switch self {
        case .iphone: return "iPhone"
        case .ipad: return "iPad"
        case .iphoneDisplay: return "iPhone display"
        case .ipadDisplay: return "iPad display"
        }
    }

    var id: String {
        switch self {
        case .iphone: return "iphone"
        case .ipad: return "ipad"
        case .iphoneDisplay: return "iphone-display"
        case .ipadDisplay: return "ipad-display"
        }
    }

    var bit: UInt8 { 1 << UInt8(rawValue) }

    init?(wire: UInt8) { self.init(rawValue: Int(wire)) }
}

extension SoundDevice {
    /// The devices in a mask (bit n is device n), in the order of the guest's list.
    static func devices(in mask: UInt8) -> [SoundDevice] { allCases.filter { mask & $0.bit != 0 } }
    static func mask(_ list: [SoundDevice]) -> UInt8 { list.reduce(0) { $0 | $1.bit } }
}

/// What decides where each guest sound output plays and which exist. Pure: no engine, no link.
struct SoundSituation: Equatable {
    /// An iPad has the link, so its USB devices are plugged and its sound card may be.
    var padLinked = false
    /// A display is connected to the iPhone (wired or wireless).
    var phoneDisplay = false
    /// The iPad says a display is connected to it. Nothing sets this yet: the iPad's own display is a later task.
    var padDisplay = false
    /// The guest's tux-sound helper has reported in this machine.
    var helper = false
}

enum SoundDestination: Equatable {
    /// The phone's audio output (its speaker, headphones or the display it is connected to).
    case phone
    /// The link to the iPad, which plays it.
    case padLink
    case silent
}

struct SoundPlan: Equatable {
    /// The outputs that exist in the guest (bit n is device n).
    var present: UInt8
    var destination: [SoundDestination]

    func destination(of d: SoundDevice) -> SoundDestination { destination[d.rawValue] }
    func has(_ d: SoundDevice) -> Bool { present & d.bit != 0 }
}

/// What the phone last told the iPad about the guest's outputs (`LinkMessage.soundDevices`).
struct SoundDevicesState: Equatable {
    /// A message has come in on this link.
    var known = false
    var devices: UInt8 = SoundDevice.iphone.bit
    var current: UInt8 = LinkMessage.soundNone
    var helper = false
}

enum PhoneOutput: Equatable {
    /// Whatever the system picks: headphones, a connected display, else the speaker.
    case system
    /// The built-in speaker, whatever is connected (`overrideOutputAudioPort(.speaker)`).
    case builtInSpeaker
}

enum SoundRoutePolicy {
    static func plan(_ s: SoundSituation) -> SoundPlan {
        var present: UInt8 = SoundDevice.iphone.bit
        if s.padLinked { present |= SoundDevice.ipad.bit }
        if s.phoneDisplay { present |= SoundDevice.iphoneDisplay.bit }
        if s.padLinked && s.padDisplay { present |= SoundDevice.ipadDisplay.bit }
        var dest = [SoundDestination](repeating: .silent, count: SoundDevice.allCases.count)
        // A guest with no helper has the one card and never lists the iPad's: its sound follows the iPad, as it always did.
        dest[SoundDevice.iphone.rawValue] = s.padLinked && !s.helper ? .padLink : .phone
        dest[SoundDevice.ipad.rawValue] = .padLink
        dest[SoundDevice.iphoneDisplay.rawValue] = .phone
        dest[SoundDevice.ipadDisplay.rawValue] = .padLink
        return SoundPlan(present: present, destination: dest)
    }

    /// The phone has one audio route, so one local output sounds at a time (the engine lets the latest start win). With a
    /// display connected the system sends sound to the display, so "iPhone" has to force the speaker.
    static func phoneOutput(local: SoundDevice?, phoneDisplay: Bool) -> PhoneOutput {
        local == .iphone && phoneDisplay ? .builtInSpeaker : .system
    }

    /// The outputs the iPad's "Play sound on" lists and what it shows as the choice.
    struct Panel: Equatable {
        var options: [SoundDevice]
        var selected: SoundDevice?
        var enabled: Bool
        var note: String?
    }

    static let noHelperNote = "This machine cannot switch its sound output yet. Update the guest tools from Tuxedo Additions."
    static let notLinkedNote = "Link to a machine to choose where its sound plays."

    /// `state.devices` is what the guest lists. Without the helper the iPad cannot make the guest change, so the control is off.
    static func panel(_ state: SoundDevicesState) -> Panel {
        guard state.known else { return Panel(options: [], selected: nil, enabled: false, note: notLinkedNote) }
        guard state.helper else { return Panel(options: [], selected: nil, enabled: false, note: noHelperNote) }
        let options = SoundDevice.devices(in: state.devices)
        let selected = SoundDevice(wire: state.current).flatMap { options.contains($0) ? $0 : nil }
        return Panel(options: options, selected: selected, enabled: options.count > 1, note: nil)
    }
}
