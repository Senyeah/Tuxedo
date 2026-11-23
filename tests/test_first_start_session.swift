// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// FirstStartSession: the adapter that carries out the runner's effects, against a made-up guest, Keychain and machine record.
// The password is read once, never kept after the job is set, and a late read never lands in another session.
@MainActor
final class FakeGuest: FirstStartGuest {
    var hasMedia = true
    var agentReady = false
    var guestReport: AdditionsReport?
    var guestVersions: AdditionsVersions?
    var eventSink: (([AdditionsEvent]) -> Void)?
    var inserted = 0
    var jobs: [AdditionsJob] = []
    var cancels = 0
    var asked = 0
    var accepts = true

    func insertMedia() -> Bool { inserted += 1; return hasMedia }
    func askAgain() { asked += 1 }
    var typed = 0
    func typeBootstrap() { typed += 1 }
    func sendJob(_ job: AdditionsJob) -> Bool { jobs.append(job); return accepts }
    func cancelJob() { cancels += 1 }
}

final class FakeSecrets: FirstStartSecrets, @unchecked Sendable {
    private let lock = NSLock()
    var items: [UUID: String] = [:]
    var delay: [UUID: TimeInterval] = [:]
    /// Reads that fail although the item is there (a cancelled Face ID).
    var refuse = 0
    var refuseAll = false
    private(set) var reads = 0
    private(set) var silentReads = 0
    private(set) var deletes = 0
    private(set) var writes: [String] = []

    func read(_ machine: UUID, reason: String, context: AnyObject?, silent: Bool) -> String? {
        lock.lock()
        reads += 1
        if silent { silentReads += 1 }
        let wait = delay[machine] ?? 0
        let skip = refuseAll || refuse > 0
        if refuse > 0 { refuse -= 1 }
        let value = items[machine]
        lock.unlock()
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        return skip ? nil : value
    }
    func exists(_ machine: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return items[machine] != nil }
    func delete(_ machine: UUID) { lock.lock(); deletes += items.removeValue(forKey: machine) != nil ? 1 : 0; lock.unlock() }
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws {
        lock.lock(); items[machine] = password; writes.append("written"); lock.unlock()
    }
}

@MainActor
final class Log {
    var ledger: [FirstStartPlan?] = []
    var issues: [(reason: MachineIssue.Reason?, detail: String?)] = []
    var awake: [Bool] = []
    var dismissed = 0
    var now: TimeInterval = 0
    var lastIssue: MachineIssue.Reason?? { issues.isEmpty ? nil : .some(issues[issues.count - 1].reason) }
}

@main
@MainActor
struct FirstStartSessionTests {
    static var failures = 0
    static var total = 0

