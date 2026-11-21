// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Hidden UserDefaults `link.transport`: auto (default), aware, network. For tests: it forces one link.
enum LinkTransportOverride: String {
    case auto, aware, network

    static let defaultsKey = "link.transport"

    static var current: LinkTransportOverride {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(LinkTransportOverride.init(rawValue:)) ?? .auto
    }
}

/// Which link to run now: Wi-Fi Aware first, the Wi-Fi network link as the fallback. Pure: callers give the clock.
/// The fallback runs only when Wi-Fi Aware is not usable, or made no connection for `awareGrace` while a fallback endpoint exists.
/// One link at a time. After any link ends, Wi-Fi Aware gets its grace time again.
struct LinkTransportPolicy {
    enum Role { case publisher, subscriber }

    static let awareGrace: TimeInterval = 8

    let role: Role
    private(set) var override: LinkTransportOverride
    private(set) var awareSupported = false
    private(set) var awarePaired = 0
    /// When the wait for a link began. Nil while stopped.
    private(set) var waitingSince: TimeInterval?
    /// The link that is up now.
    private(set) var active: LinkTransportKind?

    init(role: Role, override: LinkTransportOverride = .current) {
        self.role = role
        self.override = override
    }

    mutating func setOverride(_ o: LinkTransportOverride) { override = o }

    /// `supported`: the device, the OS and the entitlement allow Wi-Fi Aware. `paired`: the paired devices.
    mutating func aware(supported: Bool, paired: Int) {
        awareSupported = supported
        awarePaired = paired
    }

    /// Wi-Fi Aware can work now. Without a paired device nothing can connect.
    var awareUsable: Bool { override != .network && awareSupported && awarePaired > 0 }

    /// The wait for a link begins: the session or the screen is ready to connect. Wi-Fi Aware gets its grace time.
    mutating func begin(now: TimeInterval) {
        guard waitingSince == nil else { return }
        waitingSince = now
        active = nil
    }

    mutating func stop() {
        waitingSince = nil
        active = nil
    }

    mutating func connected(_ kind: LinkTransportKind) { active = kind }

    /// The link ended. Wi-Fi Aware comes first again.
    mutating func ended(now: TimeInterval) {
        active = nil
        if waitingSince != nil { waitingSince = now }
    }

    /// Run the Wi-Fi Aware listener or browser now. Not while a link is up: the radio rests.
    var wantsAware: Bool { waitingSince != nil && active == nil && awareUsable }

    /// Run the fallback now. A phone only listens, so it always does, unless Wi-Fi Aware is forced. A screen connects:
    /// only when Wi-Fi Aware is not usable, or after the grace time, and only with a fallback endpoint.
    func wantsNetwork(now: TimeInterval, endpointAvailable: Bool) -> Bool {
        guard waitingSince != nil, active == nil, override != .aware else { return false }
        switch role {
        case .publisher: return true
        case .subscriber: return endpointAvailable && fallbackAllowed(now: now)
        }
    }

    /// The fallback may carry a link now, whether an endpoint exists or not.
    func fallbackAllowed(now: TimeInterval) -> Bool {
        guard let since = waitingSince, active == nil, override != .aware else { return false }
        return !awareUsable || now - since >= Self.awareGrace
    }

    /// When to ask again: the end of the grace time. Nil when no time decides anything.
    func nextCheck(now: TimeInterval) -> TimeInterval? {
        guard role == .subscriber, let since = waitingSince, active == nil, awareUsable, override == .auto else { return nil }
        let at = since + Self.awareGrace
        return at > now ? at : nil
    }

    /// For the log.
    var text: String {
        "override=\(override.rawValue) awareSupported=\(awareSupported) awarePaired=\(awarePaired) awareUsable=\(awareUsable) active=\(active?.rawValue ?? "none")"
    }
}
