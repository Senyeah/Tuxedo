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

    static func policy(_ mode: LinkP2PMode = .auto) -> P {
        var p = P(mode: mode)
        p.begin(now: 100)
        return p
    }

    static func main() {
        // infra result at 0.1 s: connect infra at once
        var p = policy()
        check(p.choose([cand("a", .infra)], now: 100.1) == P.Choice(id: "a", p2p: false), "infra at 0.1 s")
        check(p.browsers(now: 100.1, haveInfra: true) == [.infra], "no p2p browser with infra found")
        // only p2p results: wait, then p2p at 4 s
        check(p.choose([cand("a", .p2p)], now: 100.5) == nil, "p2p result at 0.5 s waits")
        check(p.choose([cand("a", .p2p)], now: 103.9) == nil, "p2p result at 3.9 s waits")
        check(p.choose([cand("a", .p2p)], now: 104) == P.Choice(id: "a", p2p: true), "p2p at 4 s")
        check(p.fallbackAt == 104, "fallback time")
        // p2p at 0.5 s then infra at 2 s: infra
        check(p.choose([cand("a", .p2p), cand("a", .infra)], now: 102) == P.Choice(id: "a", p2p: false), "infra beats an earlier p2p")
        // nothing: keep browsing both after the delay
        check(p.choose([], now: 110) == nil, "nothing to choose")
        check(p.browsers(now: 101, haveInfra: false) == [.infra], "infra browser only before the delay")
        check(p.browsers(now: 104, haveInfra: false) == [.infra, .p2p], "both browsers after the delay")
        check(p.browsers(now: 110, haveInfra: true) == [.infra], "p2p browser stops when infra appears")
        // a phone listener
        check(p.listeners(now: 100.5, linkUp: false) == [.infra], "infra listener at once")
        check(p.listeners(now: 104, linkUp: false) == [.infra, .p2p], "p2p listener after the delay")
        check(p.listeners(now: 110, linkUp: true).isEmpty, "no listener while a link is up")
        // a new browse starts the clock again
        p.end()
        check(p.choose([cand("a", .infra)], now: 200) == nil && p.browsers(now: 200, haveInfra: false).isEmpty, "idle after end")
        p.begin(now: 200)
        check(p.choose([cand("a", .p2p)], now: 201) == nil, "reconnect starts with infra again")
        // modes
        let on = policy(.on)
        check(on.choose([cand("a", .infra)], now: 100) == P.Choice(id: "a", p2p: true) && on.browsers(now: 100, haveInfra: false) == [.p2p]
              && on.listeners(now: 100, linkUp: false) == [.p2p], "mode on")
        let off = policy(.off)
        check(off.choose([cand("a", .p2p)], now: 200) == nil && off.choose([cand("a", .infra)], now: 100) == P.Choice(id: "a", p2p: false)
              && off.browsers(now: 200, haveInfra: false) == [.infra] && off.listeners(now: 200, linkUp: false) == [.infra]
              && off.fallbackAt == nil, "mode off")
        check(P(mode: .auto).listeners(now: 1000, linkUp: false).isEmpty, "not started")

        // registry
        let r = LinkNetRegistry()
        let a = r.track(.listener, p2p: false), b = r.track(.listener, p2p: true), c = r.track(.connection, p2p: true)
        check(r.counts.text == "listeners:1 browsers:0 connections:1" && r.counts.totalText == "listeners:2 browsers:0 connections:1", "registry \(r.counts.text)")
        r.release(b); r.release(c); r.release(a); r.release(a)
        check(r.counts == LinkNetRegistry.Counts(), "registry empty")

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
        check(!LinkNetProbe.read().isEmpty, "getifaddrs works")
        print("link discovery tests passed")
    }
}
