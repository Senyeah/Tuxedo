// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct SoundRoutePolicyTests {
    static var checks = 0
    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else { fatalError(message) }
    }

    static func plan(link: Bool = false, phone: Bool = false, pad: Bool = false, helper: Bool = true) -> SoundPlan {
        SoundRoutePolicy.plan(SoundSituation(padLinked: link, phoneDisplay: phone, padDisplay: pad, helper: helper))
    }

    static func main() {
        // the names and numbers the engine and the guest use
        check(SoundDevice.allCases.map(\.title) == ["iPhone", "iPad", "iPhone display", "iPad display"], "titles")
        check(SoundDevice.allCases.map(\.id) == ["iphone", "ipad", "iphone-display", "ipad-display"], "ids")
        check(SoundDevice.allCases.map(\.rawValue) == [0, 1, 2, 3], "numbers")
        check(SoundDevice(wire: 2) == .iphoneDisplay && SoundDevice(wire: 4) == nil && SoundDevice(wire: 255) == nil, "wire numbers")
        check(SoundDevice.mask([.iphone, .ipadDisplay]) == 0b1001, "mask")
        check(SoundDevice.devices(in: 0b0110) == [.ipad, .iphoneDisplay], "devices in a mask")
        check(SoundDevice.devices(in: 0).isEmpty, "empty mask")

        // which outputs exist
        var p = plan()
        check(p.present == SoundDevice.iphone.bit, "alone: only the iPhone")
        p = plan(link: true)
        check(p.has(.iphone) && p.has(.ipad) && !p.has(.iphoneDisplay) && !p.has(.ipadDisplay), "an iPad is linked: iPhone and iPad")
        p = plan(phone: true)
        check(p.has(.iphone) && p.has(.iphoneDisplay) && !p.has(.ipad), "a display on the iPhone: iPhone and iPhone display")
        p = plan(link: true, phone: true, pad: true)
        check(p.present == 0b1111, "all four")
        p = plan(pad: true)
        check(!p.has(.ipadDisplay) && p.has(.iphone) && !p.has(.ipad), "an iPad display with no iPad link does not exist")
        p = plan(link: true, pad: false)
        check(!p.has(.ipadDisplay), "an iPad with no display: no iPad display")

        // where each plays
        p = plan(link: true, phone: true, pad: true)
        check(p.destination(of: .iphone) == .phone, "iPhone plays on the phone")
        check(p.destination(of: .ipad) == .padLink, "iPad plays on the iPad")
        check(p.destination(of: .iphoneDisplay) == .phone, "iPhone display plays on the phone's route")
        check(p.destination(of: .ipadDisplay) == .padLink, "iPad display plays on the iPad")
        p = plan()
        check(p.destination(of: .iphone) == .phone, "alone, iPhone plays on the phone")

        // a guest with no helper has one card: its sound follows the iPad while linked, as it did before
        p = plan(link: true, helper: false)
        check(p.destination(of: .iphone) == .padLink, "no helper and an iPad linked: the one card goes to the iPad")
        p = plan(link: false, helper: false)
        check(p.destination(of: .iphone) == .phone, "no helper and no iPad: the phone")
        p = plan(link: true, helper: true)
        check(p.destination(of: .iphone) == .phone, "a helper and an iPad linked: iPhone stays on the phone")

        // the phone's audio route
        check(SoundRoutePolicy.phoneOutput(local: .iphone, phoneDisplay: true) == .builtInSpeaker, "iPhone with a display: the speaker is forced")
        check(SoundRoutePolicy.phoneOutput(local: .iphone, phoneDisplay: false) == .system, "iPhone with no display: the system's choice (headphones too)")
        check(SoundRoutePolicy.phoneOutput(local: .iphoneDisplay, phoneDisplay: true) == .system, "iPhone display: the system sends it to the display")
        check(SoundRoutePolicy.phoneOutput(local: nil, phoneDisplay: true) == .system, "nothing plays: the system's choice")

        // the iPad's panel
        var panel = SoundRoutePolicy.panel(.init(known: true, devices: 0b0011, current: 1, helper: true))
        check(panel.options == [.iphone, .ipad] && panel.selected == .ipad && panel.enabled && panel.note == nil, "panel with two outputs")
        panel = SoundRoutePolicy.panel(.init(known: true, devices: 0b0001, current: 0, helper: true))
        check(panel.options == [.iphone] && panel.selected == .iphone && !panel.enabled, "one output: nothing to choose")
        panel = SoundRoutePolicy.panel(.init(known: true, devices: 0b0011, current: LinkMessage.soundNone, helper: true))
        check(panel.selected == nil && panel.options.count == 2 && panel.enabled, "no default known: options, no selection")
        panel = SoundRoutePolicy.panel(.init(known: true, devices: 0b0011, current: 3, helper: true))
        check(panel.selected == nil, "a default the guest does not list is not selected")
        panel = SoundRoutePolicy.panel(.init(known: true, devices: 0b0011, current: 0, helper: false))
        check(panel.options.isEmpty && !panel.enabled && panel.note == SoundRoutePolicy.noHelperNote && panel.selected == nil, "no helper: off, with the reason")
        check(SoundRoutePolicy.noHelperNote.contains("guest tools"), "the note names the way out")
        panel = SoundRoutePolicy.panel(SoundDevicesState())
        check(panel.options.isEmpty && !panel.enabled && panel.note == SoundRoutePolicy.notLinkedNote, "before any message from the phone: off, and why")
        print("\(checks) checks, 0 failures")
    }
}
