// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// A request to show the wizard: from the Details button, or from the account prompt.
struct AdditionsWizardRequest: Identifiable, Equatable {
    let id = UUID()
    /// nil: the choices.
    var step: AdditionsStep?
    /// The app opened it by itself: Not Now in place of Close, and it does not ask again for this machine.
    var intro = false
}

struct AdditionsStepTime: Equatable {
    var began: Date
    var ended: Date?

    func seconds(now: Date) -> Int { Int((ended ?? now).timeIntervalSince(began)) }
}

/// A running session's Tuxedo Additions: the media in the guest, the agent's events replayed into a state, the job,
/// and the account prompt. One for each session. The engine's calls are in host/additions.h.
@MainActor
final class TuxAdditions: ObservableObject {
    @Published private(set) var state = AdditionsState()
    /// The titles of the steps of the job the app set, for the progress list. The job itself, with its password, is not kept.
    @Published private(set) var plan: [String] = []
    @Published private(set) var lastError: String?
    /// The account prompt wants the wizard on screen (SessionView shows it).
    @Published private(set) var promptRequest: AdditionsWizardRequest?
    /// The update of the Tuxedo packages, and the machine it is for. It stays after its end until the person leaves it.
    @Published private(set) var update: AdditionsUpdate?
    private(set) var updateMachine: UUID?
    /// Linux runs older Tuxedo code than its disk has.
    @Published private(set) var restartNeeded = false
    /// When each step of the job began and ended.
    @Published private(set) var times: [Int: AdditionsStepTime] = [:]

    /// The bundled media: Tuxedo.app/TuxAdditions (a copy of build/linux/additions/tux-additions, made by the build:
    /// see "Copy Tuxedo Additions" in project.yml). nil in a build with no media.
    nonisolated static var mediaURL: URL? { Bundle.main.url(forResource: "TuxAdditions", withExtension: nil) }

    let versions: AdditionsVersions?
    let catalogue: AdditionsCatalogue?
    /// The picture of the wizard with no machine (Autopilot additions-demo): no engine, no media.
    let isDemo: Bool
    /// The build carries the media and its versions.json reads. Without it nothing here starts: no prompt, no job.
    var hasMedia: Bool { isDemo || (Self.mediaURL != nil && versions != nil) }

    private var machine: UUID?
    var machineRecord: VirtualMachine? { machine.flatMap { id in Machines.shared.all.first { $0.id == id } } }
    private var poller: Poller?
    private var trigger = AdditionsPolicy.Trigger()
    private var lastNudge: Date?
    /// The step of the job that sets up the account, and the name it sets; saved as guestUser when that step is ok.
    private var accountStep: (index: Int, name: String)?
    private var startTimer: Task<Void, Never>?
    private var updateTimer: Task<Void, Never>?
    private var endedWith: AdditionsUpdate.Outcome?
    /// The update put the CD in, so it takes it out.
    private var updateInserted = false
    /// The versions of the first report since Linux started.
    private var bootVersions: [String: String]?
    /// First-start setup runs the job: it gets the new events, and the account prompt stays quiet.
    var eventSink: (([AdditionsEvent]) -> Void)?
    var promptSuppressed = false

    init() {
        isDemo = false
        func read(_ name: String) -> Data? { Self.mediaURL.flatMap { try? Data(contentsOf: $0.appendingPathComponent(name)) } }
        versions = read("versions.json").flatMap(AdditionsVersions.decode)
        catalogue = read("actions.json").flatMap(AdditionsCatalogue.decode)
    }

    /// For a picture of the wizard with no machine (Autopilot additions-demo): the media and the report are given.
    init(demo report: AdditionsReport?, versions: AdditionsVersions?, catalogue: AdditionsCatalogue?) {
        self.versions = versions
        self.catalogue = catalogue
        isDemo = true
        state.inserted = true
        state.n = 1
        state.report = report
    }

    #if DEBUG
    /// A fixed state for a screenshot.
    func debugShow(_ state: AdditionsState, plan: [String] = [], times: [Int: AdditionsStepTime] = [:], update: AdditionsUpdate? = nil,
                   machine: UUID? = nil, restart: Bool = false) {
        self.state = state
        self.plan = plan
        self.times = times
        self.update = update
        updateMachine = machine
        restartNeeded = restart
    }
    #endif

    deinit {
        poller?.stop()
        startTimer?.cancel()
        updateTimer?.cancel()
    }

    // MARK: The session

