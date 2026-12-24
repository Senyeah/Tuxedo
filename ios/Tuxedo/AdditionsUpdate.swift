// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// An update of the Tuxedo packages in the running machine: the CD goes in, its agent answers, one job runs. Pure:
/// TuxAdditions feeds it the replayed events and one tick for each second that the app runs, and does its effects.
struct AdditionsUpdate: Equatable {
    enum Phase: Equatable {
        case agent, install
        case finished(Outcome)
    }

    enum Outcome: Equatable {
        case updated, upToDate
        case failed(Failure)
    }

    enum Failure: Equatable {
        /// The app has no media, or it did not open.
        case media(String)
        /// The launcher in Linux refused the media.
        case refused(String)
        /// No report at all: tux-guest is older than 1.11.0, or absent.
        case noAgent
        /// Linux reported before, and nothing came for this insert.
        case silent
        case notSent(String)
        case step(message: String, code: String?)
        case cancelled
        case machineStopped
        /// The job ended well, and these packages kept their version.
        case unchanged([AdditionsPolicy.Change])
    }

    enum Effect: Equatable { case send(AdditionsUpdateJob) }

    /// The insert (or nudge) whose agent does the job.
    private(set) var target: Int
    private(set) var phase = Phase.agent
    /// What the job changes, from the report before it.
    private(set) var changes: [AdditionsPolicy.Change]
    private(set) var jobID: String?
    /// Seconds in each phase that the app ran; a suspended app adds none, so no limit ends while iOS holds the app.
    private(set) var agentSeconds = 0
    private(set) var installSeconds = 0
    /// Linux sent a report before this update.
    private let knewGuest: Bool

    /// A report that never came in this time: 60 s with no earlier report, 90 s with one (the launcher copies 40 MB and checks it).
    static let firstReportLimit = 60
    static let agentLimit = Int(AdditionsPolicy.jobStartTimeout)

    init(target: Int, state: AdditionsState, versions: AdditionsVersions?) {
        self.target = target
        knewGuest = state.report != nil
        changes = Self.changes(state.caps, versions)
    }

    init(failed: Failure, state: AdditionsState, versions: AdditionsVersions?) {
        self.init(target: 0, state: state, versions: versions)
        phase = .finished(.failed(failed))
    }

    static func changes(_ caps: AdditionsCaps?, _ versions: AdditionsVersions?) -> [AdditionsPolicy.Change] {
        guard let caps, let versions else { return [] }
        return AdditionsPolicy.changes(installed: caps.installed, bundled: versions.packages, optional: versions.optional)
    }

    var active: Bool { if case .finished = phase { return false } else { return true } }
    var outcome: Outcome? { if case .finished(let o) = phase { return o } else { return nil } }
    var failure: Failure? { if case .failed(let f)? = outcome { return f } else { return nil } }

    /// One second of the running app.
    mutating func tick() {
        switch phase {
        case .agent:
            agentSeconds += 1
            if agentSeconds >= (knewGuest ? Self.agentLimit : Self.firstReportLimit) { end(.failed(knewGuest ? .silent : .noAgent)) }
        case .install: installSeconds += 1
        case .finished: break
        }
    }

    /// After every change of the replayed state.
    mutating func advance(_ state: AdditionsState, versions: AdditionsVersions?, makeID: () -> String = AdditionsJob.newID) -> Effect? {
        switch phase {
        case .agent, .finished(.failed(.noAgent)), .finished(.failed(.silent)): // an answer that comes late still counts
            guard jobID == nil else { return nil }
            if let why = state.badMedia {
                end(.failed(.refused(why)))
                return nil
            }
            guard state.inserted, let report = state.report, (report.n ?? 0) >= target else { return nil }
            guard !report.caps.legacy, AdditionsPolicy.protocolSupported(report) else {
                end(.failed(.refused(report.caps.legacy ? AdditionsText.legacyGuest : AdditionsText.protocolOld)))
                return nil
            }
            changes = Self.changes(report.caps, versions)
            if changes.isEmpty {
                end(.upToDate)
                return nil
            }
            let id = makeID()
            jobID = id
            phase = .install
            return .send(AdditionsUpdateJob(id: id))
        case .install:
            guard let job = state.job, job.id == jobID, job.over else { return nil }
            end(Self.outcome(job, caps: state.caps, versions: versions))
            return nil
        case .finished:
            return nil
        }
    }

