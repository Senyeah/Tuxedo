// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// First-start setup as a pure state machine: the ledger rules, the phases with their limits, the job and the texts. No engine, no Keychain, no UIKit. The adapter (FirstStartSession) feeds it events and carries out
/// the effects it returns. It never sees the password: a job spec holds the account name only.
struct FirstStartRunner {
    // MARK: Phases and their limits

    enum Phase: Equatable {
        case startingLinux
        case preparingTools
        case jobSet
        case running
        case attention(Attention)
        case stopped
        case finished(Finish)
        case closed
    }

    enum Attention: Equatable {
        case stepFailed, toolsNotReady, noAnswer, jobNotSent
        /// The saved item is not there.
        case passwordMissing
        /// The item is there and the read was refused (Face ID cancelled, not allowed).
        case passwordNotRead
    }

    enum SecretState: Equatable { case unknown, found, absent, notRead }

    enum NotSent: Equatable { case engine, passwordAbsent, passwordNotRead }

    enum PanelKind: Equatable { case checklist, failure, restart }

    enum Finish: Equatable {
        case ready
        case restart
    }

    /// Where a wait is still open but long: the cover says so.
    enum Stall: Equatable {
        case linuxSlow, linuxNoAnswer, toolsSlow, linuxInstallingTools
    }

    struct Limit: Equatable {
        var slow: TimeInterval?
        var stuck: TimeInterval
    }

    static let startingLimit = Limit(slow: 60, stuck: 150)
    /// Seconds with no report before each try of the install command. An image with old tools never reports by itself.
    static let bootstrapTimes: [TimeInterval] = [10, 45, 90]
    /// The install from the media takes time: the wait for the report is longer once a try went out.
    static let bootstrapStuck: TimeInterval = 300
    static let toolsLimit = Limit(slow: 60, stuck: 120)
    static let ackLimit = Limit(slow: nil, stuck: 90)
    /// No event for this long on a running step.
    static let slowStep: TimeInterval = 600
    static let networkWaitMax: TimeInterval = 180
    /// A stop that the guest does not answer ends here.
    static let stopGrace: TimeInterval = 30
    static let detailLines = 200

    // MARK: Effects

    enum Effect: Equatable, CustomStringConvertible {
        case save(FirstStartPlan)
        case deleteSecret
        case insertMedia
        case sendJob(JobSpec, silent: Bool)
        case cancelJob
        case nudgeAgent
        case setIssue(MachineIssue.Reason?, detail: String?)
        case keepAwake(Bool)
        /// Skip These Steps: the old account prompt must not come back for this machine.
        case dismissAccountPrompt
        /// No report came: the guest may have old tools. The adapter puts the media in and types the install command.
        case typeBootstrap

        var description: String {
            switch self {
            case .save: return "save"
            case .typeBootstrap: return "typeBootstrap"
            case .deleteSecret: return "deleteSecret"
            case .insertMedia: return "insertMedia"
            case .sendJob(let spec, let silent): return "sendJob(\(spec.steps.count) steps, silent \(silent))"
            case .cancelJob: return "cancelJob"
            case .nudgeAgent: return "nudgeAgent"
            case .setIssue(let r, _): return "setIssue(\(r?.rawValue ?? "none"))"
            case .keepAwake(let on): return "keepAwake(\(on))"
            case .dismissAccountPrompt: return "dismissAccountPrompt"
            }
        }
    }

    /// The job, with no password. `job(password:)` is the one place that joins them.
    struct JobSpec: Equatable {
        enum Step: Equatable {
            case tools
            case account(name: String)
            case hostName(String)
            case ssh
            case desktop(String)

            var id: String {
                switch self {
                case .tools: return FirstStartText.toolsStepID
                case .account: return FirstStartPlan.accountStep
                case .hostName: return FirstStartPlan.hostNameStep
                case .ssh: return FirstStartPlan.sshStep
                case .desktop: return FirstStartPlan.desktopStep
                }
            }
        }

        var id: String
        var steps: [Step]

        var needsSecret: Bool { steps.contains { if case .account = $0 { return true } else { return false } } }

        /// The account signs in on its own and joins the sudo group, always.
        func job(password: String?) -> AdditionsJob {
            AdditionsJob(id: id, steps: steps.map { step in
                switch step {
                case .tools: return .additionsInstall
                case .account(let name): return .userSetup(name: name, password: password, sudo: true, autologin: true, lockRoot: true)
                case .hostName(let name): return .hostnameSet(name: name)
                // Password sign-in on: the new account has no key.
                case .ssh: return .sshConfigure(enabled: true, port: 22, passwordAuth: true, rootLogin: false, authorizedKey: nil)
                case .desktop(let id): return .desktopInstall(id: id)
                }
            })
        }
    }

    // MARK: Rows

    struct Row: Equatable, Identifiable {
        enum State: Equatable { case pending, running, done, failed, attention }

