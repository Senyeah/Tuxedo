// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Network
#if canImport(Darwin)
import Darwin
#endif

/// Which radio path a listener serves. `infra` has no peer-to-peer (AWDL); `p2p` has.
enum LinkNet: String {
    case infra, p2p
}

/// When peer-to-peer objects may exist. Pure: callers give the Wi-Fi state.
/// auto: only with no infrastructure Wi-Fi, so on Wi-Fi nothing peer-to-peer is ever asked for. on: always. off: never.
struct LinkDiscoveryPolicy {
    struct Candidate: Equatable {
        let id: String
        let net: LinkNet
    }

    struct Choice: Equatable {
        let id: String
        let p2p: Bool
    }

    private(set) var mode: LinkP2PMode
    /// nil until the first reading. Unknown counts as "has Wi-Fi": no peer-to-peer until we know.
    private(set) var hasInfraWiFi: Bool?
    private(set) var started = false

    init(mode: LinkP2PMode = .current) { self.mode = mode }

    mutating func begin(hasInfraWiFi: Bool?) {
        started = true
        self.hasInfraWiFi = hasInfraWiFi
    }
    mutating func end() { started = false }
    mutating func wifi(_ has: Bool) { hasInfraWiFi = has }
    mutating func setMode(_ m: LinkP2PMode) { mode = m }

    var p2pAllowed: Bool {
        switch mode {
        case .on: return true
        case .off: return false
        case .auto: return hasInfraWiFi == false
        }
    }

    /// For the log, when a peer-to-peer object is made.
    var p2pReason: String { mode == .auto ? "no infrastructure Wi-Fi" : "direct link switch" }

    private var nets: Set<LinkNet> { p2pAllowed ? [.infra, .p2p] : [.infra] }

    /// Phone: the listeners that should run now. `linkUp` stops all, so nothing changes during a link.
    func listeners(linkUp: Bool) -> Set<LinkNet> { started && !linkUp ? nets : [] }

    /// iPad: the browsers that should run now.
    func browsers() -> Set<LinkNet> { started ? nets : [] }

    /// iPad: which result to connect to, and whether the connection has peer-to-peer.
    /// Peer-to-peer only for a result that the peer-to-peer browser found.
    func choose(_ candidates: [Candidate]) -> Choice? {
        guard started else { return nil }
        if let c = candidates.first(where: { $0.net == .infra }) { return Choice(id: c.id, p2p: false) }
        guard p2pAllowed, let c = candidates.first(where: { $0.net == .p2p }) else { return nil }
        return Choice(id: c.id, p2p: true)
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
    private var everUsed = 0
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

    /// Peer-to-peer objects made since launch. Zero proves the process never touched AWDL.
    var p2pEverUsed: Int {
        lock.lock(); defer { lock.unlock() }
        return everUsed
    }

    /// For a peer-to-peer object made outside the registry's own tracking, such as the JIT lookup.
    func noteP2PObject() {
        lock.lock(); everUsed += 1; lock.unlock()
    }

    func track(_ kind: Kind, p2p: Bool) -> Int {
        lock.lock()
        next += 1
        if p2p { everUsed += 1 }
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
    /// IPv4 not 0.0.0.0 or 169.254/16, or IPv6 not unspecified and not fe80::/10.
    let routable: Bool

    init(name: String, flags: UInt32, hasAddress: Bool, routable: Bool? = nil) {
        self.name = name
        self.flags = flags
        self.hasAddress = hasAddress
        self.routable = routable ?? hasAddress
    }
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

    /// En0 is the infrastructure Wi-Fi port. Awdl0 and llw0 also have the Wi-Fi type, so we check the name.
    /// Up and a routable address: associated and addressed. (Running is not needed: it can lag.)
    static func en0HasAddress(_ samples: [InterfaceSample]) -> Bool {
        samples.contains { $0.name == "en0" && $0.flags & UInt32(IFF_UP) != 0 && $0.routable }
    }

    /// Infrastructure Wi-Fi: the path monitor and getifaddrs both say en0 is usable. Both, so one stale signal does not decide.
    static func infraWiFi(pathEn0: Bool, samples: [InterfaceSample]) -> (has: Bool, text: String) {
        let addr = en0HasAddress(samples)
        return (pathEn0 && addr, "en0 path=\(pathEn0 ? "satisfied" : "unsatisfied") addr=\(addr ? "routable" : "none")")
    }

    private static func isRoutable(_ a: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(a.pointee.sa_family) {
        case AF_INET:
            return a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                let b = UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                return b != 0 && b >> 16 != 0xA9FE
            }
        case AF_INET6:
            return a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                let w = $0.pointee.sin6_addr
                let bytes = withUnsafeBytes(of: w) { Array($0) }
                let unspecified = bytes.allSatisfy { $0 == 0 }
                let linkLocal = bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
                return !unspecified && !linkLocal
            }
        default: return false
        }
    }

    static func read() -> [InterfaceSample] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [InterfaceSample] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            let fam = a.ifa_addr.map { Int32($0.pointee.sa_family) }
            let has = fam == AF_INET || fam == AF_INET6
            out.append(InterfaceSample(name: String(cString: a.ifa_name), flags: a.ifa_flags, hasAddress: has,
                                       routable: has && a.ifa_addr.map { isRoutable($0) } == true))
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

/// Whether this device has infrastructure Wi-Fi, and when that changes. Shared by the apps.
final class LinkWiFiMonitor {
    static let shared = LinkWiFiMonitor()

    struct Reading: Equatable {
        let has: Bool
        let text: String
    }

    private let lock = NSLock()
    private var reading: Reading?
    private var observers: [Int: (Reading) -> Void] = [:]
    private var next = 0
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "tuxedo.link.wifi")

    /// `fixed` is for tests: no path monitor, a set answer.
    init(fixed: Bool? = nil) {
        if let fixed { reading = Reading(has: fixed, text: "en0 fixed") }
        isFixed = fixed != nil
    }
    private let isFixed: Bool

    var current: Reading? {
        lock.lock(); defer { lock.unlock() }
        return reading
    }

    /// Runs on the main queue: now when a reading exists, and after each change.
    @discardableResult
    func observe(_ f: @escaping (Reading) -> Void) -> Int {
        lock.lock()
        next += 1
        let id = next
        observers[id] = f
        let r = reading
        lock.unlock()
        if let r { DispatchQueue.main.async { f(r) } }
        start()
        return id
    }

    func remove(_ id: Int) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    func start() {
        lock.lock()
        guard !isFixed, monitor == nil else { lock.unlock(); return }
        let m = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor = m
        lock.unlock()
        m.pathUpdateHandler = { [weak self] path in
            let en0 = path.status == .satisfied && path.availableInterfaces.contains { $0.name == "en0" && $0.type == .wifi }
            self?.update(pathEn0: en0)
        }
        m.start(queue: queue)
    }

    private func update(pathEn0: Bool) {
        let r = LinkNetProbe.infraWiFi(pathEn0: pathEn0, samples: LinkNetProbe.read())
        let new = Reading(has: r.has, text: r.text)
        lock.lock()
        let changed = reading?.has != new.has
        reading = new
        let obs = Array(observers.values)
        lock.unlock()
        guard changed else { return }
        DispatchQueue.main.async { obs.forEach { $0(new) } }
    }
}