    /// After the machine booted: the poll starts at sequence 0, so the reports the guest sent before this view looked
    /// (tux-status at boot) are seen.
    func begin(_ machine: VirtualMachine) {
        stop()
        update = nil
        self.machine = machine.id
        state = AdditionsState()
        plan = []
        lastError = nil
        promptRequest = nil
        lastNudge = nil
        accountStep = nil
        trigger.reset()
        poller = Poller { [weak self] feed in
            Task { @MainActor in self?.receive(feed) }
        }
    }

    /// The machine stopped or the session closed. The job leaves the engine's memory.
    func stop() {
        poller?.stop()
        poller = nil
        startTimer?.cancel()
        startTimer = nil
        updateTimer?.cancel()
        updateTimer = nil
        if update?.active == true { update?.machineStopped() } else { update = nil }
        bootVersions = nil
        restartNeeded = false
        times = [:]
        machine = nil
        hv_additions_job_clear()
        state = AdditionsState()
        plan = []
        promptRequest = nil
        accountStep = nil
        eventSink = nil
        promptSuppressed = false
    }

    var running: Bool { poller != nil }

    // MARK: The media

    /// The engine's own word, not the polled state (which lags): the media is in.
    var engineInserted: Bool { isDemo || hv_additions_inserted() > 0 }

    /// Puts the media in once. The guest starts its agent by itself. With the media already in it does nothing and says
    /// true, so a second caller (the prompt, then the wizard) cannot add a second n. false: no media, or it did not open.
    @discardableResult
    func insert() -> Bool {
        guard hasMedia else {
            lastError = AdditionsText.notInThisApp
            return false
        }
        if engineInserted { return true }
        guard let url = Self.mediaURL else { return false }
        let n = url.path.withCString { hv_additions_insert($0) }
        let why = String(cString: strerror(errno)) // before anything else can change errno
        guard n > 0 else {
            lastError = "The media did not open: \(why)."
            TuxLog.log("additions", "insert failed: \(why)")
            return false
        }
        lastError = nil
        TuxLog.log("additions", "media in, n=\(n)")
        return true
    }

    func eject() {
        hv_additions_eject()
        TuxLog.log("additions", "media out")
    }

    /// The guest starts its agent again, and the agent sends a new report. It stops a job that runs.
    @discardableResult
    func nudge() -> Int? {
        guard !isDemo, engineInserted, !state.running else { return nil }
        let n = hv_additions_nudge()
        guard n > 0 else { return nil }
        lastNudge = Date()
        return Int(n)
    }

    /// "Ask the guest again": a new agent when the media is in, else the media goes in.
    func askAgain() {
        if engineInserted { nudge() } else { insert() }
    }

    var inserted: Bool { state.inserted }

    /// The job that the wizard shows: any but the one of an update.
    var wizardJob: AdditionsJobProgress? { state.job.flatMap { $0.id == update?.jobID ? nil : $0 } }

    /// The last 200 lines of the job's output.
    var logLines: [String] {
        (state.job?.log ?? "").split(separator: "\n", omittingEmptySubsequences: true).suffix(200).map(String.init)
    }

    // MARK: The job