        var id: String
        var title: String
        var state: State
        /// The second line under a running row.
        var line: String?
        /// Why a failed row failed.
        var reason: String?
        /// How long a done step took in this session, or how long the running one has run.
        var seconds: Int?
        /// What the guest reports for the running step.
        var percent: Int?
    }

    // MARK: State

    private(set) var plan: FirstStartPlan
    let machineName: String
    let device: String
    private(set) var phase = Phase.startingLinux
    private(set) var activeTime: TimeInterval = 0
    private(set) var imageIsDesktop = false
    private(set) var log: [String] = []
    private(set) var rebootNeeded = false
    /// Row id to the active time its step took.
    private(set) var took: [String: TimeInterval] = [:]
    private var began: [String: TimeInterval] = [:]
    private var phaseSince: TimeInterval = 0
    private var lastTick: TimeInterval?
    private var background = false
    private(set) var secretState = SecretState.unknown
    private(set) var bootstrapTries = 0
    /// The failure sheet or the account sheet is on screen: a job must not start under it.
    private(set) var sheetOpen = false
    /// A report with a network came while a sheet was open: Try Again offers it.
    private(set) var networkRetryQueued = false
    private var skippedNeeds: [String: String] = [:]
    private var stopping = false
    private var stopSince: TimeInterval = 0
    private var startRetryLeft = 1
    private var networkRetryLeft = 1
    private var networkUp: Bool?
    private var lastEvent: TimeInterval = 0
    private var job: Job?
    private var partial = ""
    private var toolsNeeded = false
    private var toolsStatus: Row.State?
    private var toolsCode: String?
    private var reachedTools = false
    private var reachedJob = false
    private let makeID: () -> String

    private struct Job {
        var spec: JobSpec
        var acked = false
        /// Per spec step: the last status the events gave. A finished status is final for this job.
        var status: [Row.State] = []
        var message: [String] = []
        var pct: [Int?] = []
        var since: [TimeInterval?] = []
        var counted: [Bool] = []
    }

    /// nil: no plan, or the plan is closed. Nothing happens for such a machine.
    init?(plan: FirstStartPlan?, machineName: String, device: String = "iPhone", makeID: @escaping () -> String = AdditionsJob.newID) {
        guard var plan, plan.isOpen else { return nil }
        for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
        self.plan = plan
        self.machineName = machineName
        self.device = device
        self.makeID = makeID
    }

    // MARK: Time

    private mutating func advance(_ now: TimeInterval) {
        defer { lastTick = now }
        guard let last = lastTick, !background else { return }
        activeTime += max(0, now - last)
    }

    private var inPhase: TimeInterval { activeTime - phaseSince }

    private mutating func enter(_ next: Phase) {
        phase = next
        phaseSince = activeTime
    }

    /// The machine pauses in the background, so do the limits.
    mutating func setBackground(_ on: Bool, now: TimeInterval) {
        advance(now)
        background = on
    }

    // MARK: Ledger helpers

    private func index(_ id: String) -> Int? { plan.steps.firstIndex { $0.id == id } }
    private func isOpen(_ s: FirstStartPlan.Step) -> Bool { s.status != .done && s.status != .skipped }
    var accountDone: Bool { index(FirstStartPlan.accountStep).map { plan.steps[$0].status == .done || plan.steps[$0].status == .skipped } ?? true }
    private var accountOpen: Bool { !accountDone }
    private var openSteps: [FirstStartPlan.Step] { plan.steps.filter(isOpen) }

    private mutating func mark(_ id: String, _ status: FirstStartPlan.Status, code: String? = nil) -> Bool {
        guard let i = index(id), plan.steps[i].status != status || plan.steps[i].code != code else { return false }
        plan.steps[i].status = status
        plan.steps[i].code = code
        return true
    }

    private var saveEffect: Effect { .save(plan) }

    // MARK: Start

    /// Each Start of the machine. A step that ran when the app died, the engine stopped or Force Stop came is pending again.
    mutating func start(now: TimeInterval) -> [Effect] {
        advance(now)
        for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
        job = nil
        stopping = false
        startRetryLeft = 1
        networkRetryLeft = 1
        secretState = .unknown
        bootstrapTries = 0
        networkRetryQueued = false
        skippedNeeds = [:]
        toolsStatus = nil
        toolsCode = nil
        reachedTools = false
        reachedJob = false
        took = [:]
        began = ["start": activeTime]
        enter(.startingLinux)
        var out: [Effect] = [saveEffect, .keepAwake(true), .setIssue(nil, detail: nil)]
        if accountDone { out.append(.deleteSecret) }
        return out
    }

    /// What the Keychain read gave (once, after the Start gate). Not asked when the account step is done.
    mutating func secret(_ state: SecretState) { secretState = state }

    mutating func setSheetOpen(_ open: Bool) { sheetOpen = open }