    static func check(_ what: String, _ ok: Bool) {
        total += 1
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let versions = AdditionsVersions(additions: "1", protocolVersion: 1, packages: ["tux-guest": "1.0"], optional: [], built: "")

    nonisolated static func plan(_ desktop: FirstStartPlan.Desktop = .none) -> FirstStartPlan { FirstStartPlan(userName: "tux", hostName: "tuxedo-test", desktop: desktop) }

    nonisolated static func report(n: Int, network: Bool = true, configured: Bool = false, name: String? = nil) -> AdditionsReport {
        var caps = AdditionsCaps()
        caps.network = network
        caps.hostname = "debian"
        caps.installed = ["tux-guest": "1.0"]
        var account = AdditionsAccount()
        account.configured = configured
        account.name = name
        caps.account = account
        return AdditionsReport(n: n, agent: "1", protocolVersion: 1, caps: caps)
    }

    struct Rig {
        let session: FirstStartSession
        let guest: FakeGuest
        let secrets: FakeSecrets
        let log: Log
        let id: UUID
        var machine: VirtualMachine
    }

    static func rig(_ p: FirstStartPlan? = plan(), password: String? = "pw-1234", id: UUID = UUID(), secrets shared: FakeSecrets? = nil,
                    issue: MachineIssue.Reason? = nil) -> Rig {
        let secrets = shared ?? FakeSecrets()
        if let password { secrets.items[id] = password }
        let log = Log()
        var hooks = FirstStartHooks()
        hooks.now = { MainActor.assumeIsolated { log.now } }
        hooks.saveLedger = { _, plan in log.ledger.append(plan) }
        hooks.setIssue = { _, reason, detail in log.issues.append((reason, detail)) }
        hooks.dismissPrompt = { _ in log.dismissed += 1 }
        hooks.keepAwake = { on in log.awake.append(on) }
        let session = FirstStartSession(secrets: secrets, hooks: hooks, autoTick: false)
        session.awake = { on in log.awake.append(on) }
        var m = VirtualMachine(id: id, name: "Test", ramMB: 1, diskBytes: 1)
        m.firstStart = p
        if let issue { m.issue = MachineIssue(issue) }
        return Rig(session: session, guest: FakeGuest(), secrets: secrets, log: log, id: id, machine: m)
    }

    static func start(_ r: Rig) async {
        _ = r.session.begin(machine: r.machine, guest: r.guest)
        await r.session.settle()
    }

    /// First report, media in, the agent's own report.
    static func toJob(_ r: Rig) async {
        await start(r)
        r.guest.eventSink?([.report(report(n: 0))])
        r.guest.agentReady = true
        r.guest.guestVersions = versions
        r.guest.guestReport = report(n: 1)
        r.guest.eventSink?([.report(report(n: 1))])
        await r.session.settle()
    }

    /// Waits until a read is out in the store (it is slow on purpose).
    static func readStarted(_ secrets: FakeSecrets) async {
        for _ in 0..<200 where secrets.reads == 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    static func step(_ r: Rig, _ i: Int, _ s: AdditionsStepStatus, code: String? = nil) {
        r.guest.eventSink?([.step(job: r.guest.jobs.last!.id, index: i, status: s, message: "", code: code, pct: nil, needs: nil)])
    }

    static func done(_ r: Rig, ok: Bool = true, reboot: Bool = false) {
        r.guest.eventSink?([.done(job: r.guest.jobs.last!.id, ok: ok, reboot: reboot, info: AdditionsDoneInfo())])
    }

    static func main() async {
        await noPlan()
        await happy()
        await readResults()
        await automaticRetry()
        await lateReads()
        await waitingPrompt()
        await stops()
        await closeAndReopen()
        await wipes()
        await restart()
        await accountSheet()
        await networkWhileOpen()
        if failures > 0 { exit(1) }
        print("first start session: ok (\(total) checks)")
    }

    // MARK: No plan

    static func noPlan() async {
        let r = rig(nil)
        check("no plan: nothing starts", r.session.begin(machine: r.machine, guest: r.guest) == false && r.session.runner == nil && r.guest.eventSink == nil)
        var closed = plan()
        for i in closed.steps.indices { closed.steps[i].status = .done }
        let c = rig(closed)
        check("a closed plan: nothing starts", c.session.begin(machine: c.machine, guest: c.guest) == false && c.log.awake.isEmpty && c.secrets.reads == 0)
        let k = rig(closed, issue: .restartForSetup)
        _ = k.session.begin(machine: k.machine, guest: k.guest)
        check("the machine started again: the saved restart reminder goes", k.log.issues.count == 1 && k.log.issues[0].reason == nil)
        let o = rig(nil, issue: .lowStorage)
        _ = o.session.begin(machine: o.machine, guest: o.guest)
        check("another saved problem stays", o.log.issues.isEmpty)
        check("no plan: no secret was read", o.secrets.reads == 0)
    }

    // MARK: A run from start to ready

    static func happy() async {
        let r = rig()
        await toJob(r)
        check("one read of the Keychain item", r.secrets.reads == 1)
        check("media went in once", r.guest.inserted == 1)
        check("one job, with the password for the engine", r.guest.jobs.count == 1 && (r.guest.jobs[0].json() ?? "").contains("pw-1234"))
        check("the password is gone from the session once the job is set", !r.session.holdsPassword)
        check("the screen is held awake", r.log.awake.first == true)
        step(r, 0, .running)
        step(r, 0, .ok)
        check("account ok deletes the saved password", r.secrets.deletes == 1)
        step(r, 1, .running); step(r, 1, .ok)
        done(r)
        check("done: ready", r.session.runner?.phase == .finished(.ready))
        check("done: the screen may sleep", r.log.awake.last == false)
        check("the ledger was saved with every step done", r.log.ledger.last??.steps.allSatisfy { $0.status == .done } == true)
        check("still one read", r.secrets.reads == 1)
    }

    // MARK: The three results of a read

    static func readResults() async {
        // item missing
        let a = rig(password: nil)
        await toJob(a)
        check("absent: Change Account Details state, nothing sent", a.session.runner?.phase == .attention(.passwordMissing) && a.guest.jobs.isEmpty)
        check("absent: saved as setup needs a password", a.log.lastIssue == .some(.setupNeedsPassword))

        // read refused (Face ID cancelled): the item is there
        let n = rig()
        n.secrets.refuse = 1
        await toJob(n)
        check("not read: the Unlock state, nothing sent", n.session.runner?.phase == .attention(.passwordNotRead) && n.guest.jobs.isEmpty)
        check("not read: saved as needs attention", n.log.lastIssue == .some(.setupNeedsAttention))
        check("not read: the sheet offers Unlock", n.session.runner?.sheet?.primary == .unlock)
        check("not read: the item was not deleted", n.secrets.deletes == 0 && n.secrets.exists(n.id))
        n.session.tryAgain() // Try Again on this state is Unlock
        await n.session.settle()
        check("Unlock reads again and the steps run", n.secrets.reads == 2 && n.guest.jobs.count == 1 && n.session.runner?.phase == .jobSet)
        check("the job holds the password for the engine", (n.guest.jobs.first?.json() ?? "").contains("pw-1234"))
        check("the password is wiped after the job is set", !n.session.holdsPassword)

        // Unlock refused again stays on the state
        let m = rig()
        m.secrets.refuse = 2
        await toJob(m)
        m.session.unlock()
        await m.session.settle()
        check("a second refusal stays on Unlock", m.session.runner?.phase == .attention(.passwordNotRead) && m.guest.jobs.isEmpty)
        m.session.unlock()
        await m.session.settle()
        check("a third read works", m.guest.jobs.count == 1)

        // Unlock finds the item gone
        let g = rig()
        g.secrets.refuse = 1
        await toJob(g)
        g.secrets.items[g.id] = nil
        g.session.unlock()
        await g.session.settle()
        check("Unlock finds the item gone: Change Account Details", g.session.runner?.phase == .attention(.passwordMissing))
    }

    // MARK: An automatic try with no good check

    static func automaticRetry() async {
        let r = rig(plan(.plasma))
        await toJob(r)
        step(r, 0, .running); step(r, 0, .failed, code: "apt")
        r.secrets.refuseAll = true // no valid Face ID context any more
        done(r, ok: false)
        await r.session.settle()
        check("the automatic try read silently", r.secrets.silentReads == 1)
        check("with no valid check it asks for Unlock, not 'did not reach Linux'", r.session.runner?.phase == .attention(.passwordNotRead))
        check("the sheet offers Unlock", r.session.runner?.sheet?.primary == .unlock)
        check("no second job was sent", r.guest.jobs.count == 1)
        check("the saved password stays for the next try", r.secrets.exists(r.id))
    }

    // MARK: A late read lands nowhere

    /// A password prompt that waits must not hold the phases: the device showed "Starting Linux" for ever.
    static func waitingPrompt() async {
        let id = UUID()
        let r = rig(id: id)
        r.secrets.delay[id] = 0.5
        _ = r.session.begin(machine: r.machine, guest: r.guest)
        await readStarted(r.secrets)
        check("the runner started before the read ended", r.session.runner?.phase == .startingLinux && r.log.awake.contains(true))
        r.guest.eventSink?([.report(report(n: 0))])
        check("the first report moves on while the prompt waits", r.session.runner?.phase == .preparingTools && r.guest.inserted == 1)
        r.guest.agentReady = true
        r.guest.guestVersions = versions
        r.guest.guestReport = report(n: 1)
        r.guest.eventSink?([.report(report(n: 1))])
        check("no job goes out before the read ends", r.guest.jobs.isEmpty && r.session.runner?.phase == .preparingTools)
        await r.session.settle()
        check("the job goes out when the read ends", r.guest.jobs.count == 1)
        r.session.end()
    }

    static func lateReads() async {
        let id = UUID()
        let slow = rig(id: id)
        slow.secrets.delay[id] = 0.4
        _ = slow.session.begin(machine: slow.machine, guest: slow.guest)
        await readStarted(slow.secrets)
        slow.session.end() // the session ends while the read is out
        await slow.session.settle()
        check("a read that returns after the end is dropped", !slow.session.holdsPassword && slow.session.runner == nil)
        check("no job was set up for it, and the screen may sleep again", slow.log.awake.last != true && slow.guest.jobs.isEmpty)

        // machine B starts while machine A's read is out
        let secrets = FakeSecrets()
        let a = rig(password: nil, secrets: secrets) // A has no item: its late answer would break B if it landed
        let b = rig(password: "pw-for-B", secrets: secrets)
        secrets.delay[a.id] = 0.4
        let shared = a.session // one session object serves both starts, as the owner does
        _ = shared.begin(machine: a.machine, guest: a.guest)
        await readStarted(secrets)
        _ = shared.begin(machine: b.machine, guest: b.guest) // while A's read is out
        await shared.settle()
        check("A's late read does not start A", a.guest.eventSink == nil && a.guest.jobs.isEmpty)
        check("B holds its own password only", shared.holdsPassword)
        shared.guestFeed(b.guest)
        await shared.settle()
        let job = b.guest.jobs.first?.json() ?? ""
        check("B's job is sent with B's password though A answered late", job.contains("pw-for-B") && shared.runner?.phase == .jobSet)
        check("A got no job", a.guest.jobs.isEmpty)

        // a new Start of a machine with no plan ends the old session and wipes what it held
        let h = rig()
        await start(h)
        check("the session holds the password before the next start", h.session.holdsPassword)
        var other = VirtualMachine(id: UUID(), name: "Other", ramMB: 1, diskBytes: 1)
        other.firstStart = nil
        check("another machine with no plan starts nothing", h.session.begin(machine: other, guest: FakeGuest()) == false)
        check("and the old password is gone", !h.session.holdsPassword && h.session.runner == nil)
    }

    // MARK: Stops and ends

    static func stops() async {
        // before any job
        let r = rig()
        await start(r)
        r.session.stopSetup()
        check("stop before the job: the runner ends", r.session.runner == nil)
        check("stop before the job: the password is wiped", !r.session.holdsPassword)
        check("stop before the job: no sheet, the pointer is the guest's again", !r.session.panelShown && r.session.panel == nil)
        check("stop before the job: the screen may sleep", r.log.awake.last == false)
        check("stop before the job: saved as setup stopped", r.log.lastIssue == .some(.setupStopped))
        check("stop before the job: the saved password stays for the next start", r.secrets.exists(r.id))

        // with a job running
        let j = rig()
        await toJob(j)
        step(j, 0, .running)
        j.session.stopSetup()
        check("stop with a job: the guest is asked to cancel", j.guest.cancels == 1 && j.session.runner != nil)
        step(j, 0, .failed)
        done(j, ok: false)
        check("stop with a job: the runner ends when the guest answers", j.session.runner == nil && !j.session.holdsPassword)
        check("stop with a job: the ledger step is pending, not failed", j.log.ledger.last??.steps[0].status == .pending)

        // the engine stops while the failure sheet shows
        let a = rig()
        await toJob(a)
        step(a, 0, .running); step(a, 0, .failed, code: "account_refused"); done(a, ok: false)
        check("the failure sheet shows", a.session.panel == .failure && a.session.panelShown)
        a.session.end()
        check("the engine stops with the sheet up: the runner ends", a.session.runner == nil && !a.session.panelShown && !a.session.holdsPassword)
        check("the saved issue is the attention one still", a.log.lastIssue != .some(.setupStopped))

        // Skip These Steps
        let s = rig()
        await toJob(s)
        step(s, 0, .running); step(s, 0, .failed, code: "account_refused"); done(s, ok: false)
        s.session.skipSteps()
        check("skip: the runner ends, the password goes, the old prompt stays quiet", s.session.runner == nil && s.secrets.deletes == 1 && s.log.dismissed == 1)
    }

    // MARK: Close and open again

    static func closeAndReopen() async {
        let r = rig()
        await toJob(r)
        check("the checklist shows", r.session.panel == .checklist && r.session.panelShown)
        r.session.hidePanel()
        check("Hide: the sheet is down and can be opened again", !r.session.panelShown && r.session.canReopen)
        step(r, 0, .running); step(r, 0, .failed, code: "account_refused"); done(r, ok: false)
        check("a failure shows by itself though the checklist was hidden", r.session.panel == .failure && r.session.panelShown && !r.session.canReopen)
        r.session.hidePanel()
        check("Close on the failure sheet leaves it", !r.session.panelShown && r.session.canReopen)
        check("the runner stays for the reopen control", r.session.runner != nil)
        r.session.showPanel()
        check("the person opens it again", r.session.panelShown && !r.session.canReopen)
        r.session.tryAgain()
        check("Try Again after a reopen runs the steps", r.session.runner?.phase == .jobSet || r.session.runner?.phase == .attention(.passwordNotRead) || r.session.runner?.phase == .attention(.passwordMissing))
    }

    // MARK: The password does not stay

    static func wipes() async {
        let t = rig()
        await start(t)
        t.guest.eventSink?([.report(report(n: 0))])
        check("the password is held while a job may still be sent", t.session.holdsPassword)
        t.log.now = 130
        t.session.tick()
        check("tools not ready: the sheet, and the password is gone", t.session.runner?.panel == .failure && !t.session.holdsPassword)

        let n = rig()
        await toJob(n)
        n.log.now = 200
        n.session.tick()
        check("no answer: the sheet, and no password is held", n.session.runner?.panel == .failure && !n.session.holdsPassword)
        check("no answer: the engine is told to drop the job", n.guest.cancels == 1)

        let e = rig()
        await toJob(e)
        step(e, 0, .running); step(e, 0, .ok); step(e, 1, .running); step(e, 1, .ok)
        done(e)
        check("ready: no password held", !e.session.holdsPassword)

        let s = rig()
        await start(s)
        s.session.end()
        check("the end of the session wipes it", !s.session.holdsPassword)

        let d = rig(plan(), password: "pw-1234")
        d.guest.accepts = false
        await toJob(d)
        check("the engine refused the job: the password is not kept", !d.session.holdsPassword && d.session.runner?.phase == .attention(.jobNotSent))
    }

    // MARK: Restart Now

    static func restart() async {
        let r = rig(plan(.plasma))
        await toJob(r)
        for i in 0..<3 { step(r, i, .running); step(r, i, .ok) }
        done(r, reboot: true)
        check("the restart sheet", r.session.panel == .restart && r.log.lastIssue == .some(.restartForSetup))
        let before = r.log.issues.count
        check("a refused restart", r.session.restartNow { false } == false)
        check("refused: the sheet stays with its reason", r.session.runner?.phase == .finished(.restart) && r.session.restartRefused)
        check("refused: the saved reminder stays", r.log.issues.count == before && r.log.lastIssue == .some(.restartForSetup))
        check("an accepted restart", r.session.restartNow { true } == true)
        check("accepted: the reminder goes and the session ends", r.log.lastIssue == .some(nil) && r.session.runner == nil)
        check("restart sends no job", r.guest.jobs.count == 1)

        let l = rig(plan(.plasma))
        await toJob(l)
        for i in 0..<3 { step(l, i, .running); step(l, i, .ok) }
        done(l, reboot: true)
        l.session.later()
        check("Later keeps the reminder and ends the session", l.log.lastIssue == .some(.restartForSetup) && l.session.runner == nil)
    }

    // MARK: Change Account Details

    static func accountSheet() async {
        let r = rig(plan(.plasma))
        await toJob(r)
        step(r, 0, .running)
        check("saved account refused while a job runs", r.session.saveAccount(userName: "sam", password: "new-pw-1") == false && r.secrets.writes.isEmpty)
        check("the plan is untouched", r.session.runner?.plan.userName == "tux")
        step(r, 0, .failed, code: "account_refused"); step(r, 1, .skipped); step(r, 2, .skipped)
        done(r, ok: false)
        check("the failure sheet is up", r.session.runner?.phase == .attention(.stepFailed))
        check("saved in the sheet", r.session.saveAccount(userName: "sam", password: "new-pw-1") == true)
        await r.session.settle()
        check("the item was rewritten once", r.secrets.writes.count == 1)
        check("the steps run with the new name and password", r.guest.jobs.count == 2 && (r.guest.jobs[1].json() ?? "").contains("sam") && (r.guest.jobs[1].json() ?? "").contains("new-pw-1"))
        check("the password is wiped once the job is set", !r.session.holdsPassword)
    }

    // MARK: A network report under a sheet

    static func networkWhileOpen() async {
        func failed() async -> Rig {
            var p = plan()
            p.steps[0].status = .done
            let r = rig(p, password: nil)
            await start(r)
            r.guest.eventSink?([.report(report(n: 0, network: false, configured: true, name: "tux"))])
            r.guest.agentReady = true
            r.guest.guestVersions = versions
            r.guest.guestReport = report(n: 1, network: false, configured: true, name: "tux")
            r.guest.eventSink?([.report(report(n: 1, network: false, configured: true, name: "tux"))])
            await r.session.settle()
            step(r, 0, .running); step(r, 0, .failed, code: "no_network"); done(r, ok: false)
            await r.session.settle()
            step(r, 0, .running); step(r, 0, .failed, code: "no_network"); done(r, ok: false)
            await r.session.settle()
            return r
        }
        let open = await failed()
        check("the failure sheet is up", open.session.panel == .failure && open.guest.jobs.count == 2)
        open.guest.eventSink?([.report(report(n: 2, network: true, configured: true, name: "tux"))])
        await open.session.settle()
        check("a network report under the open sheet starts no job", open.guest.jobs.count == 2 && open.session.runner?.networkRetryQueued == true)

        let hidden = await failed()
        hidden.session.hidePanel()
        hidden.guest.eventSink?([.report(report(n: 2, network: true, configured: true, name: "tux"))])
        await hidden.session.settle()
        check("with the sheet closed the automatic try runs", hidden.guest.jobs.count == 3)

        let acct = await failed()
        acct.session.hidePanel()
        acct.session.setChangingAccount(true)
        acct.guest.eventSink?([.report(report(n: 2, network: true, configured: true, name: "tux"))])
        await acct.session.settle()
        check("the account sheet counts as open: no job under it", acct.guest.jobs.count == 2 && acct.session.runner?.networkRetryQueued == true)
    }
}

extension FirstStartSession {
    /// Gives the first report and the agent's report of a guest that has already begun (the test's second machine).
    func guestFeed(_ guest: FakeGuest) {
        guest.eventSink?([.report(FirstStartSessionTests.report(n: 0))])
        guest.agentReady = true
        guest.guestVersions = FirstStartSessionTests.versions
        guest.guestReport = FirstStartSessionTests.report(n: 1)
        guest.eventSink?([.report(FirstStartSessionTests.report(n: 1))])
    }
}
