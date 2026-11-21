// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Darwin

@main
struct LinkDiscoveryTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    typealias P = LinkDiscoveryPolicy
    static func cand(_ id: String, _ net: LinkNet) -> P.Candidate { P.Candidate(id: id, net: net) }

    static func policy(_ mode: LinkP2PMode = .auto, wifi: Bool? = true) -> P {
        var p = P(mode: mode)
        p.begin(hasInfraWiFi: wifi)
        return p
    }

    static func main() {
        // on Wi-Fi, auto: infra only, at any time
        var p = policy()
        check(p.listeners(linkUp: false) == [.infra] && p.browsers() == [.infra], "wifi: infra only")
        check(p.choose([cand("a", .infra)]) == P.Choice(id: "a", p2p: false), "wifi: infra result at once")
        check(p.choose([cand("a", .p2p)]) == nil, "wifi: a p2p result is never used, however long we wait")
        check(p.choose([cand("a", .p2p), cand("a", .infra)]) == P.Choice(id: "a", p2p: false), "wifi: infra beats p2p")
        check(!p.p2pAllowed, "wifi: no p2p")
        // Wi-Fi state unknown: same as Wi-Fi
        let unknown = policy(wifi: nil)
        check(unknown.listeners(linkUp: false) == [.infra] && unknown.browsers() == [.infra], "unknown: infra only")
        // off Wi-Fi, auto: p2p at once, infra too
        let none = policy(wifi: false)
        check(none.listeners(linkUp: false) == [.infra, .p2p] && none.browsers() == [.infra, .p2p], "no wifi: both at once")
        check(none.choose([cand("a", .p2p)]) == P.Choice(id: "a", p2p: true), "no wifi: p2p result at once")
        check(none.choose([cand("a", .p2p), cand("a", .infra)]) == P.Choice(id: "a", p2p: false), "no wifi: infra result still first")
        check(none.p2pReason == "no infrastructure Wi-Fi", "reason")
        // Wi-Fi changes while idle
        p.wifi(false)
        check(p.listeners(linkUp: false) == [.infra, .p2p] && p.browsers() == [.infra, .p2p], "wifi lost: p2p added")
        p.wifi(true)
        check(p.listeners(linkUp: false) == [.infra] && p.browsers() == [.infra], "wifi gained: p2p removed")
        check(p.choose([cand("a", .p2p)]) == nil, "wifi gained: p2p result unusable")
        // never a change while a link is up
        p.wifi(false)
        check(p.listeners(linkUp: true).isEmpty, "link up, no wifi: no listeners")
        p.wifi(true)
        check(p.listeners(linkUp: true).isEmpty, "link up, wifi back: no listeners")
        // begin and end
        p.end()
        check(p.listeners(linkUp: false).isEmpty && p.browsers().isEmpty && p.choose([cand("a", .infra)]) == nil, "idle after end")
        check(P(mode: .auto).listeners(linkUp: false).isEmpty, "not started")
        // modes
        let on = policy(.on, wifi: true)
        check(on.listeners(linkUp: false) == [.infra, .p2p] && on.browsers() == [.infra, .p2p] && on.p2pAllowed, "mode on, on Wi-Fi")
        check(on.choose([cand("a", .p2p)]) == P.Choice(id: "a", p2p: true) && on.choose([cand("a", .infra)]) == P.Choice(id: "a", p2p: false), "mode on chooses by source")
        check(on.p2pReason == "direct link switch", "reason on")
        let off = policy(.off, wifi: false)
        check(off.choose([cand("a", .p2p)]) == nil && off.listeners(linkUp: false) == [.infra] && off.browsers() == [.infra], "mode off, no wifi")
        var m = policy(.auto, wifi: true)
        m.setMode(.on)
        check(m.browsers() == [.infra, .p2p], "mode change applies")

        // registry
        let r = LinkNetRegistry()
        let a = r.track(.listener, p2p: false), b = r.track(.listener, p2p: true), c = r.track(.connection, p2p: true)
        check(r.counts.text == "listeners:1 browsers:0 connections:1" && r.counts.totalText == "listeners:2 browsers:0 connections:1", "registry \(r.counts.text)")
        check(r.p2pEverUsed == 2, "ever used counts p2p objects")
        r.release(b); r.release(c); r.release(a); r.release(a)
        check(r.counts == LinkNetRegistry.Counts() && r.p2pEverUsed == 2, "registry empty, ever used stays")
        _ = r.track(.browser, p2p: false)
        check(r.p2pEverUsed == 2, "infra object does not count")

        // awdl0
        let up = UInt32(IFF_UP | IFF_RUNNING)
        let en0 = InterfaceSample(name: "en0", flags: up, hasAddress: true)
        check(LinkNetProbe.awdl([en0]).text == "absent", "absent")
        check(LinkNetProbe.awdl([en0, InterfaceSample(name: "awdl0", flags: UInt32(IFF_UP), hasAddress: false)]).text == "up", "up not running")
        check(LinkNetProbe.awdl([InterfaceSample(name: "awdl0", flags: 0, hasAddress: true)]).text == "down", "down")
        check(LinkNetProbe.addressed([en0, InterfaceSample(name: "awdl0", flags: up, hasAddress: false), InterfaceSample(name: "lo0", flags: up, hasAddress: true)]) == ["en0", "lo0"], "addressed")
        var w = AWDLWatch()
        let s1 = [en0, InterfaceSample(name: "awdl0", flags: up, hasAddress: true)]
        let s2 = [en0, InterfaceSample(name: "awdl0", flags: 0, hasAddress: true)]
        check(w.update(s1).text == "awdl0=up,running" && w.update(s1).change == nil, "first sample, no change")
        let ch = w.update(s2)
        check(ch.text == "awdl0=down" && ch.change?.hasPrefix("awdl0 up,running->down") == true && w.update(s2).change == nil, "change once")
        // infra Wi-Fi: path and address agree, en0 only
        let en0ll = InterfaceSample(name: "en0", flags: up, hasAddress: true, routable: false)
        let awdl = InterfaceSample(name: "awdl0", flags: up, hasAddress: true)
        check(LinkNetProbe.infraWiFi(pathEn0: true, samples: [en0]).has, "path and address")
        check(!LinkNetProbe.infraWiFi(pathEn0: false, samples: [en0]).has, "no path")
        check(!LinkNetProbe.infraWiFi(pathEn0: true, samples: [en0ll]).has, "link-local only is no Wi-Fi")
        check(!LinkNetProbe.infraWiFi(pathEn0: true, samples: [awdl]).has, "awdl0 is not en0")
        check(!LinkNetProbe.infraWiFi(pathEn0: true, samples: [InterfaceSample(name: "en0", flags: 0, hasAddress: true)]).has, "en0 down")
        check(LinkNetProbe.infraWiFi(pathEn0: true, samples: [en0ll, en0]).has, "one routable family is enough")
        let fixed = LinkWiFiMonitor(fixed: false)
        check(fixed.current?.has == false, "fixed monitor")
        check(!LinkNetProbe.read().isEmpty, "getifaddrs works")
        print("link discovery tests passed")
    }
}