    var needsSecret: Bool { accountOpen }

    // MARK: Reports and events

    /// `agentReady`: the agent of this insert has reported (the adapter then calls `agentReady(report:...)`).
    mutating func feed(_ events: [AdditionsEvent], agentReady: Bool, now: TimeInterval) -> [Effect] {
        var out: [Effect] = []
        for e in events { out += event(e, agentReady: agentReady, now: now) }
        return out
    }

    mutating func event(_ e: AdditionsEvent, agentReady: Bool, now: TimeInterval) -> [Effect] {
        advance(now)
        switch e {
        case .report(let r): return report(r, agentReady: agentReady)
        case .ack(let id):
            guard let j = job, j.spec.id == id else { return [] }
            lastEvent = activeTime
            if phase == .jobSet { enter(.running) }
            job?.acked = true
            return []
        case let .step(id, i, status, message, code, pct, needs):
            return step(job: id, index: i, status: status, message: message, code: code, pct: pct, needs: needs)
        case .log(let id, let text):
            guard job?.spec.id == id else { return [] }
            lastEvent = activeTime
            addLog(text)
            return []
        case let .done(id, _, reboot, _):
            return done(job: id, reboot: reboot)
        case .badMedia(_, let why):
            return badMedia(why)
        }
    }

    private mutating func addLog(_ text: String) {
        partial += text
        var lines = partial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        partial = lines.removeLast()
        log += lines
        if log.count > Self.detailLines { log.removeFirst(log.count - Self.detailLines) }
    }

    /// The last lines of the step log; a line still being written counts.
    var detailLines: [String] {
        let all = partial.isEmpty ? log : log + [partial]
        return Array(all.suffix(Self.detailLines))
    }

    private mutating func report(_ r: AdditionsReport, agentReady: Bool) -> [Effect] {
        var out: [Effect] = []
        let wasDown = networkUp != true
        networkUp = r.caps.network
        imageIsDesktop = r.caps.image == "desktop"
        let inFlight = phase == .jobSet || phase == .running
        if !inFlight, phase != .closed {
            // The account is there already: an ok event may have been missed, and the password has no use left.
            // A failed step stays failed: the guest's account may be another one with the same name.
            if let i = index(FirstStartPlan.accountStep), plan.steps[i].status == .pending || plan.steps[i].status == .running,
               r.caps.account?.configured == true, r.caps.account?.name == plan.userName, mark(FirstStartPlan.accountStep, .done) {
                out += [saveEffect, .deleteSecret]
            }
            if let i = index(FirstStartPlan.hostNameStep), isOpen(plan.steps[i]), !plan.hostName.isEmpty, r.caps.hostname == plan.hostName {
                _ = mark(FirstStartPlan.hostNameStep, .done)
                out.append(saveEffect)
            }
        }
        switch phase {
        case .startingLinux:
            if openSteps.isEmpty { return out + finish() }
            out.append(.insertMedia)
            reachTools()
            enter(.preparingTools)
        case .attention(.stepFailed) where r.caps.network && wasDown && networkRetryLeft > 0 && canRetryAutomatically:
            if sheetOpen {
                networkRetryQueued = true
            } else {
                networkRetryLeft -= 1
                out += rerun(silent: true)
            }
        default:
            break
        }
        return out
    }

    /// The tools step is only for a guest with older or missing packages.
    static func toolsNeeded(caps: AdditionsCaps, versions: AdditionsVersions?) -> Bool {
        guard let versions else { return false }
        return !AdditionsPolicy.outdated(installed: caps.installed, bundled: versions.packages).isEmpty
            || !AdditionsPolicy.missing(installed: caps.installed, bundled: versions.packages, optional: versions.optional).isEmpty
    }

    private mutating func buildJob(silent: Bool) -> [Effect] {
        var steps: [JobSpec.Step] = []
        if toolsNeeded, toolsStatus != .done { steps.append(.tools) }
        for s in plan.steps where isOpen(s) {
            switch s.id {
            case FirstStartPlan.accountStep: steps.append(.account(name: plan.userName))
            case FirstStartPlan.hostNameStep: steps.append(.hostName(plan.hostName))
            case FirstStartPlan.sshStep: steps.append(.ssh)
            case FirstStartPlan.desktopStep: steps.append(.desktop(plan.desktop.rawValue))
            default: break
            }
        }
        guard !steps.isEmpty else { return finish() }
        if steps.contains(where: { if case .account = $0 { return true } else { return false } }) {
            switch secretState {
            case .absent:
                reachJob() // the tools were ready; only the password is missing
                return attention(.passwordMissing, issue: .setupNeedsPassword)
            case .notRead, .unknown:
                reachJob()
                return attention(.passwordNotRead, issue: .setupNeedsAttention)
            case .found:
                break
            }
        }
        let spec = JobSpec(id: makeID(), steps: steps)
        job = Job(spec: spec, status: Array(repeating: .pending, count: steps.count), message: Array(repeating: "", count: steps.count),
                  pct: Array(repeating: nil, count: steps.count), since: Array(repeating: nil, count: steps.count),
                  counted: Array(repeating: false, count: steps.count))
        stopping = false
        reachTools()
        reachJob()
        enter(.jobSet)
        return [.sendJob(spec, silent: silent)]
    }