    private static func outcome(_ job: AdditionsJobProgress, caps: AdditionsCaps?, versions: AdditionsVersions?) -> Outcome {
        switch job.stopped {
        case .cancelled?: return .failed(.cancelled)
        case .noAnswer?: return .failed(.silent)
        case .badMedia(let why)?: return .failed(.refused(why))
        case nil: break
        }
        guard job.done?.ok == true else {
            let step = job.steps[0]
            if step?.code == "cancelled" || step?.status == .skipped { return .failed(.cancelled) }
            return .failed(.step(message: step?.message ?? "", code: step?.code))
        }
        let left = changes(caps, versions) // the agent reports before it posts done
        return left.isEmpty ? .updated : .failed(.unchanged(left))
    }

    mutating func notSent(_ why: String) { if active { end(.failed(.notSent(why))) } }
    mutating func machineStopped() { if active { end(.failed(.machineStopped)) } }
    /// Before the job is out there is nothing to ask the agent.
    mutating func cancelledBeforeJob() { if phase == .agent { end(.failed(.cancelled)) } }

    private mutating func end(_ outcome: Outcome) { phase = .finished(outcome) }
}

/// The whole job of an update: one step, no choice and no password.
struct AdditionsUpdateJob: Equatable {
    var id: String
    var job: AdditionsJob { AdditionsJob(id: id, steps: [.additionsInstall]) }
}

// MARK: The versions

extension AdditionsPolicy {
    /// tux-status and the helpers of the desktop session keep the code they started with, and a kernel module stays loaded.
    static let needRestart: Set<String> = ["tux-guest", "tux-codec-dkms"]

    /// Linux runs older code than it has on its disk. `booted`: the versions of the first report since it started.
    static func restartNeeded(booted: [String: String]?, now: [String: String]?) -> Bool {
        guard let booted, let now else { return false }
        return needRestart.contains { name in
            guard let old = booted[name], let new = now[name] else { return false }
            return old != new
        }
    }
}

/// What the Additions page of a machine says and offers.
enum AdditionsPageState: Equatable {
    case legacy, noMedia, noReport, updating, failed, restart, available, upToDate

    struct Facts {
        var legacy = false
        var hasMedia = true
        /// The live report of a machine that runs, else the saved one.
        var caps: AdditionsCaps?
        var versions: AdditionsVersions?
        var update: AdditionsUpdate?
        var restartNeeded = false
    }

    static func of(_ f: Facts) -> AdditionsPageState {
        if f.legacy || f.caps?.legacy == true { return .legacy }
        if f.update?.active == true { return .updating }
        if f.update?.failure != nil { return .failed }
        if f.restartNeeded { return .restart }
        if !f.hasMedia { return .noMedia }
        guard let caps = f.caps else { return .noReport }
        return AdditionsUpdate.changes(caps, f.versions).isEmpty ? .upToDate : .available
    }

    var offersUpdate: Bool { self == .available || self == .noReport || self == .failed }

    /// Why Update is off, or nil. `running`: the engine runs this machine and its events are read.
    static func updateBlocker(running: Bool, hasMedia: Bool, jobRunning: Bool) -> String? {
        if !hasMedia { return AdditionsText.notInThisApp }
        if !running { return AdditionsText.needsRunning }
        return jobRunning ? AdditionsText.jobRunning : nil
    }
}

// MARK: Words

extension AdditionsUpdate {
    /// "tux-guest 1.13.0 → 1.14.0", or the package alone when it is new.
    static func line(_ c: AdditionsPolicy.Change) -> String { c.from.map { "\(c.name) \($0) → \(c.to)" } ?? "\(c.name) \(c.to)" }

    var title: String {
        switch phase {
        case .agent, .install: return "Updating Tuxedo Additions"
        case .finished(.updated): return "Tuxedo Additions updated"
        case .finished(.upToDate): return "Tuxedo Additions is up to date"
        case .finished(.failed(.cancelled)): return "Update cancelled"
        case .finished(.failed): return "Update failed"
        }
    }

    /// What failed and the next action, in one or two sentences.
    static func reason(_ f: Failure) -> String {
        switch f {
        case .media(let why), .notSent(let why): return why
        case .refused(let why): return why
        case .noAgent: return "tux-guest is older than 1.11.0 or absent. Run this command in Linux:"
        case .silent: return "The agent sent no report in \(agentLimit) s. Restart Linux and update again."
        case .step(let message, _): return message.isEmpty ? "The install script failed." : AdditionsText.sentence(message)
        case .cancelled: return "Linux keeps the packages that dpkg already configured."
        case .machineStopped: return "The machine stopped during the update. The next update finishes the interrupted dpkg run."
        case .unchanged(let left): return "dpkg kept " + left.map { "\($0.name) \($0.from ?? "(absent)")" }.joined(separator: ", ") + "."
        }
    }
}
