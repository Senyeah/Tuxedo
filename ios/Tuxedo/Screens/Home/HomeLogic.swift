// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The decisions of the home screen. Pure.
enum HomeLogic {
    struct Candidate: Equatable {
        var holdsSession: Bool
        var lastUsed: Date?
    }

    /// The card's machine: the one that runs, else the one used last, else the first. `machines` is in list order.
    static func hero(_ machines: [Candidate]) -> Int? {
        if let i = machines.firstIndex(where: \.holdsSession) { return i }
        let used = machines.indices.compactMap { i in machines[i].lastUsed.map { (i, $0) } }
        return used.max { $0.1 < $1.1 }?.0 ?? (machines.isEmpty ? nil : 0)
    }

    enum CardKind: Equatable {
        case running       // Return and Shut Down
        case shuttingDown
        case locked
        case stopped       // by itself
        case plain         // the state's line and its one control
    }

    /// `connecting`: the start has not reached the session.
    static func kind(_ state: ListRowState, connecting: Bool) -> CardKind {
        switch state {
        case .running, .settingUp, .updatingAdditions: return .running
        case .starting: return connecting ? .plain : .running
        case .shuttingDown: return .shuttingDown
        case .locked: return .locked
        case .stoppedUnexpectedly: return .stopped
        default: return .plain
        }
    }

    /// "Debian" from "Debian 13 desktop".
    static func systemWord(_ osName: String?) -> String {
        let words = (osName ?? "").split(separator: " ").prefix { !($0.first?.isNumber ?? false) }
        let name = words.filter { !["desktop", "console", "server"].contains($0.lowercased()) }.joined(separator: " ")
        return name.isEmpty ? "Linux" : name
    }

    static func desktopName(_ desktop: FirstStartPlan.Desktop?) -> String? {
        switch desktop {
        case .plasma?: return "KDE Plasma"
        case .xfce?: return "Xfce"
        default: return nil
        }
    }

    static func used(_ lastUsed: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let lastUsed else { return "never started" }
        if calendar.isDate(lastUsed, inSameDayAs: now) { return "used today" }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(lastUsed, inSameDayAs: before) { return "used yesterday" }
        return "used " + lastUsed.formatted(date: .numeric, time: .omitted)
    }

    /// "Stopped by itself at 14:32"; on another day, "on" and the date.
    static func stoppedLine(_ ended: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let ended else { return "Stopped by itself" }
        if calendar.isDate(ended, inSameDayAs: now) { return "Stopped by itself at " + ended.formatted(date: .omitted, time: .shortened) }
        return "Stopped by itself on " + ended.formatted(date: .numeric, time: .omitted)
    }

    static func cause(_ run: LastRun) -> String? {
        switch run.cause {
        case .memory: return "Tuxedo was close to its memory limit."
        case .tuxedoClosed: return "Linux stopped when Tuxedo closed."
        case .engine:
            guard let first = run.detail?.split(separator: "\n").first, !first.isEmpty else { return "Linux stopped with no reason." }
            return String(first.prefix(120))
        case .asked: return nil // the person asked: an older end does not explain this one
        }
    }

    struct VPNFacts: Equatable {
        var builtIn = false
        var paired = false
        var launchReady = false
        var installed = false
        /// nil: not read yet.
        var connected: Bool?
    }

    /// The quiet line under the machines; nothing when it is not known.
    static func readiness(_ f: VPNFacts) -> (text: String, good: Bool)? {
        guard f.builtIn, f.paired || f.launchReady, let connected = f.connected else { return nil }
        if connected { return ("LocalDevVPN is connected, so Start is quick.", true) }
        return !f.launchReady && f.installed ? ("Start opens LocalDevVPN.", false) : nil
    }

    static func overdue(since: Date?, keptWaiting: Date?, now: Date, wait: TimeInterval) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(max(since, keptWaiting ?? since)) >= wait
    }
}