    private mutating func end(_ id: String) {
        guard let at = began[id] else { return }
        took[id] = activeTime - at
        began[id] = nil
    }

    private mutating func reachTools() {
        guard !reachedTools else { return }
        reachedTools = true
        end("start")
        began["prepare"] = activeTime
    }

    private mutating func reachJob() {
        guard !reachedJob else { return }
        reachedJob = true
        end("prepare")
    }

    /// The adapter could not hand the job to the engine, or could not read the password for it.
    mutating func jobNotSent(_ why: NotSent, now: TimeInterval) -> [Effect] {
        advance(now)
        job = nil
        switch why {
        case .engine: return attention(.jobNotSent, issue: .setupNeedsAttention)
        case .passwordAbsent:
            secretState = .absent
            return attention(.passwordMissing, issue: .setupNeedsPassword)
        case .passwordNotRead:
            secretState = .notRead
            return attention(.passwordNotRead, issue: .setupNeedsAttention)
        }
    }

    /// The sheet phase, and the saved issue with the first reason on it, so the list can say it later.
    private mutating func attention(_ a: Attention, issue: MachineIssue.Reason) -> [Effect] {
        enter(.attention(a))
        return [.setIssue(issue, detail: rows.first { $0.reason != nil }?.reason), .keepAwake(false)]
    }

    private mutating func step(job id: String, index i: Int, status: AdditionsStepStatus, message: String, code: String?, pct: Int?, needs: String?) -> [Effect] {
        guard var j = job, j.spec.id == id, j.spec.steps.indices.contains(i) else { return [] }
        lastEvent = activeTime
        j.acked = true
        if phase == .jobSet { enter(.running) }
        var out: [Effect] = []
        let terminal: [Row.State] = [.done, .failed]
        let spec = j.spec.steps[i]
        let known = j.status[i]
        if terminal.contains(known) { job = j; return [] }
        switch status {
        case .running:
            if !j.counted[i] {
                j.counted[i] = true
                j.since[i] = activeTime
                began[spec.id] = activeTime
                if let k = index(spec.id) {
                    plan.steps[k].status = .running
                    plan.steps[k].attempts += 1
                    out.append(saveEffect)
                }
            }
            j.status[i] = .running
            j.message[i] = message
            if let pct { j.pct[i] = min(max(pct, 0), 100) }
        case .ok:
            j.status[i] = .done
            end(spec.id)
            if spec == .tools { toolsStatus = .done }
            if mark(spec.id, .done) { out.append(saveEffect) }
            if spec.id == FirstStartPlan.accountStep { out.append(.deleteSecret) }
            if spec.id == FirstStartPlan.desktopStep { rebootNeeded = true }
        case .failed:
            j.status[i] = .failed
            let known = code.flatMap { FirstStartText.knownCodes.contains($0) ? $0 : nil }
            let why = stopping ? "cancelled" : known
            if spec == .tools { toolsStatus = .failed; toolsCode = why }
            if mark(spec.id, .failed, code: why) { out.append(saveEffect) }
        case .skipped:
            j.status[i] = .pending
            if let needs, needs.count <= 40 { skippedNeeds[spec.id] = needs }
            if mark(spec.id, .pending) { out.append(saveEffect) }
        }
        job = j
        return out
    }

    private var canRetryAutomatically: Bool {
        !plan.steps.contains { $0.status == .failed && ($0.code.map(FirstStartText.finalCodes.contains) ?? false) }
    }

    private mutating func rerun(silent: Bool) -> [Effect] {
        buildJob(silent: silent)
    }

    private mutating func done(job id: String, reboot: Bool) -> [Effect] {
        guard let j = job, j.spec.id == id else { return [] }
        if reboot { rebootNeeded = true }
        // A step that ran has an ended job behind it: leave nothing "running".
        for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
        job = nil
        let out: [Effect] = [saveEffect]
        if stopping {
            // The guest ends a stopped step as failed or skipped: after Stop Setup they are pending, not failures.
            for i in plan.steps.indices where plan.steps[i].status == .failed && plan.steps[i].code == "cancelled" {
                plan.steps[i].status = .pending
                plan.steps[i].code = nil
            }
            if openSteps.isEmpty { return [saveEffect] + finish() } // the last step ended before the stop reached it
            enter(.stopped)
            return [saveEffect, .setIssue(.setupStopped, detail: nil), .keepAwake(false)]
        }
        if openSteps.isEmpty { return out + finish() }
        if startRetryLeft > 0, canRetryAutomatically {
            startRetryLeft -= 1
            return out + rerun(silent: true)
        }
        return out + attention(.stepFailed, issue: .setupNeedsAttention)
    }

