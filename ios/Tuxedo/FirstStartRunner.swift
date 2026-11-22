// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// First-start setup as a pure state machine (design 3.9): the ledger rules, the phases with their limits, the job
/// and the texts. No engine, no Keychain, no UIKit. The adapter (FirstStartSession) feeds it events and carries out
/// the effects it returns. It never sees the password: a job spec holds the account name only.
struct FirstStartRunner {
    // MARK: Phases and their limits (3.9a)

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
        case stepFailed, passwordMissing, toolsNotReady, noAnswer, jobNotSent
    }

    enum Finish: Equatable {
        case ready
        case restart
    }

    /// Where a wait is still open but long: the cover says so.
    enum Stall: Equatable {
        case linuxSlow, linuxNoAnswer, toolsSlow
    }

    struct Limit: Equatable {
        var slow: TimeInterval?
        var stuck: TimeInterval
    }

    static let startingLimit = Limit(slow: 60, stuck: 150)
    static let toolsLimit = Limit(slow: 60, stuck: 120)
    static let ackLimit = Limit(slow: nil, stuck: 90)
    /// No event for this long on a running step.
    static let slowStep: TimeInterval = 600
    static let networkWaitMax: TimeInterval = 180
    /// A stop that the guest does not answer ends here.
    static let stopGrace: TimeInterval = 30
    static let detailLines = 20

    // MARK: Effects

    enum Effect: Equatable, CustomStringConvertible {
        case save(FirstStartPlan)
        case deleteSecret
        case insertMedia
        case sendJob(JobSpec, silent: Bool)
        case cancelJob
        case nudgeAgent
        case setIssue(MachineIssue.Reason?)
        case keepAwake(Bool)
        /// Skip These Steps: the old account prompt must not come back for this machine.
        case dismissAccountPrompt

        var description: String {
            switch self {
            case .save: return "save"
            case .deleteSecret: return "deleteSecret"
            case .insertMedia: return "insertMedia"
            case .sendJob(let spec, let silent): return "sendJob(\(spec.steps.count) steps, silent \(silent))"
            case .cancelJob: return "cancelJob"
            case .nudgeAgent: return "nudgeAgent"
            case .setIssue(let r): return "setIssue(\(r?.rawValue ?? "none"))"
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
            case desktop(String)

            var id: String {
                switch self {
                case .tools: return FirstStartText.toolsStepID
                case .account: return FirstStartPlan.accountStep
                case .hostName: return FirstStartPlan.hostNameStep
                case .desktop: return FirstStartPlan.desktopStep
                }
            }
        }

        var id: String
        var steps: [Step]

        var needsSecret: Bool { steps.contains { if case .account = $0 { return true } else { return false } } }

        /// Sign In Automatically and the sudo group are always on (decision C3).
        func job(password: String?) -> AdditionsJob {
            AdditionsJob(id: id, steps: steps.map { step in
                switch step {
                case .tools: return .additionsInstall
                case .account(let name): return .userSetup(name: name, password: password, sudo: true, autologin: true, lockRoot: true)
                case .hostName(let name): return .hostnameSet(name: name)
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
    private var phaseSince: TimeInterval = 0
    private var lastTick: TimeInterval?
    private var background = false
    private var secretFound: Bool?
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
        secretFound = nil
        toolsStatus = nil
        toolsCode = nil
        reachedTools = false
        reachedJob = false
        enter(.startingLinux)
        var out: [Effect] = [saveEffect, .keepAwake(true), .setIssue(nil)]
        if accountDone { out.append(.deleteSecret) }
        return out
    }

    /// The adapter read the Keychain item (once, after the Start gate). Not asked when the account step is done.
    mutating func secret(found: Bool) { secretFound = found }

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
        case let .step(id, i, status, message, code, pct):
            return step(job: id, index: i, status: status, message: message, code: code, pct: pct)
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
            if accountOpen, r.caps.account?.configured == true, r.caps.account?.name == plan.userName, mark(FirstStartPlan.accountStep, .done) {
                out += [saveEffect, .deleteSecret]
            }
            if let i = index(FirstStartPlan.hostNameStep), isOpen(plan.steps[i]), !plan.hostName.isEmpty, r.caps.hostname == plan.hostName {
                _ = mark(FirstStartPlan.hostNameStep, .done)
                out.append(saveEffect)
            }
        }
        switch phase {
        case .startingLinux:
            if openSteps.isEmpty { return out + finish(reboot: false) }
            out.append(.insertMedia)
            reachedTools = true
            enter(.preparingTools)
        case .attention(.stepFailed) where r.caps.network && wasDown && networkRetryLeft > 0 && canRetryAutomatically:
            networkRetryLeft -= 1
            out += rerun(silent: true)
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

    /// The report of the agent that runs now decides if the tools step is in the job.
    mutating func toolsDecision(_ needed: Bool) { toolsNeeded = needed }

    private mutating func buildJob(silent: Bool) -> [Effect] {
        var steps: [JobSpec.Step] = []
        if toolsNeeded, toolsStatus != .done { steps.append(.tools) }
        for s in plan.steps where isOpen(s) {
            switch s.id {
            case FirstStartPlan.accountStep: steps.append(.account(name: plan.userName))
            case FirstStartPlan.hostNameStep: steps.append(.hostName(plan.hostName))
            case FirstStartPlan.desktopStep: steps.append(.desktop(plan.desktop.rawValue))
            default: break
            }
        }
        guard !steps.isEmpty else { return finish(reboot: false) }
        if steps.contains(where: { if case .account = $0 { return true } else { return false } }), secretFound == false {
            reachedJob = true // the tools were ready; only the password is missing
            enter(.attention(.passwordMissing))
            return [.setIssue(.setupNeedsPassword), .keepAwake(false)]
        }
        let spec = JobSpec(id: makeID(), steps: steps)
        job = Job(spec: spec, status: Array(repeating: .pending, count: steps.count), message: Array(repeating: "", count: steps.count),
                  pct: Array(repeating: nil, count: steps.count), since: Array(repeating: nil, count: steps.count),
                  counted: Array(repeating: false, count: steps.count))
        stopping = false
        reachedTools = true
        reachedJob = true
        enter(.jobSet)
        return [.sendJob(spec, silent: silent)]
    }

    /// The adapter could not hand the job to the engine, or could not read the password for it.
    mutating func jobNotSent(secretDenied: Bool, now: TimeInterval) -> [Effect] {
        advance(now)
        job = nil
        enter(.attention(secretDenied ? .passwordMissing : .jobNotSent))
        return [.setIssue(secretDenied ? .setupNeedsPassword : .setupNeedsAttention), .keepAwake(false)]
    }

    private mutating func step(job id: String, index i: Int, status: AdditionsStepStatus, message: String, code: String?, pct: Int?) -> [Effect] {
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
            if spec == .tools { toolsStatus = .done }
            if mark(spec.id, .done) { out.append(saveEffect) }
            if spec.id == FirstStartPlan.accountStep { out.append(.deleteSecret) }
            if spec.id == FirstStartPlan.desktopStep { rebootNeeded = true }
        case .failed:
            j.status[i] = .failed
            let why = stopping ? "cancelled" : code
            if spec == .tools { toolsStatus = .failed; toolsCode = why }
            if mark(spec.id, .failed, code: why) { out.append(saveEffect) }
        case .skipped:
            j.status[i] = .pending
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
            enter(.stopped)
            return [saveEffect, .setIssue(.setupStopped), .keepAwake(false)]
        }
        if openSteps.isEmpty { return out + finish(reboot: rebootNeeded) }
        if startRetryLeft > 0, canRetryAutomatically {
            startRetryLeft -= 1
            return out + rerun(silent: true)
        }
        enter(.attention(.stepFailed))
        return out + [.setIssue(.setupNeedsAttention), .keepAwake(false)]
    }

    private mutating func finish(reboot: Bool) -> [Effect] {
        enter(.finished(reboot || rebootNeeded ? .restart : .ready))
        return [.setIssue(reboot || rebootNeeded ? .restartForSetup : nil), .keepAwake(false), .deleteSecret]
    }

    private mutating func badMedia(_ why: String) -> [Effect] {
        guard phase == .preparingTools || phase == .jobSet else { return [] }
        if !why.isEmpty { addLog(why + "\n") }
        job = nil
        enter(.attention(.toolsNotReady))
        return [.setIssue(.setupNeedsAttention), .keepAwake(false)]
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
        switch phase {
        case .preparingTools where inPhase >= Self.toolsLimit.stuck:
            enter(.attention(.toolsNotReady))
            return [.setIssue(.setupNeedsAttention), .keepAwake(false)]
        case .jobSet where inPhase >= Self.ackLimit.stuck:
            job = nil
            enter(.attention(.noAnswer))
            return [.cancelJob, .setIssue(.setupNeedsAttention), .keepAwake(false)]
        case .running where stopping && activeTime - stopSince >= Self.stopGrace:
            job = nil
            for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
            enter(.stopped)
            return [saveEffect, .setIssue(.setupStopped), .keepAwake(false)]
        default:
            return []
        }
    }

    var stall: Stall? {
        switch phase {
        case .startingLinux:
            if inPhase >= Self.startingLimit.stuck { return .linuxNoAnswer }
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
            return [saveEffect, .setIssue(.setupStopped), .keepAwake(false)]
        case .jobSet:
            job = nil
            for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
            enter(.stopped)
            return [.cancelJob, saveEffect, .setIssue(.setupStopped), .keepAwake(false)]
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
        case .attention(.stepFailed), .attention(.jobNotSent), .attention(.passwordMissing), .stopped:
            return [.keepAwake(true), .setIssue(nil)] + rerun(silent: false)
        case .attention(.toolsNotReady), .attention(.noAnswer):
            enter(.preparingTools)
            return [.keepAwake(true), .setIssue(nil), .nudgeAgent]
        default:
            return []
        }
    }

    /// The adapter read the Keychain item again (a try after a missing one, or a new password).
    mutating func secretRestored() { secretFound = true }

    /// Change Account Details: a new name, the account step open again. The adapter rewrites the Keychain item.
    mutating func changeAccount(userName: String) -> [Effect] {
        plan.changeAccount(userName: userName)
        secretFound = true
        return [saveEffect]
    }

    /// Skip These Steps: the unfinished steps are forgotten with the saved password.
    mutating func skipAll(now: TimeInterval) -> [Effect] {
        advance(now)
        plan.skipOpenSteps()
        job = nil
        enter(.closed)
        return [saveEffect, .deleteSecret, .dismissAccountPrompt, .setIssue(nil), .keepAwake(false)]
    }

    /// The engine stopped or Force Stop came: nothing runs; the next Start builds a new job.
    mutating func machineStopped(now: TimeInterval) -> [Effect] {
        advance(now)
        guard phase != .closed, !isFinished else { return [] }
        for i in plan.steps.indices where plan.steps[i].status == .running { plan.steps[i].status = .pending }
        job = nil
        var out: [Effect] = [saveEffect, .keepAwake(false)]
        if case .attention = phase {} else { out.append(.setIssue(.setupStopped)) }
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
            if stall == .linuxNoAnswer { start.line = FirstStartText.linuxNoAnswer }
        }
        rows.append(start)
        var prepare = Row(id: "prepare", title: FirstStartText.preparingTools, state: reachedJob ? .done : (phase == .preparingTools ? .running : .pending))
        if phase == .preparingTools, stall == .toolsSlow { prepare.line = FirstStartText.toolsSlow }
        if phase == .attention(.toolsNotReady) {
            prepare.state = .attention
            prepare.reason = FirstStartText.toolsNotReady
        }
        rows.append(prepare)
        if let tools = toolsRow { rows.append(tools) }
        for s in plan.steps { rows.append(stepRow(s)) }
        func firstOpen() -> Int? { rows.firstIndex { $0.id != "start" && $0.id != "prepare" && $0.id != FirstStartText.toolsStepID && $0.state == .pending } }
        switch phase {
        case .attention(.noAnswer):
            if let i = firstOpen() { rows[i].state = .failed; rows[i].reason = FirstStartText.noAnswerAfterJob }
        case .attention(.jobNotSent):
            if let i = firstOpen() { rows[i].state = .failed; rows[i].reason = FirstStartText.jobNotSent }
        case .attention(.passwordMissing):
            if let i = rows.firstIndex(where: { $0.id == FirstStartPlan.accountStep && $0.state != .done }) {
                rows[i].state = .failed
                rows[i].reason = FirstStartText.passwordGone
            }
        default: break
        }
        return rows
    }

    private var toolsRow: Row? {
        guard toolsNeeded || toolsStatus != nil else { return nil }
        var row = Row(id: FirstStartText.toolsStepID, title: FirstStartText.updatingTools, state: toolsStatus ?? .pending)
        if let k = jobIDs.firstIndex(of: FirstStartText.toolsStepID), let j = job {
            row.state = j.status[k] == .pending ? (toolsStatus ?? .pending) : j.status[k]
            if row.state == .running { row.line = runningLine(j, k, id: row.id) }
        }
        if row.state == .failed { row.reason = FirstStartText.reason(code: toolsCode).replacingOccurrences(of: "{device}", with: device) }
        return row
    }

    private func stepRow(_ s: FirstStartPlan.Step) -> Row {
        var row = Row(id: s.id, title: FirstStartText.stepTitle(s.id, desktop: plan.desktop), state: .pending)
        switch s.status {
        case .done, .skipped:
            row.state = .done
        case .failed:
            row.state = .failed
            row.reason = FirstStartText.reason(code: s.code).replacingOccurrences(of: "{device}", with: device)
        case .running, .pending:
            if let j = job, let k = jobIDs.firstIndex(of: s.id), j.status[k] == .running {
                row.state = .running
                row.line = runningLine(j, k, id: s.id)
            }
        }
        return row
    }

    private func runningLine(_ j: Job, _ k: Int, id: String) -> String? {
        if activeTime - lastEvent >= Self.slowStep { return FirstStartText.stepSlow }
        if j.message[k].lowercased().hasPrefix("waiting for the internet") {
            return FirstStartText.waitingForInternet(seconds: Int(min(activeTime - (j.since[k] ?? activeTime), Self.networkWaitMax)))
        }
        if let p = j.pct[k] { return FirstStartText.installing(percent: p) }
        let minutes = Int((activeTime - (j.since[k] ?? activeTime)) / 60)
        if minutes >= 1 { return FirstStartText.runningFor(minutes: minutes) }
        if id == FirstStartPlan.accountStep, imageIsDesktop, plan.desktop == .none { return FirstStartText.desktopRestartsOnce }
        return nil
    }

    /// "Step 2 of 4": the first row not done, out of every row.
    var counter: String {
        let all = rows
        let n = all.firstIndex { $0.state != .done }.map { $0 + 1 } ?? all.count
        return FirstStartText.counter(n, of: all.count)
    }

    var timeLine: String? { FirstStartText.timeLine(plan.desktop) }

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

    var sheet: SetupSheet? {
        switch phase {
        case .attention: return SetupSheet(plan: plan, attention: attentionForSheet, rows: rows, machineName: machineName, device: device)
        default: return nil
        }
    }

    private var attentionForSheet: Attention? { if case .attention(let a) = phase { return a }; return nil }
}

/// The content of "Setup Is Not Finished" (3.9d). It builds from a saved plan alone, so the list can open it with no session.
struct SetupSheet: Equatable {
    var title = FirstStartText.sheetTitle
    var rows: [FirstStartRunner.Row]
    var explanation: String
    var extra: String?
    var canTryAgain: Bool
    var canChangeAccount: Bool
    var machineName: String

    init(plan: FirstStartPlan, attention: FirstStartRunner.Attention?, rows: [FirstStartRunner.Row], machineName: String, device: String = "iPhone") {
        self.rows = rows
        self.machineName = machineName
        let account = plan.steps.first { $0.id == FirstStartPlan.accountStep }
        let accountDone = account.map { $0.status == .done || $0.status == .skipped } ?? true
        explanation = accountDone ? FirstStartText.accountDoneLine : FirstStartText.accountOpenLine(device: device)
        let repeated = plan.steps.contains { $0.status == .failed && $0.attempts >= 2 }
        extra = repeated ? FirstStartText.goodConnection : nil
        let accountFailed = account?.status == .failed || attention == .passwordMissing
        canChangeAccount = accountFailed
        canTryAgain = attention != .passwordMissing
    }

    /// The sheet for a saved plan with no session. nil: the plan needs nothing from the person.
    static func saved(plan: FirstStartPlan?, machineName: String, passwordMissing: Bool, device: String = "iPhone") -> SetupSheet? {
        guard let plan, plan.isOpen else { return nil }
        let failed = plan.steps.contains { $0.status == .failed }
        guard failed || passwordMissing else { return nil }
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
        return SetupSheet(plan: plan, attention: passwordMissing ? .passwordMissing : .stepFailed, rows: rows, machineName: machineName, device: device)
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
