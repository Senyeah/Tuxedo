// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The counters of one look at the engine and the app. They only rise, except memory.
struct VitalsSample: Equatable {
    var at: TimeInterval
    var cpuMS: UInt64
    var guestMS: [UInt64]
    var framesIn: UInt64
    var framesOut: UInt64
    var usedMB: Int
    var freeMB: Int
}

/// What the screens show of a running machine.
struct Vitals: Equatable {
    /// 100 is one whole core.
    var cpuPercent: Int
    /// The load of each guest CPU, 0 to 1.
    var cores: [Double]
    var usedMB: Int
    /// 0: iOS does not say.
    var freeMB: Int
    var packetsInPerSecond: Int
    var packetsOutPerSecond: Int
    /// ProcessInfo.ThermalState.
    var heat: Int = 0

    var limitMB: Int? { freeMB > 0 ? usedMB + freeMB : nil }

    /// nil: the clock did not move, or a counter went back (a new machine).
    static func between(_ a: VitalsSample, _ b: VitalsSample, heat: Int) -> Vitals? {
        let ms = (b.at - a.at) * 1000
        guard ms > 1, b.cpuMS >= a.cpuMS, b.framesIn >= a.framesIn, b.framesOut >= a.framesOut else { return nil }
        let cores = b.guestMS.enumerated().map { i, now -> Double in
            let before = i < a.guestMS.count ? a.guestMS[i] : 0
            return now >= before ? min(Double(now - before) / ms, 1) : 0
        }
        return Vitals(cpuPercent: Int((Double(b.cpuMS - a.cpuMS) / ms * 100).rounded()), cores: cores, usedMB: b.usedMB, freeMB: b.freeMB,
                      packetsInPerSecond: Int((Double(b.framesIn - a.framesIn) / ms * 1000).rounded()),
                      packetsOutPerSecond: Int((Double(b.framesOut - a.framesOut) / ms * 1000).rounded()), heat: heat)
    }
}

/// How many guest CPUs Linux sees as fast: the first two, the rest efficient (the engine's cpu-map).
enum CoreKinds {
    static let performance = 2
    static func isPerformance(_ index: Int) -> Bool { index < performance }
    static func text(_ count: Int) -> String {
        let fast = min(count, performance), slow = max(count - performance, 0)
        return slow == 0 ? "\(fast) P-core\(fast == 1 ? "" : "s")" : "\(fast) P-core\(fast == 1 ? "" : "s"), \(slow) E-core\(slow == 1 ? "" : "s")"
    }
}

/// The settings a running machine takes only at its next start, and which of them wait now.
struct PendingChanges: Equatable {
    enum Item: String, CaseIterable { case memory, processors, graphics, videoDecoding, videoEncoding }

    var items: [Item]
    var isEmpty: Bool { items.isEmpty }
    func contains(_ item: Item) -> Bool { items.contains(item) }

    /// `started`: the machine as it was when the session started. `fallbackCpus`: the count a machine with none saved gets.
    static func between(started: VirtualMachine, now: VirtualMachine, fallbackCpus: Int) -> PendingChanges {
        PendingChanges(items: Item.allCases.filter {
            switch $0 {
            case .memory: return started.ramMB != now.ramMB
            case .processors: return started.cpuCount(fallback: fallbackCpus) != now.cpuCount(fallback: fallbackCpus)
            case .graphics: return (started.accel == true) != (now.accel == true)
            case .videoDecoding: return started.decodesVideo != now.decodesVideo
            case .videoEncoding: return started.encodesVideo != now.encodesVideo
            }
        })
    }
}

/// A session that is live, written as it runs: iOS ends an app with no word, so the next launch reads how it was.
struct LiveRecord: Codable, Equatable {
    var machine: UUID
    var started: Date
    var seen: Date
    var usedMB: Int
    var freeMB: Int
    var heat: Int

    static let key = "tux.session.live"

    var lastRun: LastRun {
        LastRun(cause: LastRun.closedCause(usedMB: usedMB, freeMB: freeMB), started: started, ended: seen, usedMB: usedMB, freeMB: freeMB, heat: heat)
    }

    static func read(_ d: UserDefaults = .standard) -> LiveRecord? { d.data(forKey: key).flatMap { try? JSONDecoder().decode(LiveRecord.self, from: $0) } }
    static func write(_ r: LiveRecord?, _ d: UserDefaults = .standard) {
        guard let r, let data = try? JSONEncoder().encode(r) else { d.removeObject(forKey: key); return }
        d.set(data, forKey: key)
    }
}

/// Tells when Linux shows something to work with: a desktop fills the screen, a text login stands still.
/// The boot between them is black, or text that moves.
struct DrawWatch: Equatable {
    static let side = 48
    /// A pixel brighter than this is lit. A dark desktop still passes.
    static let dark = 24
    static let desktopShare = 0.2
    static let textShare = 0.002
    /// Boot text pauses for less than this; a login stays.
    static let stillFor: TimeInterval = 3
    /// The picture shows after this, whatever it is.
    static let longest: TimeInterval = 25

    private var began: TimeInterval?
    private var last: [UInt8] = []
    private var stillSince: TimeInterval?

    static func lit(_ bgra: [UInt8]) -> Double {
        guard bgra.count >= 4 else { return 0 }
        var n = 0
        for i in stride(from: 0, to: bgra.count - 3, by: 4) where Int(max(bgra[i], bgra[i + 1], bgra[i + 2])) > dark { n += 1 }
        return Double(n) / Double(bgra.count / 4)
    }

    /// `bgra` empty: there is no picture yet.
    mutating func look(at now: TimeInterval, bgra: [UInt8]) -> Bool {
        let start = began ?? now
        began = start
        if now - start >= Self.longest { return true }
        let share = Self.lit(bgra)
        if share >= Self.desktopShare { return true }
        guard share >= Self.textShare, bgra == last else {
            last = bgra
            stillSince = now
            return false
        }
        return now - (stillSince ?? now) >= Self.stillFor
    }
}