    private mutating func finish() -> [Effect] {
        enter(.finished(rebootNeeded ? .restart : .ready))
        return [.setIssue(rebootNeeded ? .restartForSetup : nil, detail: nil), .keepAwake(false), .deleteSecret]
    }

    private mutating func badMedia(_ why: String) -> [Effect] {
        guard phase == .preparingTools || phase == .jobSet else { return [] }
        if !why.isEmpty { addLog(why + "\n") }
        job = nil
        return attention(.toolsNotReady, issue: .setupNeedsAttention)
    }

    // MARK: Agent report for the job

    /// The agent that runs now has reported for this insert: build the job. Call once per insert.
    mutating func agentReady(report: AdditionsReport, versions: AdditionsVersions?, now: TimeInterval) -> [Effect] {
        advance(now)
        guard phase == .preparingTools else { return [] }
        toolsNeeded = Self.toolsNeeded(caps: report.caps, versions: versions)
        return buildJob(silent: false)
    }

    // MARK: Timers

    mutating func tick(now: TimeInterval) -> [Effect] {
        advance(now)
        guard !background else { return [] }
        if phase == .startingLinux, bootstrapTries < Self.bootstrapTimes.count, inPhase >= Self.bootstrapTimes[bootstrapTries] {
            bootstrapTries += 1
            return [.typeBootstrap]
        }
        switch phase {
        case .preparingTools where inPhase >= Self.toolsLimit.stuck:
            return attention(.toolsNotReady, issue: .setupNeedsAttention)
        case .jobSet where inPhase >= Self.ackLimit.stuck:
            job = nil
            return [.cancelJob] + attention(.noAnswer, issue: .setupNeedsAttention)
        case .running where stopping && activeTime - stopSince >= Self.stopGrace:
            job = nil
            for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
            if openSteps.isEmpty { return [saveEffect] + finish() }
            enter(.stopped)
            return [saveEffect, .setIssue(.setupStopped, detail: nil), .keepAwake(false)]
        default:
            return []
        }
    }

    var stall: Stall? {
        switch phase {
        case .startingLinux:
            if inPhase >= (bootstrapTries > 0 ? Self.bootstrapStuck : Self.startingLimit.stuck) { return .linuxNoAnswer }
            if bootstrapTries > 0 { return .linuxInstallingTools }
            if inPhase >= Self.startingLimit.slow ?? .infinity { return .linuxSlow }
        case .preparingTools:
            if inPhase >= Self.toolsLimit.slow ?? .infinity { return .toolsSlow }
        default:
            break
        }
        return nil
    }

    // MARK: Person's choices

    /// Stop Setup. Before the agent took the job nobody posts done: the stop is at once.
    mutating func requestStop(now: TimeInterval) -> [Effect] {
        advance(now)
        switch phase {
        case .startingLinux, .preparingTools:
            enter(.stopped)
            return [saveEffect, .setIssue(.setupStopped, detail: nil), .keepAwake(false)]
        case .jobSet:
            job = nil
            for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
            enter(.stopped)
            return [.cancelJob, saveEffect, .setIssue(.setupStopped, detail: nil), .keepAwake(false)]
        case .running:
            guard !stopping else { return [] }
            stopping = true
            stopSince = activeTime
            return [.cancelJob]
        default:
            return []
        }
    }

    /// Try Again, from the sheet or the list. Steps not done run again.
    mutating func retry(now: TimeInterval) -> [Effect] {
        advance(now)
        switch phase {
        case .attention(.stepFailed), .attention(.jobNotSent), .attention(.passwordMissing), .attention(.passwordNotRead), .stopped:
            networkRetryQueued = false
            if accountOpen, secretState != .found { return [] } // Unlock or Change Account Details comes first
            return [.keepAwake(true), .setIssue(nil, detail: nil)] + rerun(silent: false)
        case .attention(.toolsNotReady), .attention(.noAnswer):
            enter(.preparingTools)
            return [.keepAwake(true), .setIssue(nil, detail: nil), .nudgeAgent]
        default:
            return []
        }
    }

    /// Change Account Details: a new name, the account step open again. The adapter rewrites the Keychain item.
    /// Refused while a job runs: the guest would make the account under the old name.
    mutating func changeAccount(userName: String) -> [Effect] {
        guard !isActive, !isFinished, phase != .closed else { return [] }
        plan.changeAccount(userName: userName)
        secretState = .found
        return [saveEffect]
    }

