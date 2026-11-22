// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import LocalAuthentication

/// What first-start setup needs from the guest's Tuxedo Additions. TuxAdditions is the real one; the DEBUG hook and the
/// tests use a fake, so the adapter below runs with no engine.
@MainActor
protocol FirstStartGuest: AnyObject {
    var hasMedia: Bool { get }
    /// The agent of this insert has reported.
    var agentReady: Bool { get }
    var guestReport: AdditionsReport? { get }
    var guestVersions: AdditionsVersions? { get }
    var eventSink: (([AdditionsEvent]) -> Void)? { get set }
    func insertMedia() -> Bool
    func askAgain()
    func sendJob(_ job: AdditionsJob) -> Bool
    func cancelJob()
}

extension TuxAdditions: FirstStartGuest {
    var agentReady: Bool { state.agentReady }
    var guestReport: AdditionsReport? { state.report }
    var guestVersions: AdditionsVersions? { versions }
    func insertMedia() -> Bool { insert() }
    func sendJob(_ job: AdditionsJob) -> Bool { start(job: job, armTimer: false) } // the runner has its own 90 s limit
    func cancelJob() { cancel() }
}

/// The Keychain item of the first-boot password, behind a seam for tests.
protocol FirstStartSecrets {
    func read(_ machine: UUID, reason: String, context: LAContext?, silent: Bool) -> String?
    func exists(_ machine: UUID) -> Bool
    func delete(_ machine: UUID)
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws
}

struct KeychainSecrets: FirstStartSecrets {
    func read(_ machine: UUID, reason: String, context: LAContext?, silent: Bool) -> String? {
        FirstBootSecret.read(machine: machine, reason: reason, context: context, silent: silent)
    }
    func exists(_ machine: UUID) -> Bool { FirstBootSecret.exists(machine) }
    func delete(_ machine: UUID) { FirstBootSecret.delete(machine) }
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws {
        try FirstBootSecret.write(password, machine: machine, protectedByFaceID: protectedByFaceID)
    }
}

/// Runs first-start setup for the running machine: carries out what FirstStartRunner asks for. The owner of the
/// session holds one. A machine with no open plan never reaches it (`begin` says false).
@MainActor
final class FirstStartSession: ObservableObject {
    @Published private(set) var runner: FirstStartRunner?
    /// The sheet "Change Account Details" or "Setup Is Not Finished" over the checklist is on screen.
    @Published var changingAccount = false

    private let secrets: FirstStartSecrets
    private let now: () -> TimeInterval
    private let ledger: @MainActor (UUID, FirstStartPlan?) -> Void
    private let issues: @MainActor (UUID, MachineIssue.Reason?) -> Void
    private let dismissPrompt: @MainActor (UUID) -> Void
    private var guest: FirstStartGuest?
    private var machine: UUID?
    private var context: LAContext?
    /// In memory from the read until the job is set; never saved, never logged.
    private var password: String?
    private var started = false
    private var secretReady = false
    private var backlog: [AdditionsEvent] = []
    private var tickTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    /// The owner ends the screen-awake hold when setup is over.
    var awakeEnded: (() -> Void)?

    init(secrets: FirstStartSecrets = KeychainSecrets(), now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         ledger: @escaping @MainActor (UUID, FirstStartPlan?) -> Void = { Machines.shared.updateFirstStart(of: $0, $1) },
         issues: @escaping @MainActor (UUID, MachineIssue.Reason?) -> Void = FirstStartSession.setIssue,
         dismissPrompt: @escaping @MainActor (UUID) -> Void = { id in Machines.shared.updateAdditions(of: id) { $0.additionsPromptDismissed = true } }) {
        self.secrets = secrets
        self.now = now
        self.ledger = ledger
        self.issues = issues
        self.dismissPrompt = dismissPrompt
    }

    private static let setupReasons: Set<MachineIssue.Reason> = [.setupStopped, .setupNeedsAttention, .setupNeedsPassword, .restartForSetup]

    private static func setIssue(_ id: UUID, _ reason: MachineIssue.Reason?) {
        if let reason { Machines.shared.setIssue(reason, of: id); return }
        if let issue = Machines.shared.all.first(where: { $0.id == id })?.issue, setupReasons.contains(issue.reason) {
            Machines.shared.clearIssue(of: id)
        }
    }

