// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What the Installing page says for one install: the stage, the reason for a wait, the numbers and which buttons make sense.
/// Pure: the page feeds it the queue's facts and draws the answer.
struct InstallingLines: Equatable {
    enum Action: Equatable {
        case none
        case pause
        case resume
        /// A failed install: the button's label, and whether it needs the app to download again.
        case retry(label: String)
    }

    var stage: String
    var detail: String?
    /// Why it waits, when it does.
    var reason: String?
    var fraction: Double
    var action: Action
    /// The failure text and, for low storage, the way to free space.
    var failure: String?
    var freeUpSpace = false
    /// "Start" is offered.
    var ready = false
    var stopping = false
}

enum InstallingModel {
    struct Facts {
        var row: InstallRow?
        var phase: InstallPhase?
        /// The file check runs (the download is complete).
        var checking = false
        var received: Int64 = 0
        var total: Int64 = 0
        var fraction: Double = 0
        var name = ""
        /// The name of the machine another one waits for.
        var otherName: (UUID) -> String? = { _ in nil }
        var device = "iPhone"
    }

    /// "212 of 353 MB", decimal as the catalogue says.
    static func pair(_ done: Int64, of total: Int64) -> String {
        "\(max(done, 0) / 1_000_000) of \(max(total, 0) / 1_000_000) MB"
    }

    static func lines(_ f: Facts) -> InstallingLines {
        guard let row = f.row else {
            return InstallingLines(stage: "Waiting", detail: nil, reason: nil, fraction: 0, action: .none)
        }
        let bytes = f.total > 0 ? pair(f.received, of: f.total) : nil
        func waiting(_ text: String) -> InstallingLines {
            InstallingLines(stage: "Waiting", detail: nil, reason: text, fraction: f.fraction, action: .none)
        }
        switch row {
        case .waitingWiFi: return waiting("Waiting for Wi-Fi.")
        case .waitingInternet: return waiting("Waiting for the internet.")
        case .waitingStorage: return waiting("Waiting for storage space.")
        case .waitingOther(let id): return waiting("Waiting for “\(f.otherName(id) ?? "another machine")”.")
        case .waitingDisk: return waiting("Waiting to prepare the disk.")
        case .downloading:
            if f.checking || f.phase == .checking {
                return InstallingLines(stage: "Verifying SHA-256", detail: nil, reason: nil, fraction: f.fraction, action: .none)
            }
            return InstallingLines(stage: "Downloading Debian", detail: bytes, reason: nil, fraction: f.fraction, action: .pause)
        case .onHold(let done, let total):
            return InstallingLines(stage: "Paused", detail: pair(done, of: total), reason: nil, fraction: f.fraction, action: .resume)
        case .openApp:
            return InstallingLines(stage: "Waiting", detail: nil, reason: "Open Tuxedo to continue.", fraction: f.fraction, action: .none)
        case .preparing:
            return InstallingLines(stage: "Preparing the disk", detail: "LZFSE decode and sparse unpack.", reason: nil, fraction: f.fraction, action: .none)
        case .finishing:
            return InstallingLines(stage: "Finishing", detail: nil, reason: nil, fraction: f.fraction, action: .none)
        case .failed(let failure):
            let text = failure.message(name: f.name, total: f.total, device: f.device)
            return InstallingLines(stage: failure.kind == .needsNewerApp ? "Cannot install" : "Stopped", detail: nil, reason: nil,
                                   fraction: f.fraction, action: failure.retryable ? .retry(label: retryLabel(failure)) : .none,
                                   failure: text, freeUpSpace: failure.kind == .lowStorage)
        case .ready:
            return InstallingLines(stage: "Ready to start", detail: nil, reason: nil, fraction: 1, action: .none, ready: true)
        case .cancelling:
            return InstallingLines(stage: "Stopping…", detail: nil, reason: nil, fraction: f.fraction, action: .none, stopping: true)
        }
    }

    /// The button that follows the failure (SHARED 3.7).
    static func retryLabel(_ failure: InstallFailure) -> String {
        switch failure.kind {
        case .notFound: return "Try Again"
        case .damaged, .prepareFailed, .wrongSize: return "Download Again"
        default: return "Resume"
        }
    }
}

/// The time left of a download, from the bytes of the last seconds. nil until it can be measured, and while it stalls.
struct TransferRate: Equatable {
    static let window: TimeInterval = 10
    static let minimum: TimeInterval = 3
    private var samples: [(at: TimeInterval, bytes: Int64)] = []

    static func == (a: TransferRate, b: TransferRate) -> Bool { a.samples.map(\.at) == b.samples.map(\.at) && a.samples.map(\.bytes) == b.samples.map(\.bytes) }

    mutating func add(_ bytes: Int64, at now: TimeInterval) {
        if let last = samples.last, bytes < last.bytes { samples = [] }
        samples.append((now, bytes))
        samples.removeAll { now - $0.at > Self.window }
    }

    mutating func reset() { samples = [] }

    func secondsLeft(total: Int64) -> Int? {
        guard let first = samples.first, let last = samples.last, last.at - first.at >= Self.minimum,
              last.bytes > first.bytes, total > last.bytes else { return nil }
        let rate = Double(last.bytes - first.bytes) / (last.at - first.at)
        return max(1, Int((Double(total - last.bytes) / rate).rounded(.up)))
    }

    static func text(_ seconds: Int) -> String {
        if seconds < 60 { return "About \(seconds) s left" }
        if seconds < 3600 { return "About \((seconds + 59) / 60) min left" }
        return "About \(seconds / 3600) h \(seconds % 3600 / 60) min left"
    }
}