    /// Skip These Steps: the unfinished steps are forgotten with the saved password.
    mutating func skipAll(now: TimeInterval) -> [Effect] {
        advance(now)
        plan.skipOpenSteps()
        job = nil
        let out: [Effect] = [saveEffect, .deleteSecret, .dismissAccountPrompt]
        // A desktop that is in already still needs its restart.
        if rebootNeeded { return out + finish() }
        enter(.closed)
        return out + [.setIssue(nil, detail: nil), .keepAwake(false)]
    }

    /// The engine stopped or Force Stop came: nothing runs; the next Start builds a new job.
    mutating func machineStopped(now: TimeInterval) -> [Effect] {
        advance(now)
        guard phase != .closed, !isFinished else { return [] }
        for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
        job = nil
        var out: [Effect] = [saveEffect, .keepAwake(false)]
        if case .attention = phase {} else { out.append(.setIssue(.setupStopped, detail: nil)) }
        if case .attention = phase {} else { enter(.stopped) }
        return out
    }

    var isFinished: Bool { if case .finished = phase { return true } else { return false } }
    var isActive: Bool {
        switch phase {
        case .startingLinux, .preparingTools, .jobSet, .running: return true
        default: return false
        }
    }

    // MARK: What the screens show

    private var jobIDs: [String] { job?.spec.steps.map(\.id) ?? [] }

    /// Every row that exists for this machine, in order. The counter counts them all.
    var rows: [Row] {
        var rows: [Row] = []
        var start = Row(id: "start", title: FirstStartText.startingLinux, state: reachedTools ? .done : (phase == .startingLinux ? .running : .pending))
        if phase == .startingLinux {
            if stall == .linuxSlow { start.line = FirstStartText.linuxSlow }
            if stall == .linuxInstallingTools { start.line = FirstStartText.linuxInstallingTools }
            if stall == .linuxNoAnswer { start.line = FirstStartText.linuxNoAnswer }
        }
        if start.state == .done { start.seconds = took["start"].map { Int($0) } }
        if start.state == .running { start.seconds = began["start"].map { Int(activeTime - $0) } }
        rows.append(start)
        var prepare = Row(id: "prepare", title: FirstStartText.preparingTools, state: reachedJob ? .done : (phase == .preparingTools ? .running : .pending))
        if phase == .preparingTools, stall == .toolsSlow { prepare.line = FirstStartText.toolsSlow }
        if phase == .attention(.toolsNotReady) {
            prepare.state = .attention
            prepare.reason = FirstStartText.toolsNotReady
        }
        if prepare.state == .done { prepare.seconds = took["prepare"].map { Int($0) } }
        if prepare.state == .running { prepare.seconds = began["prepare"].map { Int(activeTime - $0) } }
        rows.append(prepare)
        if let tools = toolsRow { rows.append(tools) }
        for s in plan.steps { rows.append(stepRow(s)) }
        if let restart = Self.restartRow(plan, needed: rebootNeeded) { rows.append(restart) }
        func firstOpen() -> Int? { rows.firstIndex { !["start", "prepare", FirstStartText.toolsStepID, FirstStartText.restartStepID].contains($0.id) && $0.state == .pending } }
        switch phase {
        case .attention(.noAnswer):
            if let i = firstOpen() { rows[i].state = .failed; rows[i].reason = FirstStartText.noAnswerAfterJob }
        case .attention(.jobNotSent):
            if let i = firstOpen() { rows[i].state = .failed; rows[i].reason = FirstStartText.jobNotSent }
        case .attention(.passwordMissing), .attention(.passwordNotRead):
            if let i = rows.firstIndex(where: { $0.id == FirstStartPlan.accountStep && $0.state != .done }) {
                rows[i].state = .failed
                rows[i].reason = phase == .attention(.passwordMissing) ? FirstStartText.passwordGone : FirstStartText.unlockLine
            }
        default: break
        }
        if case .attention = phase {
            for i in rows.indices where rows[i].state == .pending && rows[i].line == nil {
                if let needs = skippedNeeds[rows[i].id], let title = rows.first(where: { $0.id == needs })?.title { rows[i].line = FirstStartText.needs(title) }
            }
        }
        return rows
    }

    /// The step the page shows first (running, else failed, else the next one), and the others in order.
    static func split(_ rows: [Row]) -> (active: Row?, rest: [Row]) {
        let i = rows.firstIndex { $0.state == .running } ?? rows.firstIndex { $0.state == .failed || $0.state == .attention }
            ?? rows.firstIndex { $0.state == .pending }
        guard let i else { return (nil, rows) }
        var rest = rows
        let active = rest.remove(at: i)
        return (active, rest)
    }

    /// The last row of a plan whose desktop Linux still has to restart into.
    static func restartRow(_ plan: FirstStartPlan, needed: Bool) -> Row? {
        guard plan.desktop != .none, needed || plan.steps.contains(where: { $0.id == FirstStartPlan.desktopStep && $0.status != .done && $0.status != .skipped }) else { return nil }
        return Row(id: FirstStartText.restartStepID, title: FirstStartText.restartStep(plan.desktop), state: .pending)
    }

