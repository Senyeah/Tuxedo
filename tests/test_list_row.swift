// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The machine row (ListRow): ONE state from the session (SessionMachine.rowState), the install queue (InstallRow), the
// files, a queued start and the saved issue. The precedence is written down here, one test for each clash:
//   1 session holds the machine and is not off   2 an install runs   3 a job holds the disk   4 disk missing   5 a start waits
//   6 a saved issue that is not dismissed        7 install finished (ready)   8 off
@main
struct ListRowTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let me = UUID()
    static let other = UUID()
    static var machine: VirtualMachine { var m = VirtualMachine(id: me, name: "Work", ramMB: 2048, diskBytes: 1); m.lastUsed = Date(timeIntervalSinceReferenceDate: 5); return m }
    static let image = InstallImage(id: "d", name: "Debian", version: "1", kind: "linux", diskURL: URL(string: "https://x/d")!, diskBytes: 1, diskSHA256: "",
                                    unpackedBytes: 1, logicalBytes: 1, firmwareURL: URL(string: "https://x/f")!, firmwareBytes: 1, firmwareSHA256: "")
    static let here = RowFiles(diskPresent: true), gone = RowFiles(diskPresent: false)

    static func row(_ m: VirtualMachine? = nil, core: SessionMachine = SessionMachine(), gate: Bool = false, now: TimeInterval = 0,
                    install: InstallRow? = nil, files: RowFiles = here, queued: Bool = false, job: MachineJob? = nil) -> ListRowState {
        ListRow.state(machine: m ?? machine, core: core, gateCovered: gate, now: now, install: install, files: files, startQueued: queued, job: job)
    }

    static func session(_ steps: [SessionEvent], of id: UUID = me) -> SessionMachine {
        var core = SessionMachine()
        core.send(.start(id))
        for step in steps { core.send(step) }
        return core
    }

    static var running: SessionMachine { session([.booting, .guestRan]) }

    static func main() {
        sessionStates()
        installStates()
        idleStates()
        precedence()
        controls()
        firstStart()
        if failures > 0 { exit(1) }
        print("list row: ok")
    }

    // The first-start ledger shows on the list when the saved issue is not there.
    static func firstStart() {
        func plan(_ failed: Bool, accountDone: Bool = true) -> FirstStartPlan {
            var p = FirstStartPlan(userName: "tux", hostName: "h")
            if accountDone { p.steps[0].status = .done }
            if failed { p.steps[1].status = .failed; p.steps[1].code = "apt" }
            return p
        }
        var m = machine
        m.firstStart = plan(true)
        check("a failed step with no issue: Setup needs attention", row(m) == .setupNeedsAttention)
        check("a failed step: the control is Show", row(m).control == .show)
        m.issue = MachineIssue(.setupStopped)
        check("a saved issue wins over the ledger", row(m) == .setupStopped)
        var dismissed = MachineIssue(.setupStopped)
        dismissed.dismissed = true
        m.issue = dismissed
        check("a dismissed issue keeps the ledger quiet", row(m) == .off(lastUsed: machine.lastUsed))
        m.issue = nil
        m.firstStart = plan(false)
        check("an open plan with nothing failed is off", row(m) == .off(lastUsed: machine.lastUsed))
        var gone = RowFiles(diskPresent: true)
        gone.setupPasswordMissing = true
        m.firstStart = plan(false, accountDone: false)
        check("an open account with its password gone: needs a password", row(m, files: gone) == .setupNeedsPassword)
        check("that row's control changes the account", row(m, files: gone).control == .fix(.changeAccountDetails))
        check("the password flag alone does nothing without a plan", row(files: gone) == .off(lastUsed: machine.lastUsed))
        var closed = plan(true)
        for i in closed.steps.indices { closed.steps[i].status = .done }
        m.firstStart = closed
        check("a closed plan shows nothing", row(m, files: gone) == .off(lastUsed: machine.lastUsed))
        m.firstStart = plan(true)
        check("a running session wins over the ledger", row(m, core: running) == .running)
        m.install = InstallState(image: image)
        check("an install wins over the ledger", row(m, install: .openApp) == .openApp)
    }

    static func sessionStates() {
        check("never started", row(VirtualMachine(id: me, name: "N", ramMB: 1, diskBytes: 1)) == .off(lastUsed: nil))
        check("off, last used", row() == .off(lastUsed: machine.lastUsed))
        check("starting", row(core: session([])) == .starting)
        check("booting is starting", row(core: session([.booting])) == .starting)
        check("running", row(core: running) == .running)
        check("setting up", row(core: session([.booting, .guestRan, .setupBegan])) == .settingUp)
        check("updating Tuxedo Additions", row(core: session([.booting, .guestRan, .updateBegan])) == .updatingAdditions)
        check("locked while starting", row(core: session([]), gate: true) == .locked)
        check("locked while running", row(core: running, gate: true) == .locked)
        check("locked while setting up", row(core: session([.booting, .guestRan, .setupBegan]), gate: true) == .locked)
        check("shutting down", row(core: session([.booting, .guestRan, .askShutdown(now: 100)]), now: 110) == .shuttingDown(overdue: false))
        check("shutting down, overdue after 30 s", row(core: session([.booting, .guestRan, .askShutdown(now: 100)]), now: 130) == .shuttingDown(overdue: true))
        check("shutting down is never locked", row(core: session([.booting, .guestRan, .askShutdown(now: 0)]), gate: true) == .shuttingDown(overdue: false))
        check("force stopped shows shutting down", row(core: session([.booting, .guestRan, .forceStop])) == .shuttingDown(overdue: false))
        check("stopped unexpectedly (card up)", row(core: session([.booting, .guestRan, .engineExited(.error)])) == .stoppedUnexpectedly)
        check("a boot that failed", row(core: session([.bootFailed])) == .stoppedUnexpectedly)
        check("a shutdown the person did not ask for is off", row(core: session([.booting, .guestRan, .engineExited(.shutdown)])) == .off(lastUsed: machine.lastUsed))
        let ended = session([.booting, .guestRan, .leaveScreen, .engineExited(.error)])
        var said = machine
        said.issue = MachineIssue(.stoppedByItself)
        check("a stop with the session over is told by the saved issue", row(said, core: ended) == .stoppedUnexpectedly)
        said.issue?.dismissed = true
        check("a dismissed stop is off", row(said, core: ended) == .off(lastUsed: machine.lastUsed))
        check("shut down while away is off", row(core: session([.booting, .guestRan, .leaveScreen, .engineExited(.shutdown)])) == .off(lastUsed: machine.lastUsed))
        // the gate belongs to the machine the session holds
        check("another machine's session does not lock this one", row(core: session([.booting, .guestRan], of: other), gate: true) == .off(lastUsed: machine.lastUsed))
        check("another machine running leaves this one off", row(core: session([.booting, .guestRan], of: other)) == .off(lastUsed: machine.lastUsed))
        // one function: for each session state the list row is what the owner computes
        for core in [session([]), running, session([.booting, .guestRan, .setupBegan]), session([.bootFailed])] {
            let owner = core.rowState(for: me, locked: false, now: 0)
            check("agrees with the owner: \(owner)", row(core: core) != .off(lastUsed: machine.lastUsed))
        }
    }

    static func installStates() {
        var installing = machine
        installing.install = InstallState(image: image)
        let rows: [(InstallRow, ListRowState)] = [
            (.waitingWiFi, .waitingWiFi), (.waitingInternet, .waitingInternet), (.waitingStorage(shortBy: 5), .waitingStorage(shortBy: 5)),
            (.waitingOther(other), .waitingOther(other)), (.waitingDisk, .waitingDisk), (.downloading(percent: 60), .downloading(percent: 60)),
            (.onHold(done: 212, total: 352), .onHold(done: 212, total: 352)), (.openApp, .openApp), (.preparing(percent: 45), .preparing(percent: 45)),
            (.finishing, .finishing), (.cancelling, .cancelling),
            (.failed(InstallFailure(.serverStopped)), .downloadStopped(InstallFailure(.serverStopped))),
            (.failed(InstallFailure(.needsNewerApp)), .needsAttention(.needsNewerTuxedo)),
        ]
        for (installRow, expected) in rows {
            check("install row \(installRow)", row(installing, install: installRow, files: gone) == expected)
        }
        check("an install record with no queue row yet: open the app", row(installing, install: nil, files: gone) == .openApp)
        check("a finished install, not yet forgotten: ready", row(install: .ready) == .readyToStart)
        // the machine has no install record and the queue still has a row (the install just ended)
        check("a queue row with no record still shows", row(install: .finishing) == .finishing)
    }

    static func idleStates() {
        check("disk missing", row(files: gone) == .diskMissing)
        check("a start waits", row(queued: true) == .waitingToStart)
        var m = machine
        for (reason, expected) in [
            (MachineIssue.Reason.setupStopped, ListRowState.setupStopped), (.setupNeedsAttention, .setupNeedsAttention), (.setupNeedsPassword, .setupNeedsPassword),
            (.restartForSetup, .restartNeeded(.restartForSetup)), (.restartForAdditions, .restartNeeded(.restartForAdditions)),
            (.noInternet, .needsAttention(.noInternet)), (.stoppedAtStart, .needsAttention(.stoppedAtStart)), (.folderUnreadable, .needsAttention(.folderUnreadable)),
            (.lowStorage, .needsAttention(.lowStorage)), (.needsNewerTuxedo, .needsAttention(.needsNewerTuxedo)), (.other, .needsAttention(.other)),
        ] {
            m.issue = MachineIssue(reason)
            check("issue \(reason)", row(m) == expected)
        }
        m.issue = MachineIssue(.stoppedAtStart)
        m.issue?.dismissed = true
        check("a dismissed issue shows nothing", row(m) == .off(lastUsed: machine.lastUsed))
    }

    static func precedence() {
        var issue = machine
        issue.issue = MachineIssue(.lowStorage)
        var installing = machine
        installing.install = InstallState(image: image)
        // 1 over everything
        check("1>2 session over install", row(installing, core: running, install: .downloading(percent: 3), files: gone, queued: true) == .running)
        check("1>3 session over missing disk", row(core: running, files: gone) == .running)
        check("1>4 session over a queued start", row(core: running, queued: true) == .running)
        check("1>5 session over an issue", row(issue, core: running) == .running)
        check("1>5 stopped unexpectedly over an issue", row(issue, core: session([.bootFailed])) == .stoppedUnexpectedly)
        check("1>6 session over ready", row(core: running, install: .ready) == .running)
        check("gate locks a session, not an install", row(installing, install: .openApp, files: gone, queued: false) == .openApp)
        // 2 over the rest
        check("2>3 install over missing disk", row(installing, install: .waitingWiFi, files: gone) == .waitingWiFi)
        check("2>4 install over a queued start", row(installing, install: .waitingWiFi, queued: true) == .waitingWiFi)
        var both = installing
        both.issue = MachineIssue(.lowStorage)
        check("2>5 install over an issue", row(both, install: .downloading(percent: 1)) == .downloading(percent: 1))
        // a job over the rest below it
        check("1>job a session over a job", row(core: running, job: .exporting) == .running)
        check("2>job an install over a job", row(installing, install: .waitingWiFi, job: .duplicating) == .waitingWiFi)
        check("job alone", row(job: .exporting) == .busy(.exporting) && row(job: .duplicating) == .busy(.duplicating))
        check("job>3 a job over a missing disk", row(files: gone, job: .exporting) == .busy(.exporting))
        check("job>4 a job over a queued start", row(queued: true, job: .exporting) == .busy(.exporting))
        check("job>5 a job over an issue", row(issue, job: .duplicating) == .busy(.duplicating))
        check("job>6 a job over ready", row(install: .ready, job: .exporting) == .busy(.exporting))
        check("a job has no control", ListRowState.busy(.exporting).control == .none)
        // 3 over the rest
        check("3>4 missing disk over a queued start", row(files: gone, queued: true) == .diskMissing)
        check("3>5 missing disk over an issue", row(issue, files: gone) == .diskMissing)
        check("3>6 missing disk over ready", row(files: gone) == .diskMissing && row(install: .ready, files: gone) == .diskMissing)
        // 4 over the rest
        check("4>5 a queued start over an issue", row(issue, queued: true) == .waitingToStart)
        check("4>6 a queued start over ready", row(install: .ready, queued: true) == .waitingToStart)
        // 5 over the rest
        check("5>6 an issue over ready", row(issue, install: .ready) == .needsAttention(.lowStorage))
        check("5>7 an issue over off", row(issue) == .needsAttention(.lowStorage))
        // 6 over 7
        check("6>7 ready over off", row(install: .ready) == .readyToStart && row() != .readyToStart)
        // a dismissed issue steps aside for the next rule down
        var dismissed = issue
        dismissed.issue?.dismissed = true
        check("a dismissed issue does not block ready", row(dismissed, install: .ready) == .readyToStart)
        check("a dismissed issue does not block a queued start", row(dismissed, queued: true) == .waitingToStart)
        // an install machine is never "disk missing": it has no disk yet
        check("an install with no disk file", row(installing, install: .downloading(percent: 0), files: gone) == .downloading(percent: 0))
    }

    static func controls() {
        typealias C = ListRowState.Control
        let table: [(ListRowState, C)] = [
            (.off(lastUsed: nil), .start), (.starting, .show), (.running, .show), (.shuttingDown(overdue: false), .none), (.shuttingDown(overdue: true), .forceStop),
            (.waitingToStart, .cancel), (.updatingAdditions, .show), (.settingUp, .show), (.locked, .unlock), (.stoppedUnexpectedly, .start),
            (.restartNeeded(.restartForSetup), .fix(.restartNow)), (.waitingWiFi, .cancelInstallation), (.waitingInternet, .cancelInstallation),
            (.waitingStorage(shortBy: 1), .cancelInstallation), (.waitingOther(other), .cancelInstallation), (.waitingDisk, .cancelInstallation),
            (.downloading(percent: 1), .cancelInstallation), (.onHold(done: 1, total: 2), .resume), (.openApp, .none), (.preparing(percent: 1), .cancelInstallation),
            (.finishing, .none), (.downloadStopped(InstallFailure(.other)), .resume), (.readyToStart, .start), (.setupStopped, .start),
            (.setupNeedsAttention, .show), (.setupNeedsPassword, .fix(.changeAccountDetails)), (.diskMissing, .remove),
            (.needsAttention(.noInternet), .fix(.tryAgain)), (.needsAttention(.stoppedAtStart), .fix(.details)), (.needsAttention(.folderUnreadable), .fix(.fixFolders)),
            (.needsAttention(.lowStorage), .fix(.freeUpSpace)), (.needsAttention(.needsNewerTuxedo), .none),
        ]
        for (state, control) in table { check("control of \(state)", state.control == control) }
    }
}