    // MARK: What the screens read

    var isActive: Bool { runner?.isActive == true }
    var keepsAwake: Bool { isActive }
    /// The checklist sheet is up: while setup runs, and for the finish line.
    var showsChecklist: Bool {
        guard let runner else { return false }
        switch runner.phase {
        case .attention, .closed, .stopped: return false
        default: return true
        }
    }
    var showsFailure: Bool { if case .attention? = runner?.phase { return true } else { return false } }

    // MARK: Session

    /// A Start of a machine with an open plan. `context` is the Face ID check that just passed. False: no plan, nothing starts.
    @discardableResult
    func begin(machine record: VirtualMachine, guest: FirstStartGuest, context: LAContext?) -> Bool {
        teardown()
        guard let fresh = FirstStartRunner(plan: record.firstStart, machineName: record.name, device: Device.name) else { return false }
        machine = record.id
        self.guest = guest
        self.context = context
        runner = fresh
        guest.eventSink = { [weak self] events in self?.receive(events) }
        let needsSecret = fresh.needsSecret
        Task { [weak self] in
            guard let self else { return }
            if needsSecret { self.password = await self.readSecret(silent: false) }
            guard self.machine == record.id else { return }
            self.run { $0.start(now: self.now()) }
            if needsSecret { self.run { $0.secret(found: self.password != nil); return [] } }
            self.started = true
            self.secretReady = true
            let early = self.backlog
            self.backlog = []
            if !early.isEmpty { self.receive(early) }
            self.tryAgentReady()
        }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.tick()
            }
        }
        return true
    }

    /// The engine stopped or the session ended: nothing runs any more.
    func end() {
        guard runner != nil else { return }
        run { $0.machineStopped(now: self.now()) }
        teardown()
    }

    private func teardown() {
        tickTask?.cancel()
        tickTask = nil
        finishTask?.cancel()
        finishTask = nil
        guest?.eventSink = nil
        guest = nil
        password = nil
        context = nil
        runner = nil
        machine = nil
        started = false
        secretReady = false
        backlog = []
        changingAccount = false
    }

    func setBackground(_ away: Bool) {
        run { $0.setBackground(away, now: self.now()); return [] }
    }

    // MARK: Feed

    private func receive(_ events: [AdditionsEvent]) {
        guard started else { backlog += events; return }
        let ready = guest?.agentReady ?? false
        run { $0.feed(events, agentReady: ready, now: self.now()) }
        tryAgentReady()
    }

    private func tick() {
        run { $0.tick(now: self.now()) }
        tryAgentReady()
    }

    private func tryAgentReady() {
        guard started, secretReady, runner?.phase == .preparingTools, guest?.agentReady == true, let report = guest?.guestReport else { return }
        let versions = guest?.guestVersions
        run { $0.agentReady(report: report, versions: versions, now: self.now()) }
    }

    private func run(_ body: (inout FirstStartRunner) -> [FirstStartRunner.Effect]) {
        guard var r = runner else { return }
        let effects = body(&r)
        runner = r
        apply(effects)
        if case .finished(.ready) = r.phase, finishTask == nil {
            finishTask = Task { [weak self] in // the line stays for a moment
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled else { return }
                self?.finished()
            }
        }
    }

    private func finished() { teardown() }

    // MARK: Effects

    private func apply(_ effects: [FirstStartRunner.Effect]) {
        guard let id = machine else { return }
        for effect in effects {
            switch effect {
            case .save(let plan): ledger(id, plan)
            case .deleteSecret:
                password = nil
                secrets.delete(id)
            case .insertMedia:
                if guest?.insertMedia() != true {
                    run { $0.event(.badMedia(n: 0, why: AdditionsText.notInThisApp), agentReady: false, now: self.now()) }
                }
            case .sendJob(let spec, let silent): send(spec, silent: silent)
            case .cancelJob: guest?.cancelJob()
            case .nudgeAgent: guest?.askAgain()
            case .setIssue(let reason): issues(id, reason)
            case .keepAwake(let on):
                if on { UIApplication.shared.isIdleTimerDisabled = true } else { awakeEnded?() }
            case .dismissAccountPrompt: dismissPrompt(id)
            }
        }
    }

    private func readSecret(silent: Bool) async -> String? {
        guard let id = machine else { return nil }
        let secrets = secrets, context = context
        let reason = FirstStartText.unlockReason(runner?.machineName ?? "")
        return await Task.detached { secrets.read(id, reason: reason, context: context, silent: silent) }.value
    }

    private func send(_ spec: FirstStartRunner.JobSpec, silent: Bool) {
        Task { [weak self] in
            guard let self, let id = self.machine else { return }
            var word: String?
            if spec.needsSecret {
                word = self.password
                if word == nil { word = await self.readSecret(silent: silent) }
                guard self.machine == id else { return }
                if word == nil {
                    let gone = !self.secrets.exists(id)
                    self.run { $0.jobNotSent(secretDenied: gone, now: self.now()) }
                    return
                }
            }
            let sent = self.guest?.sendJob(spec.job(password: word)) ?? false
            word = nil
            self.password = nil // the engine has it now
            if !sent { self.run { $0.jobNotSent(secretDenied: false, now: self.now()) } }
        }
    }

    // MARK: The person's choices

    func stopSetup() { run { $0.requestStop(now: self.now()) } }

    func tryAgain() { run { $0.retry(now: self.now()) }; tryAgentReady() }

    func skipSteps() {
        run { $0.skipAll(now: self.now()) }
        teardown()
    }

    /// Face ID has passed for the sheet. Rewrites the Keychain item and the plan, then runs the steps.
    func saveAccount(userName: String, password word: String) -> Bool {
        guard let id = machine, let plan = runner?.plan else { return false }
        do { try secrets.write(word, machine: id, protectedByFaceID: plan.protectedByFaceID) } catch { return false }
        password = word
        run { $0.changeAccount(userName: userName) }
        tryAgain()
        return true
    }

    /// The finish sheet: Restart Now asks the guest to restart with a one-step job; nothing restarts by itself.
    func restartNow() {
        guard case .finished(.restart)? = runner?.phase, let id = machine else { return }
        let name = runner?.plan.hostName.isEmpty == false ? runner?.plan.hostName : guest?.guestReport?.caps.hostname
        if let name, !name.isEmpty {
            _ = guest?.sendJob(AdditionsJob(id: AdditionsJob.newID(), steps: [.hostnameSet(name: name)], rebootAfter: true))
            issues(id, nil)
        }
        teardown()
    }

    /// Later: the row keeps "Restart needed".
    func later() { teardown() }

    // MARK: With no session (the list)

    /// Skip These Steps from the list.
    static func skipSaved(_ id: UUID, secrets: FirstStartSecrets = KeychainSecrets()) {
        guard var plan = Machines.shared.all.first(where: { $0.id == id })?.firstStart else { return }
        plan.skipOpenSteps()
        Machines.shared.updateFirstStart(of: id, plan)
        secrets.delete(id)
        Machines.shared.updateAdditions(of: id) { $0.additionsPromptDismissed = true }
        setIssue(id, nil)
    }

    /// Change Account Details from the list: the plan and the Keychain item change, the next Start runs the steps.
    static func changeSaved(_ id: UUID, userName: String, password: String, secrets: FirstStartSecrets = KeychainSecrets()) -> Bool {
        guard var plan = Machines.shared.all.first(where: { $0.id == id })?.firstStart else { return false }
        do { try secrets.write(password, machine: id, protectedByFaceID: plan.protectedByFaceID) } catch { return false }
        plan.changeAccount(userName: userName)
        Machines.shared.updateFirstStart(of: id, plan)
        setIssue(id, nil)
        return true
    }
}

/// Face ID before a sheet that writes a password.
enum FirstStartAuth {
    static func unlock(_ machine: String) async -> Bool {
        if SessionGate.Check.for(environment: ProcessInfo.processInfo.environment) == .skippedForTest { return true }
        if case .passed = await SessionAuth.check(machine, reason: FirstStartText.unlockReason(machine)) { return true }
        return false
    }
}
