// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which radio path a listener serves. `infra` has no peer-to-peer (AWDL); `p2p` has.
enum LinkNet: String {
    case infra, p2p
}

/// When peer-to-peer objects may exist. Pure: callers give the clock.
struct LinkDiscoveryPolicy {
    static let fallbackDelay: TimeInterval = 4

    struct Candidate: Equatable {
        let id: String
        let net: LinkNet
    }

    struct Choice: Equatable {
        let id: String
        let p2p: Bool
    }

    let mode: LinkP2PMode
    let delay: TimeInterval
    private(set) var startedAt: TimeInterval?

    init(mode: LinkP2PMode = .current, delay: TimeInterval = fallbackDelay) {
        self.mode = mode
        self.delay = delay
    }

    mutating func begin(now: TimeInterval) { startedAt = now }
    mutating func end() { startedAt = nil }

    private func fallbackDue(_ now: TimeInterval) -> Bool {
        guard let s = startedAt else { return false }
        return now - s >= delay
    }

    /// The time when the fallback starts, nil when it never does.
    var fallbackAt: TimeInterval? { mode == .auto ? startedAt.map { $0 + delay } : nil }

    /// Phone: the listeners that should run now. `linkUp` stops all.
    func listeners(now: TimeInterval, linkUp: Bool) -> Set<LinkNet> {
        guard startedAt != nil, !linkUp else { return [] }
        switch mode {
        case .off: return [.infra]
        case .on: return [.p2p]
        case .auto: return fallbackDue(now) ? [.infra, .p2p] : [.infra]
        }
    }

    /// iPad: the browsers that should run now. `haveInfra` is a matching infra result.
    func browsers(now: TimeInterval, haveInfra: Bool) -> Set<LinkNet> {
        guard startedAt != nil else { return [] }
        switch mode {
        case .off: return [.infra]
        case .on: return [.p2p]
        case .auto: return (fallbackDue(now) && !haveInfra) ? [.infra, .p2p] : [.infra]
        }
    }

    /// iPad: which result to connect to now, and whether the connection has peer-to-peer.
    func choose(_ candidates: [Candidate], now: TimeInterval) -> Choice? {
        guard startedAt != nil else { return nil }
        switch mode {
        case .on:
            return candidates.first.map { Choice(id: $0.id, p2p: true) }
        case .off:
            return candidates.first { $0.net == .infra }.map { Choice(id: $0.id, p2p: false) }
        case .auto:
            if let c = candidates.first(where: { $0.net == .infra }) { return Choice(id: c.id, p2p: false) }
            guard fallbackDue(now), let c = candidates.first(where: { $0.net == .p2p }) else { return nil }
            return Choice(id: c.id, p2p: true)
        }
    }
}

/// Counts the listeners, browsers and connections an app holds, and how many have peer-to-peer. Thread-safe.
final class LinkNetRegistry {
    static let shared = LinkNetRegistry()

    enum Kind: Int { case listener, browser, connection }

    struct Counts: Equatable {
        var total = [0, 0, 0]
        var p2p = [0, 0, 0]

        var text: String { "listeners:\(p2p[0]) browsers:\(p2p[1]) connections:\(p2p[2])" }
        var totalText: String { "listeners:\(total[0]) browsers:\(total[1]) connections:\(total[2])" }
    }

    private let lock = NSLock()
    private var items: [Int: (Kind, Bool)] = [:]
    private var next = 0
    /// Called on change, outside the lock.
    var onChange: ((Counts) -> Void)?

    var counts: Counts {
        lock.lock(); defer { lock.unlock() }
        return Self.count(items)
    }

    private static func count(_ items: [Int: (Kind, Bool)]) -> Counts {
        var c = Counts()
        for (k, p) in items.values {
            c.total[k.rawValue] += 1
            if p { c.p2p[k.rawValue] += 1 }
        }
        return c
    }

    func track(_ kind: Kind, p2p: Bool) -> Int {
        lock.lock()
        next += 1
        let id = next
        items[id] = (kind, p2p)
        let c = Self.count(items)
        lock.unlock()
        onChange?(c)
        return id
    }

    func release(_ id: Int?) {
        guard let id else { return }
        lock.lock()
        let had = items.removeValue(forKey: id) != nil
        let c = Self.count(items)
        lock.unlock()
        if had { onChange?(c) }
    }
}

/// The state of the awdl0 interface.
struct AWDLState: Equatable {
    var present: Bool
    var up: Bool
    var running: Bool

    var text: String { !present ? "absent" : (up ? (running ? "up,running" : "up") : "down") }
}

struct InterfaceSample: Equatable {
    let name: String
    let flags: UInt32
    let hasAddress: Bool
}

enum LinkNetProbe {
    /// One entry for each (interface, address family). The flags are the same for all entries of an interface.
    static func awdl(_ samples: [InterfaceSample]) -> AWDLState {
        guard let f = samples.first(where: { $0.name == "awdl0" })?.flags else { return AWDLState(present: false, up: false, running: false) }
        return AWDLState(present: true, up: f & UInt32(IFF_UP) != 0, running: f & UInt32(IFF_RUNNING) != 0)
    }

    /// Names of interfaces that are up and have an inet or inet6 address, sorted.
    static func addressed(_ samples: [InterfaceSample]) -> [String] {
        Set(samples.filter { $0.hasAddress && $0.flags & UInt32(IFF_UP) != 0 }.map { $0.name }).sorted()
    }

    static func read() -> [InterfaceSample] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [InterfaceSample] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            let fam = a.ifa_addr.map { Int32($0.pointee.sa_family) }
            out.append(InterfaceSample(name: String(cString: a.ifa_name), flags: a.ifa_flags,
                                       hasAddress: fam == AF_INET || fam == AF_INET6))
        }
        return out
    }
}

/// Reports a change of awdl0 once.
struct AWDLWatch {
    private(set) var last: AWDLState?

    /// The stats field, and a change text when the state differs from the last sample.
    mutating func update(_ samples: [InterfaceSample]) -> (text: String, change: String?) {
        let now = LinkNetProbe.awdl(samples)
        var change: String?
        if let l = last, l != now {
            change = "awdl0 \(l.text)->\(now.text) addressed=\(LinkNetProbe.addressed(samples).joined(separator: ","))"
        }
        last = now
        return ("awdl0=\(now.text)", change)
    }

    mutating func sample() -> (text: String, change: String?, addressed: String) {
        let s = LinkNetProbe.read()
        let r = update(s)
        return (r.text, r.change, LinkNetProbe.addressed(s).joined(separator: ","))
    }
}
