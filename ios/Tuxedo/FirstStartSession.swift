// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Combine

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
    /// Types the install command of the media on the guest's console (a guest with old tools sends no report).
    func typeBootstrap()
    func sendJob(_ job: AdditionsJob) -> Bool
    func cancelJob()
}

/// The Keychain item of the first-boot password, behind a seam for tests. `context` is an opaque authentication context.
protocol FirstStartSecrets {
    func read(_ machine: UUID, reason: String, context: AnyObject?, silent: Bool) -> String?
    func exists(_ machine: UUID) -> Bool
    func delete(_ machine: UUID)
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws
}

/// What the session writes to: the machine record, the saved issue, the screen. The live ones are in FirstStartLive.
struct FirstStartHooks {
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var saveLedger: @MainActor (UUID, FirstStartPlan?) -> Void = { _, _ in }
    var setIssue: @MainActor (UUID, MachineIssue.Reason?, String?) -> Void = { _, _, _ in }
    var dismissPrompt: @MainActor (UUID) -> Void = { _ in }
    var keepAwake: @MainActor (Bool) -> Void = { _ in }
    /// The context of a Face ID check that is still good, or nil. Asked at every read, never kept.
    var context: () -> AnyObject? = { nil }
    var log: (String) -> Void = { _ in }
}

/// Runs first-start setup for the running machine: carries out what FirstStartRunner asks for. The owner of the
/// session holds one. A machine with no open plan never reaches it (`begin` says false).
@MainActor
final class FirstStartSession: ObservableObject {
    @Published private(set) var runner: FirstStartRunner?
    /// The person closed this kind of panel; the session screen offers to open it again.
    @Published private(set) var hidden: FirstStartRunner.PanelKind?
    @Published private(set) var changingAccount = false
    @Published private(set) var restartRefused = false

    private let secrets: FirstStartSecrets
    private let hooks: FirstStartHooks
    private let device: String
    private let autoTick: Bool
    private var guest: FirstStartGuest?
    private var machine: UUID?
    /// A read or a send that finishes after another start must not touch this session.
    private var generation = 0
    /// In memory from the read until the job is set; never saved, never logged.
    private var password: String?
    private var started = false
    /// The password read has ended (or none is needed): the job may be built.
    private var secretKnown = false
    private var backlog: [AdditionsEvent] = []
    private var tickTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var pending: [Task<Void, Never>] = []
    var awake: @MainActor (Bool) -> Void

    init(secrets: FirstStartSecrets, hooks: FirstStartHooks = FirstStartHooks(), device: String = "iPhone", autoTick: Bool = true) {
        self.secrets = secrets
        self.hooks = hooks
        self.device = device
        self.autoTick = autoTick
        awake = hooks.keepAwake
    }

    // MARK: What the screens read

    var isActive: Bool { runner?.isActive == true }
    var keepsAwake: Bool { isActive }
    var holdsPassword: Bool { password != nil }
    var panel: FirstStartRunner.PanelKind? { runner?.panel }
    /// The sheet is up: there is a panel and the person has not closed it.
    var panelShown: Bool { panel != nil && panel != hidden }
    var canReopen: Bool { panel != nil && panel == hidden }

    // MARK: Session

