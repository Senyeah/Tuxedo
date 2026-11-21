// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct LinkPolicyTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    typealias P = LinkTransportPolicy

    static func screen(_ o: LinkTransportOverride = .auto, supported: Bool = true, paired: Int = 1, at t: TimeInterval = 100) -> P {
        var p = P(role: .subscriber, override: o)
        p.aware(supported: supported, paired: paired)
        p.begin(now: t)
        return p
    }

    static func phone(_ o: LinkTransportOverride = .auto, supported: Bool = true, paired: Int = 1) -> P {
        var p = P(role: .publisher, override: o)
        p.aware(supported: supported, paired: paired)
        p.begin(now: 0)
        return p
    }

    static func main() {
        screenPolicy()
        phonePolicy()
        overrides()
        keyExchange()
        print("link policy tests passed")
    }

    static func screenPolicy() {
        // Supported with a paired phone: Wi-Fi Aware runs, the fallback waits for the grace time and an endpoint.
        var p = screen()
        check(p.wantsAware && p.awareUsable, "aware runs first")
        check(!p.wantsNetwork(now: 100, endpointAvailable: true), "no fallback at once, even with an endpoint")
        check(!p.wantsNetwork(now: 107.9, endpointAvailable: true), "none before 8 s")
        check(!p.wantsNetwork(now: 108, endpointAvailable: false), "none at 8 s without an endpoint")
        check(p.wantsNetwork(now: 108, endpointAvailable: true), "fallback at 8 s with an endpoint")
        check(p.fallbackAllowed(now: 108) && !p.fallbackAllowed(now: 107), "fallbackAllowed follows the clock")
        check(p.wantsAware, "aware keeps browsing next to a waiting fallback: only one connects")
        check(p.nextCheck(now: 100) == 108 && p.nextCheck(now: 109) == nil, "the next check is the end of the grace time")

        // One link at a time: while a link is up, nothing runs.
        p.connected(.aware)
        check(!p.wantsAware && !p.wantsNetwork(now: 500, endpointAvailable: true) && !p.fallbackAllowed(now: 500), "no browsing while linked")
        check(p.nextCheck(now: 100) == nil, "no timer while linked")
        // A fallback session ends: aware first again, with a new grace time.
        p.connected(.network)
        p.ended(now: 300)
        check(p.wantsAware && !p.wantsNetwork(now: 300, endpointAvailable: true), "after a link ended: aware first")
        check(!p.wantsNetwork(now: 307, endpointAvailable: true) && p.wantsNetwork(now: 308, endpointAvailable: true), "the grace time starts again")
        // The app stops (inactive): nothing runs, and a restart gives a new grace time.
        p.stop()
        check(!p.wantsAware && !p.wantsNetwork(now: 1000, endpointAvailable: true) && p.nextCheck(now: 0) == nil, "stopped: nothing")
        p.begin(now: 2000)
        check(p.wantsAware && !p.wantsNetwork(now: 2001, endpointAvailable: true), "begin again: aware first")

        // Not supported: the fallback at once, aware never.
        let u = screen(supported: false)
        check(!u.wantsAware && !u.awareUsable && u.wantsNetwork(now: 100, endpointAvailable: true), "unsupported: fallback at once")
        check(!u.wantsNetwork(now: 100, endpointAvailable: false), "still needs an endpoint")
        check(u.nextCheck(now: 100) == nil, "no timer when aware is out")
        // Supported with no paired device: the same.
        let n = screen(paired: 0)
        check(!n.wantsAware && n.wantsNetwork(now: 100, endpointAvailable: true), "no paired device: fallback at once")
        // A device gets paired later: aware starts, the fallback waits for the grace time from the start of the wait.
        var late = screen(paired: 0, at: 100)
        late.aware(supported: true, paired: 1)
        check(late.wantsAware, "pairing makes aware usable")
        check(late.wantsNetwork(now: 108, endpointAvailable: true) && !late.wantsNetwork(now: 101, endpointAvailable: true), "grace counts from the start of the wait")
        // Not waiting yet (before begin): nothing.
        var idle = P(role: .subscriber, override: .auto)
        idle.aware(supported: true, paired: 1)
        check(!idle.wantsAware && !idle.wantsNetwork(now: 0, endpointAvailable: true), "before begin: nothing")
        check(P.awareGrace == 8, "the grace time is 8 s")
    }

    static func phonePolicy() {
        // The phone listens on both: Wi-Fi Aware, and the fallback so a screen can find it after the grace time.
        let p = phone()
        check(p.wantsAware && p.wantsNetwork(now: 0, endpointAvailable: true), "phone: both listen")
        check(p.nextCheck(now: 0) == nil, "phone: no timer")
        var linked = phone()
        linked.connected(.aware)
        check(!linked.wantsAware && !linked.wantsNetwork(now: 0, endpointAvailable: true), "phone: none while linked")
        linked.ended(now: 10)
        check(linked.wantsAware && linked.wantsNetwork(now: 10, endpointAvailable: true), "phone: both again after the link")
        let u = phone(supported: false)
        check(!u.wantsAware && u.wantsNetwork(now: 0, endpointAvailable: true), "phone: unsupported listens on the network only")
        let n = phone(paired: 0)
        check(!n.wantsAware && n.wantsNetwork(now: 0, endpointAvailable: true), "phone: no paired device, network only")
    }

    static func overrides() {
        // aware: never the fallback, at any time.
        let a = screen(.aware)
        check(a.wantsAware && !a.wantsNetwork(now: 1000, endpointAvailable: true) && !a.fallbackAllowed(now: 1000), "aware forced: no fallback")
        check(a.nextCheck(now: 100) == nil, "aware forced: no timer")
        check(!phone(.aware).wantsNetwork(now: 0, endpointAvailable: true) && phone(.aware).wantsAware, "aware forced on the phone: no network listener")
        // aware forced with Wi-Fi Aware out: nothing at all.
        let none = screen(.aware, supported: false)
        check(!none.wantsAware && !none.wantsNetwork(now: 1000, endpointAvailable: true), "aware forced but unsupported: nothing runs")
        // network: never aware, the fallback at once.
        let n = screen(.network)
        check(!n.wantsAware && !n.awareUsable && n.wantsNetwork(now: 100, endpointAvailable: true), "network forced: fallback at once, no aware")
        check(!phone(.network).wantsAware && phone(.network).wantsNetwork(now: 0, endpointAvailable: true), "network forced on the phone")
        // The hidden defaults key.
        let d = UserDefaults.standard
        let saved = d.object(forKey: LinkTransportOverride.defaultsKey)
        defer { if let saved { d.set(saved, forKey: LinkTransportOverride.defaultsKey) } else { d.removeObject(forKey: LinkTransportOverride.defaultsKey) } }
        check(LinkTransportOverride.defaultsKey == "link.transport", "the key")
        d.removeObject(forKey: LinkTransportOverride.defaultsKey)
        check(LinkTransportOverride.current == .auto, "default is auto")
        for o in [LinkTransportOverride.auto, .aware, .network] {
            d.set(o.rawValue, forKey: LinkTransportOverride.defaultsKey)
            check(LinkTransportOverride.current == o, "reads \(o.rawValue)")
        }
        d.set("nonsense", forKey: LinkTransportOverride.defaultsKey)
        check(LinkTransportOverride.current == .auto, "a bad value is auto")
        // Changing it live.
        var p = screen()
        p.setOverride(.network)
        check(!p.wantsAware && p.wantsNetwork(now: 100, endpointAvailable: true), "setOverride applies at once")
    }

    // MARK: the fallback key exchange

    static func keyExchange() {
        let phoneStore = InMemoryLinkKeyStore(), screenStore = InMemoryLinkKeyStore()
        let screenID = screenStore.localDeviceID(), phoneID = phoneStore.localDeviceID()
        check(screenID != phoneID, "two devices, two IDs")

        // The first link: no key yet. The phone makes one, both keep it under the other's ID.
        let hello = LinkMessage.peerIdentity(deviceID: screenID, name: "  Hall iPad ")
        let first = LinkKeyExchange.phoneAnswer(to: hello, store: phoneStore, phoneName: "Test iPhone")
        check(first?.madeKey == true && first?.peer == LinkPeer(id: screenID, name: "Hall iPad"), "the phone makes a key and cleans the name")
        guard case let .fallbackKey(id, name, key)? = first?.reply else { fatalError("a fallbackKey comes back") }
        check(id == phoneID && name == "Test iPhone" && key.count == 32, "the reply names the phone and holds 32 bytes")
        check(phoneStore.key(peerID: screenID) == key && phoneStore.peers() == [LinkPeer(id: screenID, name: "Hall iPad")], "the phone keeps the key under the iPad's ID")
        let stored = LinkKeyExchange.screenReceive(first!.reply, store: screenStore)
        check(stored == LinkPeer(id: phoneID, name: "Test iPhone") && screenStore.key(peerID: phoneID) == key, "the iPad keeps the same key under the phone's ID")

        // The next link: the same key comes back, nothing new is made.
        let again = LinkKeyExchange.phoneAnswer(to: hello, store: phoneStore, phoneName: "Test iPhone", makeKey: { fatalError("no new key") })
        check(again?.madeKey == false && again?.reply == first?.reply, "the key is kept, and sent again so an iPad that lost it gets it")
        // A damaged stored key is replaced.
        phoneStore.save(key: Data([1, 2, 3]), peerID: screenID, peerName: "Hall iPad")
        let fixed = LinkKeyExchange.phoneAnswer(to: hello, store: phoneStore, phoneName: "P")
        check(fixed?.madeKey == true && phoneStore.key(peerID: screenID)?.count == 32, "a key of the wrong size is replaced")
        // Another iPad gets its own key.
        let other = LinkKeyExchange.phoneAnswer(to: .peerIdentity(deviceID: "other", name: ""), store: phoneStore, phoneName: "P")
        check(other?.peer.name == "iPad" && phoneStore.key(peerID: "other") != phoneStore.key(peerID: screenID), "a second iPad has its own key, and a fallback name")
        check(phoneStore.peers().count == 2, "two iPads")
        // The keys differ each time they are made.
        check(LinkKeyExchange.randomKey() != LinkKeyExchange.randomKey() && LinkKeyExchange.randomKey().count == 32, "random keys")
        // Wrong messages do nothing.
        check(LinkKeyExchange.phoneAnswer(to: .ping(1), store: phoneStore, phoneName: "P") == nil, "the phone ignores other messages")
        check(LinkKeyExchange.screenReceive(.touchFrame, store: screenStore) == nil, "the iPad ignores other messages")
        check(LinkKeyExchange.screenReceive(.fallbackKey(deviceID: "x", name: "n", key: Data(count: 31)), store: screenStore) == nil
              && screenStore.key(peerID: "x") == nil, "a short key is not stored")
        check(LinkKeyExchange.screenReceive(.fallbackKey(deviceID: "x", name: " ", key: Data(repeating: 5, count: 32)), store: screenStore)?.name == "iPhone", "the iPad names a nameless phone")
    }
}