    private var toolsRow: Row? {
        guard toolsNeeded || toolsStatus != nil else { return nil }
        var row = Row(id: FirstStartText.toolsStepID, title: FirstStartText.updatingTools, state: toolsStatus ?? .pending)
        if let k = jobIDs.firstIndex(of: FirstStartText.toolsStepID), let j = job {
            row.state = j.status[k] == .pending ? (toolsStatus ?? .pending) : j.status[k]
            if row.state == .running { fill(&row, j, k) }
        }
        if row.state == .done { row.seconds = took[row.id].map { Int($0) } }
        if row.state == .failed { row.reason = FirstStartText.reason(code: toolsCode).replacingOccurrences(of: "{device}", with: device) }
        return row
    }

    private func stepRow(_ s: FirstStartPlan.Step) -> Row {
        var row = Row(id: s.id, title: FirstStartText.stepTitle(s.id, desktop: plan.desktop), state: .pending)
        switch s.status {
        case .done, .skipped:
            row.state = .done
            row.seconds = took[s.id].map { Int($0) }
        case .failed:
            row.state = .failed
            row.reason = FirstStartText.reason(code: s.code).replacingOccurrences(of: "{device}", with: device)
        case .running, .pending:
            if let j = job, let k = jobIDs.firstIndex(of: s.id), j.status[k] == .running {
                row.state = .running
                fill(&row, j, k)
            }
        }
        return row
    }

    private func fill(_ row: inout Row, _ j: Job, _ k: Int) {
        row.line = runningLine(j, k, id: row.id)
        row.seconds = j.since[k].map { Int(activeTime - $0) }
        row.percent = j.pct[k]
    }

    private func runningLine(_ j: Job, _ k: Int, id: String) -> String? {
        if activeTime - lastEvent >= Self.slowStep { return FirstStartText.stepSlow }
        if j.message[k].lowercased().hasPrefix("waiting for the internet") {
            return FirstStartText.waitingForInternet(seconds: Int(min(activeTime - (j.since[k] ?? activeTime), Self.networkWaitMax)))
        }
        if let p = j.pct[k] { return FirstStartText.installing(percent: p) }
        if id == FirstStartPlan.accountStep, imageIsDesktop, plan.desktop == .none { return FirstStartText.desktopRestartsOnce }
        return nil
    }

    /// "Step 2 of 4": the first row not done, out of every row.
    var counter: String {
        let all = rows
        let n = all.firstIndex { $0.state != .done }.map { $0 + 1 } ?? all.count
        return FirstStartText.counter(n, of: all.count)
    }

    var subtitle: String { FirstStartText.subtitle(counter, plan.desktop) }

    var title: String { FirstStartText.title(machineName) }

    // MARK: Finish and sheet

    struct Finishing: Equatable {
        var title: String
        var body: String?
        var primary: String?
        var secondary: String?
    }

    var finishing: Finishing? {
        guard case .finished(let how) = phase else { return nil }
        switch how {
        case .ready: return Finishing(title: FirstStartText.ready(machineName))
        case .restart:
            return Finishing(title: FirstStartText.restartTitle(machineName, desktop: plan.desktop), body: FirstStartText.restartBody,
                             primary: FirstStartText.restartNow, secondary: FirstStartText.later)
        }
    }

    var panel: PanelKind? {
        switch phase {
        case .attention: return .failure
        case .finished(.restart): return .restart
        case .stopped, .closed: return nil
        default: return .checklist
        }
    }

    var sheet: SetupSheet? {
        guard case .attention(let a) = phase else { return nil }
        let all = rows
        return SetupSheet(plan: plan, attention: a, rows: all, reason: all.first { $0.reason != nil }?.reason, machineName: machineName, device: device)
    }

}

/// The content of "Setup Is Not Finished". It builds from a saved plan alone, so the list can open it with no session.
struct SetupSheet: Equatable {
    enum Primary: Equatable { case tryAgain, unlock, changeAccount }

    var title = FirstStartText.sheetTitle
    var rows: [FirstStartRunner.Row]
    /// The last problem, when no row carries it.
    var reason: String?
    var explanation: String
    var extra: String?
    /// The warning of an account that has no password yet.
    var accountOpenNote: String?
    var primary: Primary
    var canChangeAccount: Bool
    var machineName: String

    var canTryAgain: Bool { primary == .tryAgain }
    /// What failed, and what works all the same.
    var headline: String
    var summary: String
    /// The action that gives up the unfinished steps, and its alert.
    var skip: Skip

    struct Skip: Equatable {
        var button: String
        var title: String
        var message: String
        var confirm: String
    }