    /// A Start of a machine. False: no open plan, nothing starts. A saved "restart needed" ends here: the machine started again.
    @discardableResult
    func begin(machine record: VirtualMachine, guest: FirstStartGuest) -> Bool {
        teardown()
        guard let fresh = FirstStartRunner(plan: record.firstStart, machineName: record.name, device: device) else {
            if record.issue?.reason == .restartForSetup { hooks.setIssue(record.id, nil, nil) }
            return false
        }
        generation += 1
        let mine = generation
        machine = record.id
        self.guest = guest
        runner = fresh
        guest.eventSink = { [weak self] events in self?.receive(events) }
        let needsSecret = fresh.needsSecret
        secretKnown = !needsSecret
        hooks.log("begin: \(fresh.rows.count) rows, password \(needsSecret ? "needed" : "not needed")")
        // The runner starts at once: a password prompt that waits must not stop the phases and their limits.
        run { $0.start(now: self.hooks.now()) }
        started = true
        if needsSecret {
            track { [self] in
                let read = await readSecret(silent: false)
                guard live(mine) else { return }
                var state = FirstStartRunner.SecretState.notRead
                switch read {
                case .found(let word): state = .found; password = word
                case .absent: state = .absent
                case .notRead: state = .notRead
                }
                hooks.log("password read: \(state)")
                run { $0.secret(state); return [] }
                secretKnown = true
                tryAgentReady()
            }
        }
        if autoTick {
            tickTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    self?.tick()
                }
            }
        }
        return true
    }

    /// The engine stopped or the session ended: nothing runs any more.
    func end() {
        guard runner != nil else { return }
        run { $0.machineStopped(now: self.hooks.now()) }
        teardown()
    }

    private func live(_ token: Int) -> Bool { token == generation && machine != nil }

    private func track(_ body: @escaping @MainActor () async -> Void) {
        let task = Task { await body() }
        pending.append(task)
    }

    /// Waits for the reads and sends in flight (tests).
    func settle() async {
        while let task = pending.first {
            pending.removeFirst()
            await task.value
        }
    }

    private func teardown() {
        generation += 1
        tickTask?.cancel()
        tickTask = nil
        finishTask?.cancel()
        finishTask = nil
        guest?.eventSink = nil
        guest = nil
        password = nil
        runner = nil
        hidden = nil
        machine = nil
        started = false
        secretKnown = false
        backlog = []
        changingAccount = false
        restartRefused = false
    }

    func setBackground(_ away: Bool) {
        run { $0.setBackground(away, now: self.hooks.now()); return [] }
    }

    // MARK: Feed

    private func receive(_ events: [AdditionsEvent]) {
        guard started else { backlog += events; return }
        let ready = guest?.agentReady ?? false
        run { $0.feed(events, agentReady: ready, now: self.hooks.now()) }
        tryAgentReady()
    }

    func tick() {
        run { $0.tick(now: self.hooks.now()) }
        tryAgentReady()
    }

    private func tryAgentReady() {
        guard started, secretKnown, runner?.phase == .preparingTools, guest?.agentReady == true, let report = guest?.guestReport else { return }
        let versions = guest?.guestVersions
        run { $0.agentReady(report: report, versions: versions, now: self.hooks.now()) }
    }

    private func run(_ body: (inout FirstStartRunner) -> [FirstStartRunner.Effect]) {
        guard var r = runner else { return }
        r.setSheetOpen((r.panel == .failure && hidden != .failure) || changingAccount)
        let before = r.phase
        let effects = body(&r)
        let phase = r.phase
        if phase != before { hooks.log("phase \(before) -> \(phase)") }
        runner = r
        if hidden != r.panel { hidden = nil } // a new kind of panel shows by itself
        apply(effects)
        switch phase {
        case .startingLinux, .preparingTools, .jobSet, .running: break
        default: password = nil // no job will be sent from here
        }
        switch phase {
        case .stopped, .closed: teardown()
        case .finished(.ready): scheduleFinish()
        default: break
        }
    }

    private func scheduleFinish() {
        guard finishTask == nil else { return }
        finishTask = Task { [weak self] in // the line stays for a moment
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.teardown()
        }
    }

    // MARK: Effects

    private func apply(_ effects: [FirstStartRunner.Effect]) {
        guard let id = machine else { return }
        for effect in effects {
            switch effect {
            case .save(let plan): hooks.saveLedger(id, plan)
            case .deleteSecret:
                password = nil
                secrets.delete(id)
            case .insertMedia:
                if guest?.insertMedia() != true {
                    run { $0.event(.badMedia(n: 0, why: AdditionsText.notInThisApp), agentReady: false, now: self.hooks.now()) }
                }
            case .sendJob(let spec, let silent): send(spec, silent: silent)
            case .cancelJob: guest?.cancelJob()
            case .nudgeAgent: guest?.askAgain()
            case .setIssue(let reason, let detail): hooks.setIssue(id, reason, detail)
            case .keepAwake(let on): awake(on)
            case .dismissAccountPrompt: hooks.dismissPrompt(id)
            case .typeBootstrap:
                let media = guest?.insertMedia() == true // the command installs from the media
                hooks.log("no report yet: \(media ? "typing the install command" : "no media to install from")")
                if media { guest?.typeBootstrap() }
            }
        }
    }

    private enum SecretRead { case found(String), absent, notRead }

    private func readSecret(silent: Bool) async -> SecretRead {
        guard let id = machine else { return .notRead }
        let secrets = secrets, context = hooks.context()
        let reason = FirstStartText.unlockReason(runner?.machineName ?? "")
        let word = await Task.detached { secrets.read(id, reason: reason, context: context, silent: silent) }.value
        if let word { return .found(word) }
        return secrets.exists(id) ? .notRead : .absent
    }

    private func send(_ spec: FirstStartRunner.JobSpec, silent: Bool) {
        let mine = generation
        track { [self] in
            guard let id = machine else { return }
            var word: String?
            if spec.needsSecret {
                word = password
                if word == nil {
                    switch await readSecret(silent: silent) {
                    case .found(let value): word = value
                    case .absent:
                        guard live(mine) else { return }
                        run { $0.jobNotSent(.passwordAbsent, now: self.hooks.now()) }
                        return
                    case .notRead:
                        guard live(mine) else { return }
                        run { $0.jobNotSent(.passwordNotRead, now: self.hooks.now()) }
                        return
                    }
                }
                guard live(mine), machine == id else { return }
            }
            let sent = guest?.sendJob(spec.job(password: word)) ?? false
            word = nil
            password = nil // the engine has it now
            if !sent { run { $0.jobNotSent(.engine, now: self.hooks.now()) } }
        }
    }

    // MARK: The person's choices

    func stopSetup() { run { $0.requestStop(now: self.hooks.now()) } }

    func tryAgain() {
        if case .attention(.passwordNotRead)? = runner?.phase {
            unlock()
            return
        }
        run { $0.retry(now: self.hooks.now()) }
        tryAgentReady()
    }

    /// Unlock: the saved password is read again with a prompt, then the steps run.
    func unlock() {
        let mine = generation
        track { [self] in
            switch await readSecret(silent: false) {
            case .found(let word):
                guard live(mine) else { return }
                run { $0.secret(.found); return [] }
                password = word // after the run above: a state with no job to send wipes it
                run { $0.retry(now: self.hooks.now()) }
            case .absent:
                guard live(mine) else { return }
                run { $0.jobNotSent(.passwordAbsent, now: self.hooks.now()) }
            case .notRead:
                break
            }
        }
    }

    func skipSteps() { run { $0.skipAll(now: self.hooks.now()) } }

    func hidePanel() { hidden = panel }

    func showPanel() { hidden = nil }

    func setChangingAccount(_ on: Bool) {
        changingAccount = on
        run { _ in [] }
    }

    /// Face ID has passed for the sheet. Rewrites the Keychain item and the plan, then runs the steps. False: refused.
    func saveAccount(userName: String, password word: String) -> Bool {
        guard let id = machine, let r = runner, !r.isActive, r.panel == .failure else { return false }
        do { try secrets.write(word, machine: id, protectedByFaceID: r.plan.protectedByFaceID) } catch { return false }
        password = word
        run { $0.changeAccount(userName: userName) }
        changingAccount = false
        run { $0.retry(now: self.hooks.now()) }
        tryAgentReady()
        return true
    }

    /// Restart Now: `perform` asks the machine to restart and says if it took the request. Only then the saved reminder goes.
    @discardableResult
    func restartNow(perform: () -> Bool) -> Bool {
        guard case .finished(.restart)? = runner?.phase, let id = machine else { return false }
        guard perform() else {
            restartRefused = true
            return false
        }
        hooks.setIssue(id, nil, nil)
        teardown()
        return true
    }

    /// Later: the row keeps "Restart needed".
    func later() { teardown() }
}