    /// Gives the job to the agent. The password goes in the engine's memory and is not kept here. Never with no media or
    /// with the media out: no agent would run it.
    @discardableResult
    func start(job: AdditionsJob, titles: [String]? = nil, armTimer: Bool = true) -> Bool {
        guard hasMedia else {
            lastError = AdditionsText.notInThisApp
            return false
        }
        guard engineInserted else {
            lastError = AdditionsText.notInserted
            return false
        }
        guard var bytes = job.jsonBytes() else {
            lastError = AdditionsText.jobTooLarge
            return false
        }
        defer { bytes.withUnsafeMutableBytes { hv_additions_wipe($0.baseAddress, $0.count) } }
        state.beginJob(id: job.id) // first: a late event of the last job is not this one's
        let rc = bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buffer.count) { hv_additions_job_set($0) }
        }
        let why = String(cString: strerror(errno))
        guard rc == 0 else {
            state.clearJob()
            lastError = "The engine refused the job: \(why)."
            TuxLog.log("additions", "job_set failed: \(why)")
            return false
        }
        lastError = nil
        // the engine adds the disk at the next start, which the job's restart is
        if let id = machine, job.steps.contains(where: { if case .swapDevice = $0 { return true } else { return false } }) {
            Machines.shared.updateAdditions(of: id) { $0.swapDisk = true }
        }
        times = [:]
        plan = titles ?? job.steps.map { $0.title(catalogue) }
        if let i = job.accountStepIndex, let name = job.accountName { accountStep = (i, name) } else { accountStep = nil }
        if AdditionsPolicy.leavesAccountUnset(job: job.accountName, caps: state.caps) { dismissPrompt() } // the person chose to leave it
        if armTimer { armStartTimer(job.id) }
        TuxLog.log("additions", "\(job) set") // the job's description holds no password
        return true
    }

    /// No ack and no step in time: the agent is not there. The engine forgets the job, and the page shows it.
    private func armStartTimer(_ id: String) {
        startTimer?.cancel()
        startTimer = Task { [weak self] in
            for _ in 0..<Int(AdditionsPolicy.jobStartTimeout) { // short sleeps: time that iOS holds the app does not count
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
            }
            self?.startTimedOut(id)
        }
    }

    private func startTimedOut(_ id: String) {
        guard state.job?.id == id, state.abandon(.noAnswer) else { return }
        hv_additions_job_cancel() // wipes the job: the password does not wait for an agent that is not there
        advanceUpdate()
        TuxLog.log("additions", "the guest did not answer: job cancelled")
    }

    /// The agent stops after the step it runs and posts done. Before the agent took the job nobody posts done: the
    /// engine wipes the job and the app marks it cancelled at once.
    func cancel() {
        hv_additions_job_cancel()
        state.abandon(.cancelled)
        advanceUpdate()
        TuxLog.log("additions", "job cancelled")
    }

    /// The person leaves the Done page.
    func finishJob() {
        startTimer?.cancel()
        startTimer = nil
        state.clearJob()
        plan = []
        times = [:]
        accountStep = nil
    }

    // MARK: The update

    /// Brings the Tuxedo packages in Linux to the app's versions: the CD, a new agent, one job with one step. No choice
    /// and no password: the launcher checks the signature and the agent runs as root.
    func startUpdate() {
        guard let machine, !state.running, update?.active != true else { return }
        updateMachine = machine
        lastError = nil
        state.badMedia = nil // an older refusal is not this one's
        state.clearJob()
        plan = [AdditionsText.installStep]
        times = [:]
        endedWith = nil
        updateInserted = !engineInserted
        let target: Int
        if engineInserted {
            guard let n = nudge() else { return failUpdate(.media(AdditionsText.badMedia)) } // the last agent may have ended (60 min idle)
            target = n
        } else {
            guard insert() else { return failUpdate(.media(lastError ?? AdditionsText.notInThisApp)) }
            target = Int(hv_additions_inserted())
        }
        update = AdditionsUpdate(target: target, state: state, versions: versions)
        TuxLog.log("additions", "update: n=\(target), \(update?.changes.map(AdditionsUpdate.line).joined(separator: ", ") ?? "")")
        updateTimer?.cancel()
        updateTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.update?.active == true else { return }
                self.update?.tick()
                self.noteUpdateEnd()
            }
        }
    }

    private func failUpdate(_ why: AdditionsUpdate.Failure) {
        update = AdditionsUpdate(failed: why, state: state, versions: versions)
        noteUpdateEnd()
    }

    private func advanceUpdate() {
        guard var next = update, updateMachine == machine else { return }
        let effect = next.advance(state, versions: versions)
        if next != update { update = next }
        if case .send(let job)? = effect, !start(job: job.job, titles: plan) { update?.notSent(lastError ?? "") }
        noteUpdateEnd()
    }

    private func noteUpdateEnd() {
        guard let outcome = update?.outcome, outcome != endedWith else { return }
        endedWith = outcome
        updateTimer?.cancel()
        updateTimer = nil
        TuxLog.log("additions", "update ended: \(outcome)")
        if outcome == .updated || outcome == .upToDate { ejectAfterUpdate() } // after a failure the command may need the CD
    }

    private func ejectAfterUpdate() {
        guard updateInserted else { return }
        updateInserted = false
        eject()
    }

    func cancelUpdate() {
        guard update?.active == true else { return }
        if update?.phase == .agent {
            update?.cancelledBeforeJob()
            noteUpdateEnd()
        } else { cancel() }
    }

    /// The person leaves the result.
    func closeUpdate() {
        guard update?.active != true else { return }
        update = nil
        ejectAfterUpdate()
        if !state.running { finishJob() }
    }

    // MARK: The prompt

    /// The wizard is open (from a tap or the prompt): the account prompt has nothing left to ask this session. A job
    /// that ended with no done (cancelled, refused, no answer) is dead: a wizard that does not show it drops it.
    func wizardOpened(showingJob: Bool) {
        trigger.consume()
        promptRequest = nil
        if !showingJob, state.job?.stopped != nil {
            state.clearJob()
            plan = []
            accountStep = nil
        }
    }

    /// Not now on the prompt.
    func dismissPrompt() {
        guard let machine else { return }
        Machines.shared.updateAdditions(of: machine) { $0.additionsPromptDismissed = true }
    }

    var promptDismissed: Bool {
        guard let machine else { return false }
        return Machines.shared.all.first { $0.id == machine }?.additionsPromptDismissed == true
    }

    // MARK: Events

    private func receive(_ feed: AdditionsFeed) {
        guard machine != nil else { return }
        let before = state.report
        let wasRunning = state.running
        let known = state.lastK
        state.apply(feed)
        if wasRunning, state.job?.stopped != nil { hv_additions_job_clear() } // the launcher refused the media: no agent has the job
        noteTimes()
        if state.report != before, let report = state.report {
            save(report)
            if bootVersions == nil { bootVersions = report.caps.installed }
            let restart = AdditionsPolicy.restartNeeded(booted: bootVersions, now: report.caps.installed)
            if restart != restartNeeded { restartNeeded = restart }
        }
        if before == nil, let report = state.report { TuxLog.log("additions", "first report: n=\(report.n), account \(report.caps.account?.configured == true ? "set" : "not set")") }
        saveGuestUser()
        advanceUpdate()
        evaluatePrompt()
        let fresh = feed.events.filter { $0.k > known }.map(\.event)
        if !fresh.isEmpty { eventSink?(fresh) }
        if AdditionsPolicy.shouldNudge(gap: state.gap, inserted: state.inserted, jobRunning: state.running, lastNudge: lastNudge, now: Date()) {
            TuxLog.log("additions", "events missed: asking for a new report")
            nudge()
        }
    }

    private func noteTimes() {
        var next = times
        for (i, step) in state.job?.steps ?? [:] {
            if next[i] == nil { next[i] = AdditionsStepTime(began: Date()) }
            if step.status.finished, next[i]?.ended == nil { next[i]?.ended = Date() }
        }
        if next != times { times = next }
    }

    private func save(_ report: AdditionsReport) {
        guard let machine else { return }
        Machines.shared.updateAdditions(of: machine) { $0.additionsReport = report }
    }

    /// After a good user.setup: the name of an account that is not tux goes in the machine's record.
    private func saveGuestUser() {
        guard let machine, let (index, name) = accountStep, state.job?.steps[index]?.status == .ok else { return }
        accountStep = nil
        Machines.shared.updateAdditions(of: machine) { m in
            if let user = AdditionsPolicy.guestUserUpdate(name: name, current: m.guestUser) { m.guestUser = user }
        }
    }

    private func evaluatePrompt() {
        guard !promptSuppressed, promptRequest == nil, hasMedia, trigger.shouldFire(report: state.report, dismissed: promptDismissed) else { return }
        guard insert() else { // no media or it did not open: no wizard (Details says why)
            TuxLog.log("additions", "the account is not set up, but the media is not in: no prompt")
            return
        }
        TuxLog.log("additions", "the account is not set up: showing the prompt")
        promptRequest = AdditionsWizardRequest(step: .account, intro: true)
    }
}