    init(plan: FirstStartPlan, attention: FirstStartRunner.Attention?, rows: [FirstStartRunner.Row], reason: String? = nil, machineName: String, device: String = "iPhone") {
        self.rows = rows
        self.machineName = machineName
        let account = plan.steps.first { $0.id == FirstStartPlan.accountStep }
        let accountDone = account.map { $0.status == .done || $0.status == .skipped } ?? true
        explanation = accountDone ? FirstStartText.accountDoneLine : FirstStartText.accountOpenLine(device: device)
        accountOpenNote = accountDone ? nil : explanation
        let repeated = plan.steps.contains { $0.status == .failed && $0.attempts >= 2 }
        extra = repeated ? FirstStartText.goodConnection : nil
        self.reason = rows.contains { $0.reason == reason } ? nil : reason
        canChangeAccount = account?.status == .failed || attention == .passwordMissing || attention == .passwordNotRead
        switch attention {
        case .passwordMissing?: primary = .changeAccount
        case .passwordNotRead?: primary = .unlock
        default: primary = .tryAgain
        }
        let open = plan.steps.filter { $0.status != .done && $0.status != .skipped }.map(\.id)
        let failed = plan.steps.contains { $0.status == .failed }
        let desktopOnly = open == [FirstStartPlan.desktopStep]
        let name = FirstStartText.desktopShort(plan.desktop)
        if desktopOnly, failed {
            headline = FirstStartText.notInstalled(name)
            summary = FirstStartText.onlyDesktopMissing
        } else if accountDone, open == [FirstStartPlan.sshStep], failed {
            headline = FirstStartText.sshNotSet
            summary = FirstStartText.onlySSHMissing
        } else if attention == .stepFailed, reason == nil, !rows.contains(where: { $0.reason != nil }),
                  plan.steps.allSatisfy({ $0.status == .pending && $0.attempts == 0 }) {
            headline = FirstStartText.notStarted
            summary = FirstStartText.startsAtFirstStart
        } else {
            let problem = failed || reason != nil || rows.contains { $0.reason != nil } || attention.map { $0 != .stepFailed } == true
            headline = problem ? FirstStartText.notFinished : FirstStartText.stopped
            switch attention {
            case .noAnswer?: summary = FirstStartText.startedNoAnswer
            case .toolsNotReady?, .jobNotSent?: summary = FirstStartText.linuxStarted
            default: summary = accountDone ? FirstStartText.accountWorks : FirstStartText.linuxWorks
            }
        }
        if desktopOnly {
            skip = Skip(button: FirstStartText.terminalOnly, title: FirstStartText.terminalOnlyTitle,
                        message: FirstStartText.terminalOnlyMessage, confirm: FirstStartText.terminalOnly)
        } else {
            skip = Skip(button: FirstStartText.skipSteps, title: FirstStartText.skipTitle,
                        message: accountDone ? FirstStartText.skipDoneMessage : FirstStartText.skipMessage, confirm: FirstStartText.skipConfirm)
        }
    }

    /// The sheet for a saved plan with no session. nil only when there is no open plan.
    /// `reason` is the detail of the saved issue; `passwordMissing` says the Keychain item is gone.
    static func saved(plan: FirstStartPlan?, machineName: String, passwordMissing: Bool, reason: String? = nil, device: String = "iPhone") -> SetupSheet? {
        guard let plan, plan.isOpen else { return nil }
        var rows: [FirstStartRunner.Row] = [
            .init(id: "start", title: FirstStartText.startingLinux, state: .done),
            .init(id: "prepare", title: FirstStartText.preparingTools, state: .done),
        ]
        for s in plan.steps {
            var row = FirstStartRunner.Row(id: s.id, title: FirstStartText.stepTitle(s.id, desktop: plan.desktop), state: .pending)
            switch s.status {
            case .done, .skipped: row.state = .done
            case .failed:
                row.state = .failed
                row.reason = FirstStartText.reason(code: s.code).replacingOccurrences(of: "{device}", with: device)
            default: break
            }
            if passwordMissing, s.id == FirstStartPlan.accountStep, row.state != .done {
                row.state = .failed
                row.reason = FirstStartText.passwordGone
            }
            rows.append(row)
        }
        if let restart = FirstStartRunner.restartRow(plan, needed: false) { rows.append(restart) }
        return SetupSheet(plan: plan, attention: passwordMissing ? .passwordMissing : .stepFailed, rows: rows, reason: reason, machineName: machineName, device: device)
    }
}

extension FirstStartPlan {
    /// Change Account Details: a new name, and the account step is open again.
    mutating func changeAccount(userName: String) {
        self.userName = userName
        guard let i = steps.firstIndex(where: { $0.id == Self.accountStep }) else { return }
        steps[i].status = .pending
        steps[i].code = nil
    }

    /// Skip These Steps: each step that is not done is forgotten.
    mutating func skipOpenSteps() {
        for i in steps.indices where steps[i].status != .done && steps[i].status != .skipped { steps[i].status = .skipped }
    }
}