/// Reads the engine's events on its own thread and hands each answer to the main actor. A thread, not a task:
/// hv_additions_wait blocks.
private final class Poller {
    private let lock = NSLock()
    private var cancelled = false

    init(deliver: @escaping (AdditionsFeed) -> Void) {
        Thread.detachNewThread { [self] in loop(deliver) }
    }

    func stop() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func loop(_ deliver: (AdditionsFeed) -> Void) {
        Thread.current.name = "tux-additions"
        var since: UInt = 0 // the last event key seen: not the count hv_additions_wait takes
        var sent: (inserted: Bool, n: Int, gap: Bool)?
        while !isCancelled {
            var seq: UInt = 0
            guard let raw = hv_additions_events_json(since, &seq) else {
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            let text = String(cString: raw)
            free(raw)
            if let feed = AdditionsFeed.decode(text) {
                since = max(since, UInt(feed.lastK))
                let header = (feed.inserted, feed.n, feed.gap)
                if sent == nil || !feed.events.isEmpty || sent! != header {
                    sent = header
                    deliver(feed)
                }
            }
            let started = Date()
            _ = hv_additions_wait(seq, 500)
            if Date().timeIntervalSince(started) < 0.02 { Thread.sleep(forTimeInterval: 0.1) } // a wait that returns at once must not spin
        }
    }
}
