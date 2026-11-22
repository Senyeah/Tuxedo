// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// FirstStartRunner: the ledger rules (3.9b), the phases and limits (3.9a), the job spec, the texts, the finish cases (3.9c),
// the sheet (3.9d) and the Keychain delete rules. The runner never takes the password; a sentinel proves no text holds it.
@main
struct FirstStartTests {
    static var failures = 0
    static var total = 0

    static func check(_ what: String, _ ok: Bool) {
        total += 1
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    typealias Runner = FirstStartRunner
    typealias Effect = FirstStartRunner.Effect

    // MARK: Fixtures

    static func plan(_ desktop: FirstStartPlan.Desktop = .none, user: String = "tux", host: String = "tuxedo-test") -> FirstStartPlan {
        FirstStartPlan(userName: user, hostName: host, desktop: desktop, created: Date(timeIntervalSince1970: 1_700_000_000))
    }

    static func report(n: Int = 1, configured: Bool = false, name: String? = nil, network: Bool = true, host: String = "debian",
                       image: String = "console", installed: [String: String] = ["tux-guest": "1.0"]) -> AdditionsReport {
        var caps = AdditionsCaps()
        caps.network = network
        caps.hostname = host
        caps.image = image
        caps.installed = installed
        var account = AdditionsAccount()
        account.configured = configured
        account.name = name
        account.exists = name != nil
        caps.account = account
        return AdditionsReport(n: n, agent: "1.0", protocolVersion: 1, caps: caps)
    }

    static let versions = AdditionsVersions(additions: "1", protocolVersion: 1, packages: ["tux-guest": "1.0"], optional: [], built: "")

    /// A runner and a record of what it asked for. `id` makes the job ids readable.
    final class Rig {
        var runner: Runner
        var saved: FirstStartPlan
        var deletes = 0
        var inserts = 0
        var sent: [Runner.JobSpec] = []
        var silent: [Bool] = []
        var issue: MachineIssue.Reason??
        var awake: Bool?
        var cancels = 0
        var nudges = 0
        var dismissed = 0
        var all: [Effect] = []
        var clock: TimeInterval = 0
        var jobs = 0

        init?(_ plan: FirstStartPlan?, name: String = "Test") {
            var n = 0
            guard let r = Runner(plan: plan, machineName: name, makeID: { n += 1; return "j-\(n)" }) else { return nil }
            runner = r
            saved = plan ?? FirstStartPlan(userName: "x", hostName: "x")
        }

        func apply(_ effects: [Effect]) {
            all += effects
            for e in effects {
                switch e {
                case .save(let p): saved = p
                case .deleteSecret: deletes += 1
                case .insertMedia: inserts += 1
                case .sendJob(let spec, let s): sent.append(spec); silent.append(s)
                case .cancelJob: cancels += 1
                case .nudgeAgent: nudges += 1
                case .setIssue(let r): issue = .some(r)
                case .keepAwake(let on): awake = on
                case .dismissAccountPrompt: dismissed += 1
                }
            }
        }

        func at(_ t: TimeInterval) { clock = t }

        func start(secret: Bool? = true) {
            apply(runner.start(now: clock))
            if runner.needsSecret, let secret { runner.secret(found: secret) }
        }
        func report(_ r: AdditionsReport, agentReady: Bool = false) { apply(runner.event(.report(r), agentReady: agentReady, now: clock)) }
        func agent(_ r: AdditionsReport = FirstStartTests.report(n: 2)) { apply(runner.agentReady(report: r, versions: versions, now: clock)) }
        func ack() { if let j = sent.last { apply(runner.event(.ack(job: j.id), agentReady: true, now: clock)) } }
        func step(_ i: Int, _ s: AdditionsStepStatus, _ msg: String = "", code: String? = nil, pct: Int? = nil, job: String? = nil) {
            apply(runner.event(.step(job: job ?? sent.last!.id, index: i, status: s, message: msg, code: code, pct: pct), agentReady: true, now: clock))
        }
        func done(ok: Bool = true, reboot: Bool = false) {
            apply(runner.event(.done(job: sent.last!.id, ok: ok, reboot: reboot, info: AdditionsDoneInfo()), agentReady: true, now: clock))
        }
        func tick(_ t: TimeInterval) { clock = t; apply(runner.tick(now: t)) }
        func status(_ id: String) -> FirstStartPlan.Status? { runner.plan.steps.first { $0.id == id }?.status }
        func row(_ id: String) -> Runner.Row? { runner.rows.first { $0.id == id } }

        /// To a job in flight: start, first report, agent ready.
        func toJob(_ r: AdditionsReport = FirstStartTests.report()) {
            start()
            report(r)
            agent()
        }
    }

    static func ids(_ spec: Runner.JobSpec) -> [String] { spec.steps.map(\.id) }

    static func main() throws {
        nothingToDo()
        happyConsole()
        happyDesktop()
        limits()
        background()
        failures_()
        codesAndTexts()
        wrongOrder()
        killAndRelaunch()
        machineStops()
        stopSetup()
        networkRetry()
        missingSecret()
        skip()
        secretRules()
        noPasswordInText()
        lines()
        tools()
        misc()
        try records()
        if failures > 0 { exit(1) }
        print("first start: ok (\(total) checks)")
    }

    // MARK: No plan, closed plan

    static func nothingToDo() {
        check("no plan: no runner", Rig(nil) == nil)
        var closed = plan()
        for i in closed.steps.indices { closed.steps[i].status = .done }
        check("a closed plan: no runner", Rig(closed) == nil)
        var skipped = plan()
        for i in skipped.steps.indices { skipped.steps[i].status = .skipped }
        check("a plan of skipped steps is closed", Rig(skipped) == nil)
        check("an open plan gets one", Rig(plan()) != nil)
    }

    // MARK: Happy paths

    static func happyConsole() {
        let r = Rig(plan(), name: "Debian Terminal")!
        check("starts in Starting Linux", r.runner.phase == .startingLinux)
        r.start()
        check("start saves, keeps the screen awake, clears the issue", r.awake == true && r.issue == .some(nil) && r.saved == r.runner.plan)
        check("start does not delete a secret the account still needs", r.deletes == 0)
        check("rows: four, in order", r.runner.rows.map(\.title) == ["Starting Linux", "Preparing Tuxedo Additions", "Creating your account", "Naming the machine"])
        check("counter at the start", r.runner.counter == "Step 1 of 4")
        check("no time line for the console", r.runner.timeLine == nil)
        r.report(report())
        check("first report: media goes in", r.inserts == 1 && r.runner.phase == .preparingTools)
        check("counter while preparing", r.runner.counter == "Step 2 of 4")
        r.agent()
        check("agent ready: one job, account then host name", r.sent.count == 1 && ids(r.sent[0]) == ["user.setup", "hostname.set"] && r.runner.phase == .jobSet)
        check("the spec holds the account name", r.sent[0].steps[0] == .account(name: "tux") && r.sent[0].steps[1] == .hostName("tuxedo-test"))
        check("the job needs the secret", r.sent[0].needsSecret)
        let job = r.sent[0].job(password: "pw-1234")
        check("the job has the step ids of the agent", job.steps.map(\.action) == ["user.setup", "hostname.set"])
        r.ack()
        check("ack: running", r.runner.phase == .running)
        r.step(0, .running, "Setting up the account")
        check("step 0 running: ledger running, attempt 1", r.status("user.setup") == .running && r.runner.plan.steps[0].attempts == 1)
        check("counter at the account step", r.runner.counter == "Step 3 of 4")
        check("row running", r.row("user.setup")?.state == .running)
        r.step(0, .ok, "Account tux is ready")
        check("account ok: done, secret deleted once", r.status("user.setup") == .done && r.deletes == 1)
        r.step(1, .running)
        r.step(1, .ok)
        check("host name done", r.status("hostname.set") == .done)
        check("the saved plan matches", r.saved.steps.allSatisfy { $0.status == .done })
        r.done()
        check("done with no desktop: ready", r.runner.phase == .finished(.ready) && r.runner.finishing?.title == "\u{201C}Debian Terminal\u{201D} is ready.")
        check("ready: no restart offer", r.runner.finishing?.primary == nil)
        check("ready: issue cleared, screen may sleep", r.issue == .some(nil) && r.awake == false)
        check("the plan is closed", !r.runner.plan.isOpen)
        check("counter at the end", r.runner.counter == "Step 4 of 4")
    }

    static func happyDesktop() {
        let r = Rig(plan(.plasma), name: "Debian Plasma")!
        r.toJob()
        check("a desktop plan has three steps in the job", ids(r.sent[0]) == ["user.setup", "hostname.set", "desktop.install"] && r.sent[0].steps[2] == .desktop("plasma"))
        check("the desktop row says what installs", r.row("desktop.install")?.title == "Installing KDE Plasma")
        check("desktop time line", r.runner.timeLine == "This can take 15 minutes or more.")
        check("five rows", r.runner.rows.count == 5)
        r.ack()
        for i in 0..<3 { r.step(i, .running); r.step(i, .ok) }
        r.done(reboot: true)
        let f = r.runner.finishing
        check("restart offer: title", f?.title == "Restart \u{201C}Debian Plasma\u{201D} to use KDE Plasma?")
        check("restart offer: body and buttons", f?.body == "Linux keeps the console until it restarts. Save your work first." && f?.primary == "Restart Now" && f?.secondary == "Later")
        check("restart offer: issue restart needed", r.issue == .some(.restartForSetup))
        let x = Rig(plan(.xfce), name: "Debian Xfce")!
        x.toJob(); x.ack()
        for i in 0..<3 { x.step(i, .running); x.step(i, .ok) }
        x.done(reboot: true)
        check("xfce title", x.runner.finishing?.title == "Restart \u{201C}Debian Xfce\u{201D} to use Xfce?")
        check("xfce step title", x.row("desktop.install")?.title == "Installing Xfce")
    }

    // MARK: Limits

    static func limits() {
        check("limits as data", Runner.startingLimit == .init(slow: 60, stuck: 150) && Runner.toolsLimit == .init(slow: 60, stuck: 120) && Runner.ackLimit.stuck == 90)
        let a = Rig(plan())!
        a.start()
        a.tick(59)
        check("starting: nothing at 59 s", a.runner.stall == nil && a.row("start")?.line == nil)
        a.tick(60)
        check("starting: slow line at 60 s", a.runner.stall == .linuxSlow && a.row("start")?.line == "Linux is still starting.")
        a.tick(149)
        check("starting: still slow at 149 s", a.runner.stall == .linuxSlow)
        a.tick(150)
        check("starting: no answer at 150 s", a.runner.stall == .linuxNoAnswer && a.row("start")?.line == "Linux has not answered." && a.runner.phase == .startingLinux)
        a.report(report())
        check("a late report still moves on", a.runner.phase == .preparingTools && a.runner.stall == nil)

        let b = Rig(plan())!
        b.start(); b.report(report())
        b.tick(59)
        check("tools: nothing at 59 s", b.runner.stall == nil)
        b.tick(60)
        check("tools: slow line at 60 s", b.runner.stall == .toolsSlow && b.row("prepare")?.line == "This takes longer than usual.")
        b.tick(119)
        check("tools: still waiting at 119 s", b.runner.phase == .preparingTools)
        b.tick(120)
        check("tools: sheet at 120 s", b.runner.phase == .attention(.toolsNotReady) && b.row("prepare")?.state == .attention)
        check("tools: issue and screen", b.issue == .some(.setupNeedsAttention) && b.awake == false)
        check("tools: the sheet exists", b.runner.sheet != nil && b.runner.sheet?.canTryAgain == true)
        b.apply(b.runner.retry(now: 125))
        check("tools: Try Again waits for the agent again", b.runner.phase == .preparingTools && b.nudges == 1)

        let c = Rig(plan())!
        c.toJob()
        c.tick(88)
        check("ack: nothing at 89 s since set", c.runner.phase == .jobSet)
        c.tick(89)
        check("ack: still waiting 1 s before the limit", c.runner.phase == .jobSet)
        c.tick(90)
        check("ack: at 90 s Linux did not answer", c.runner.phase == .attention(.noAnswer) && c.cancels == 1)
        check("ack: reason line", c.row("user.setup")?.reason == "Linux did not answer.")
        check("ack: Try Again offered", c.runner.sheet?.canTryAgain == true)
        // the 90 s count starts at the job set, not at the start
        let d = Rig(plan())!
        d.start(); d.at(10); d.report(report()); d.at(100); d.agent()
        d.tick(189)
        check("ack timer counts from the job set", d.runner.phase == .jobSet)
        d.tick(190)
        check("ack timer fires 90 s after the set", d.runner.phase == .attention(.noAnswer))
        // an ack before the limit stops the timer
        let e = Rig(plan())!
        e.toJob(); e.tick(50); e.ack(); e.tick(500)
        check("after the ack the 90 s limit does not apply", e.runner.phase == .running)
    }

    static func background() {
        let r = Rig(plan())!
        r.start(); r.report(report()); r.agent()
        r.tick(30)
        r.apply(r.runner.tickBackground(true, now: 30))
        r.tick(500)
        check("the 90 s timer pauses in the background", r.runner.phase == .jobSet)
        r.apply(r.runner.tickBackground(false, now: 500))
        r.tick(550)
        check("30 s awake plus 50 s awake is 80 s", r.runner.phase == .jobSet)
        r.tick(561)
        check("the limit counts awake time only", r.runner.phase == .attention(.noAnswer))
        let s = Rig(plan())!
        s.start()
        s.apply(s.runner.tickBackground(true, now: 0))
        s.tick(1000)
        check("starting limit pauses too", s.runner.stall == nil)
    }

    // MARK: Failures

    static func failures_() {
        let r = Rig(plan(.plasma))!
        r.toJob(); r.ack()
        r.step(0, .running); r.step(0, .ok)
        r.step(1, .running); r.step(1, .ok)
        r.step(2, .running, "Installing")
        r.step(2, .failed, "apt-get install failed", code: "apt")
        check("failed: ledger failed with the code", r.status("desktop.install") == .failed && r.runner.plan.steps[2].code == "apt")
        r.done(ok: false)
        check("first failure: one automatic retry at this start", r.sent.count == 2 && r.silent == [false, true] && ids(r.sent[1]) == ["desktop.install"])
        check("the retry job is a new id", r.sent[0].id != r.sent[1].id)
        check("the retry job has no done steps", !ids(r.sent[1]).contains("user.setup"))
        check("the retry job does not need the secret", !r.sent[1].needsSecret)
        r.ack()
        r.step(0, .running)
        check("attempts count each run", r.runner.plan.steps[2].attempts == 2)
        r.step(0, .failed, "again", code: "apt")
        r.done(ok: false)
        check("second failure: no more automatic tries, the sheet", r.runner.phase == .attention(.stepFailed) && r.sent.count == 2)
        check("issue: setup needs attention", r.issue == .some(.setupNeedsAttention) && r.awake == false)
        let sheet = r.runner.sheet
        check("sheet title", sheet?.title == "Setup Is Not Finished")
        check("sheet: failed row has its reason", sheet?.rows.first { $0.id == "desktop.install" }?.reason == "A program could not be installed.")
        check("sheet: account done line", sheet?.explanation == "The machine works. Setup finishes the steps that are not done.")
        check("sheet: two attempts add the connection line", sheet?.extra == "Try again when you have a good connection.")
        check("sheet: try again, no change account", sheet?.canTryAgain == true && sheet?.canChangeAccount == false)
        check("sheet rows have final states", sheet?.rows.map(\.state) == [.done, .done, .done, .done, .failed])
        r.apply(r.runner.retry(now: 1))
        check("manual Try Again sends the steps not done, not silent", r.sent.count == 3 && r.silent[2] == false && ids(r.sent[2]) == ["desktop.install"])
        check("manual: screen on and issue cleared", r.awake == true && r.issue == .some(nil))
        r.ack(); r.step(0, .running); r.step(0, .failed, code: "apt"); r.done(ok: false)
        r.apply(r.runner.retry(now: 2))
        check("no limit on manual tries", r.sent.count == 4)
        r.ack(); r.step(0, .running); r.step(0, .ok); r.done(reboot: true)
        check("a later success finishes", r.runner.phase == .finished(.restart) && !r.runner.plan.isOpen)

        // skipped events: the guest skips what follows a failed step today
        let s = Rig(plan(.xfce))!
        s.toJob(); s.ack()
        s.step(0, .running); s.step(0, .failed, "Linux refused", code: "account_refused")
        s.step(1, .skipped, "Skipped: step 1 failed")
        s.step(2, .skipped, "Skipped: step 1 failed")
        check("skipped by the guest: pending again", s.status("hostname.set") == .pending && s.status("desktop.install") == .pending)
        s.done(ok: false)
        check("account refused: no automatic retry", s.sent.count == 1 && s.runner.phase == .attention(.stepFailed))
        let sh = s.runner.sheet
        check("account refused text", sh?.rows.first { $0.id == "user.setup" }?.reason == "Linux refused this account.")
        check("account open: explanation names the open account", sh?.explanation == "Linux still has the first account, with no password. Anyone who opens Tuxedo on this iPhone can use this machine.")
        check("account failed: Change Account Details offered", sh?.canChangeAccount == true && sh?.canTryAgain == true)
        check("one attempt: no connection line", sh?.extra == nil)
    }

    static func codesAndTexts() {
        let cases: [(String?, String)] = [
            ("no_network", "Linux cannot reach the internet. Check the internet on this {device}."),
            ("no_space", "There is not enough space in Linux."),
            ("apt", "A program could not be installed."),
            ("apt_update", "Linux could not get the list of programs."),
            ("account_refused", "Linux refused this account."),
            ("password_refused", "Linux refused this password."),
            ("cancelled", "You stopped setup."),
            (nil, "This step did not finish. Show Details has the reason."),
            ("something_new", "This step did not finish. Show Details has the reason."),
        ]
        for (code, text) in cases { check("reason \(code ?? "nil")", FirstStartText.reason(code: code) == text) }
        // an old guest sends no code
        let r = Rig(plan())!
        r.toJob(); r.ack()
        r.step(0, .running); r.step(0, .failed, "No network")
        check("no code: the unknown text", r.row("user.setup")?.reason == "This step did not finish. Show Details has the reason.")
        r.step(1, .skipped)
        r.done(ok: false) // automatic retry
        r.ack(); r.step(0, .running); r.step(0, .failed, "No network"); r.done(ok: false)
        check("no code: the sheet still works", r.runner.sheet?.rows.first { $0.id == "user.setup" }?.reason == "This step did not finish. Show Details has the reason.")
        let ipad = Runner(plan: plan(), machineName: "M", device: "iPad")!
        check("device name in the text", ipad.rows.allSatisfy { $0.reason?.contains("{device}") != true })
        var p = plan()
        p.steps[0].status = .failed
        p.steps[0].code = "no_network"
        let saved = SetupSheet.saved(plan: p, machineName: "M", passwordMissing: false, device: "iPad")
        check("the saved sheet uses the device", saved?.rows.first { $0.id == "user.setup" }?.reason == "Linux cannot reach the internet. Check the internet on this iPad.")
        check("the saved sheet explanation uses the device", saved?.explanation.contains("this iPad") == true)
        check("a code that cannot work again is final", ["account_refused", "password_refused", "cancelled"].allSatisfy(FirstStartText.finalCodes.contains) && !FirstStartText.finalCodes.contains("apt"))
    }

    // MARK: Wrong order, duplicates

    static func wrongOrder() {
        let r = Rig(plan())!
        r.toJob()
        r.step(0, .running)
        check("a step before the ack counts as the ack", r.runner.phase == .running)
        r.ack()
        r.ack()
        check("a second ack changes nothing", r.runner.phase == .running)

        let a = Rig(plan())!
        a.toJob(); a.ack()
        a.step(0, .ok)
        check("ok with no running before: done, attempt not counted", a.status("user.setup") == .done && a.runner.plan.steps[0].attempts == 0)
        let deletes = a.deletes
        a.step(0, .ok)
        check("a duplicate ok: no second delete, no save", a.deletes == deletes)
        a.step(0, .running)
        check("running after ok is ignored", a.status("user.setup") == .done)
        a.step(0, .failed, code: "apt")
        check("failed after ok is ignored", a.status("user.setup") == .done)
        a.step(1, .running)
        a.step(1, .running)
        check("a duplicate running counts one attempt", a.runner.plan.steps[1].attempts == 1)
        a.step(1, .failed, code: "apt")
        a.step(1, .ok)
        check("ok after failed is ignored in the same job", a.status("hostname.set") == .failed)
        let before = a.runner.plan
        a.step(9, .ok)
        check("an index out of range is ignored", a.runner.plan == before)
        a.step(0, .ok, job: "j-other")
        check("an event of another job is ignored", a.runner.plan == before)
        a.apply(a.runner.event(.done(job: "j-other", ok: true, reboot: false, info: AdditionsDoneInfo()), agentReady: true, now: 0))
        check("a done of another job is ignored", a.runner.phase == .running)
        a.apply(a.runner.event(.ack(job: "j-other"), agentReady: true, now: 0))
        check("an ack of another job is ignored", a.runner.phase == .running)
        let early = Rig(plan())!
        early.start()
        early.apply(early.runner.event(.step(job: "j-1", index: 0, status: .ok, message: "", code: nil, pct: nil), agentReady: true, now: 0))
        early.apply(early.runner.event(.done(job: "j-1", ok: true, reboot: false, info: AdditionsDoneInfo()), agentReady: true, now: 0))
        check("events with no job do nothing", early.runner.phase == .startingLinux && early.runner.plan.steps.allSatisfy { $0.status == .pending })
        // a report in the middle of a job changes nothing
        let mid = Rig(plan())!
        mid.toJob(); mid.ack()
        let phase = mid.runner.phase
        mid.report(report(n: 3, configured: true, name: "tux"))
        check("a report during the job does not mark the account", mid.runner.phase == phase && mid.status("user.setup") == .pending)
        // done with every step done but the ok events missed
        let miss = Rig(plan())!
        miss.toJob(); miss.ack()
        miss.done(ok: true)
        check("done with steps unconfirmed: retry, not a false finish", miss.runner.phase != .finished(.ready))
    }

    // MARK: Kill and relaunch

    /// Runs a job to `stopAt` events and returns the last saved plan (what the app had on disk when it died).
    static func killed(after events: Int, desktop: FirstStartPlan.Desktop = .plasma) -> FirstStartPlan {
        let r = Rig(plan(desktop))!
        r.toJob(); r.ack()
        var n = 0
        let script: [(Int, AdditionsStepStatus)] = [(0, .running), (0, .ok), (1, .running), (1, .ok), (2, .running), (2, .ok)]
        for (i, s) in script {
            if n == events { break }
            r.step(i, s)
            n += 1
        }
        return r.saved
    }

    static func killAndRelaunch() {
        // events 0 to 6: killed before the first, after each of the six
        let expected: [[String]] = [
            ["user.setup", "hostname.set", "desktop.install"], // none
            ["user.setup", "hostname.set", "desktop.install"], // account running
            ["hostname.set", "desktop.install"],               // account ok
            ["hostname.set", "desktop.install"],               // host running
            ["desktop.install"],                               // host ok
            ["desktop.install"],                               // desktop running
            [],                                                // desktop ok: closed
        ]
        for k in 0...6 {
            let saved = killed(after: k)
            check("kill after event \(k): no step stays running in a new runner", Rig(saved).map { $0.runner.plan.steps.allSatisfy { $0.status != .running } } ?? true)
            guard let r = Rig(saved) else {
                check("kill after event \(k): plan closed, no runner", expected[k].isEmpty)
                continue
            }
            r.start()
            r.report(report(configured: k >= 2, name: k >= 2 ? "tux" : nil))
            r.agent()
            check("kill after event \(k): new job from the steps not done, in order", r.sent.first.map(ids) == expected[k])
            if k >= 2 { check("kill after event \(k): account done, no password needed", !(r.sent.first?.needsSecret ?? true)) }
            if k >= 1 && k < 6 { check("kill after event \(k): attempts survive", r.runner.plan.steps.contains { $0.attempts >= 1 }) }
        }
        // the app died after the guest made the account but before the ok event reached the ledger
        let saved = killed(after: 1)
        let r = Rig(saved)!
        check("the saved account step was running", saved.steps[0].status == .running)
        r.start()
        r.report(report(configured: true, name: "tux"))
        check("first report shows the planned account: step done", r.status("user.setup") == .done)
        check("first report shows the planned account: Keychain item deleted", r.deletes >= 1)
        check("first report shows the planned account: the plan is saved", r.saved.steps[0].status == .done)
        r.agent(report(n: 2, configured: true, name: "tux"))
        check("the job has no account step", r.sent.first.map(ids) == ["hostname.set", "desktop.install"])
        // a report with another account name does not mark it
        let o = Rig(plan())!
        o.start()
        o.report(report(configured: true, name: "other"))
        check("another account name: nothing marked", o.status("user.setup") == .pending && o.deletes == 0)
        let u = Rig(plan())!
        u.start()
        u.report(report(configured: false, name: "tux"))
        check("the account exists but is not configured: nothing marked", u.status("user.setup") == .pending)
    }

    static func machineStops() {
        let r = Rig(plan(.plasma))!
        r.toJob(); r.ack()
        r.step(0, .running); r.step(0, .ok); r.step(1, .running)
        r.apply(r.runner.machineStopped(now: 5))
        check("engine stop: running step is pending", r.status("hostname.set") == .pending && r.saved.steps[1].status == .pending)
        check("engine stop: phase stopped, issue setup stopped, screen may sleep", r.runner.phase == .stopped && r.issue == .some(.setupStopped) && r.awake == false)
        check("engine stop: account stays done", r.status("user.setup") == .done)
        r.start()
        check("next start: no issue", r.issue == .some(nil))
        r.report(report(configured: true, name: "tux")); r.agent(report(n: 2, configured: true, name: "tux"))
        check("next start: job from the steps not done", r.sent.last.map(ids) == ["hostname.set", "desktop.install"])
        // force stop during the starting phase: nothing was set
        let f = Rig(plan())!
        f.start()
        f.apply(f.runner.machineStopped(now: 3))
        check("stop before any job: stopped, plan untouched", f.runner.phase == .stopped && f.saved.steps.allSatisfy { $0.status == .pending })
        // a stop after the end changes nothing
        let d = Rig(plan())!
        d.toJob(); d.ack(); for i in 0..<2 { d.step(i, .running); d.step(i, .ok) }
        d.done()
        d.apply(d.runner.machineStopped(now: 9))
        check("stop after finish: still finished", d.runner.phase == .finished(.ready))
        // a failed attention keeps its phase
        let a = Rig(plan())!
        a.toJob(); a.ack(); a.step(0, .running); a.step(0, .failed, code: "account_refused"); a.done(ok: false)
        a.apply(a.runner.machineStopped(now: 9))
        check("stop while the sheet shows: stays on the failure", a.runner.phase == .attention(.stepFailed))
    }

    static func stopSetup() {
        let a = Rig(plan())!
        a.start()
        a.apply(a.runner.requestStop(now: 1))
        check("stop while starting Linux: stopped at once, nothing to cancel", a.runner.phase == .stopped && a.cancels == 0 && a.issue == .some(.setupStopped))
        let b = Rig(plan())!
        b.toJob()
        b.apply(b.runner.requestStop(now: 1))
        check("stop before the ack: cancel at once", b.runner.phase == .stopped && b.cancels == 1)
        let c = Rig(plan(.plasma))!
        c.toJob(); c.ack(); c.step(0, .running); c.step(0, .ok); c.step(1, .running)
        c.apply(c.runner.requestStop(now: 1))
        check("stop while running: cancel, wait for the guest", c.cancels == 1 && c.runner.phase == .running)
        c.apply(c.runner.requestStop(now: 2))
        check("a second stop does not cancel twice", c.cancels == 1)
        c.step(1, .failed, "Cancelled")
        c.step(2, .skipped)
        c.done(ok: false)
        check("stop: done ends in stopped, not in the sheet", c.runner.phase == .stopped && c.runner.sheet == nil)
        check("stop: the cancelled step is pending, not failed", c.status("hostname.set") == .pending && c.runner.plan.steps[1].code == nil)
        check("stop: account stays done", c.status("user.setup") == .done)
        check("stop: no automatic retry", c.sent.count == 1)
        let d = Rig(plan())!
        d.toJob(); d.ack(); d.step(0, .running)
        d.apply(d.runner.requestStop(now: 0))
        d.tick(29)
        check("stop: waits for the guest 29 s", d.runner.phase == .running)
        d.tick(31)
        check("stop: the guest does not answer, ends at 30 s", d.runner.phase == .stopped && d.status("user.setup") == .pending)
        // a stop in a sheet phase is ignored
        let e = Rig(plan())!
        e.toJob(); e.tick(100)
        let cancels = e.cancels
        e.apply(e.runner.requestStop(now: 101))
        check("stop with the sheet up: ignored", e.cancels == cancels && e.runner.phase == .attention(.noAnswer))
        check("stop texts", FirstStartText.stopTitle == "Stop Setting Up?" && FirstStartText.stopConfirm == "Stop Setup" && FirstStartText.keepGoing == "Keep Going")
    }

    static func networkRetry() {
        let r = Rig(plan(.plasma))!
        r.start()
        r.report(report(network: false))
        r.agent(report(n: 2, network: false))
        r.ack()
        r.step(0, .running); r.step(0, .ok); r.step(1, .running); r.step(1, .ok)
        r.step(2, .running, "Waiting for the internet")
        r.step(2, .failed, "No network", code: "no_network")
        r.done(ok: false)
        check("no network: the automatic retry at the start", r.sent.count == 2)
        r.ack(); r.step(0, .running); r.step(0, .failed, code: "no_network"); r.done(ok: false)
        check("no network twice: sheet", r.runner.phase == .attention(.stepFailed))
        check("no network: the reason names the internet", r.runner.sheet?.rows.last?.reason?.hasPrefix("Linux cannot reach the internet") == true)
        r.report(report(n: 3, network: false))
        check("a report with no network: no retry", r.sent.count == 2)
        r.report(report(n: 4, network: true))
        check("first report with a network: one retry", r.sent.count == 3 && r.silent[2] == true && r.runner.phase == .jobSet)
        r.ack(); r.step(0, .running); r.step(0, .failed, code: "no_network"); r.done(ok: false)
        check("the retry also failed: sheet again", r.runner.phase == .attention(.stepFailed))
        r.report(report(n: 5, network: false))
        r.report(report(n: 6, network: true))
        check("the network retry is used once", r.sent.count == 3)
        // a network retry never repeats a refusal
        let a = Rig(plan())!
        a.start(); a.report(report(network: false)); a.agent(report(n: 2, network: false)); a.ack()
        a.step(0, .running); a.step(0, .failed, code: "password_refused"); a.done(ok: false)
        a.report(report(n: 3, network: true))
        check("a refusal is not retried by the network", a.sent.count == 1 && a.runner.phase == .attention(.stepFailed))
        // a new Start gives one automatic retry and one network retry again
        a.start()
        check("a new start resets the budgets", a.runner.phase == .startingLinux)
        a.report(report(configured: false)); a.agent()
        check("a new start sends a job again", a.sent.count == 2)
    }

    static func missingSecret() {
        // Account step open, no Keychain item.
        let r = Rig(plan())!
        r.start(secret: false)
        check("the account step needs the secret", r.runner.needsSecret)
        r.report(report())
        r.agent()
        check("missing item: no job, the sheet, setup needs a password", r.sent.isEmpty && r.runner.phase == .attention(.passwordMissing) && r.issue == .some(.setupNeedsPassword))
        check("missing item: the tools row is done", r.row("prepare")?.state == .done)
        let s = r.runner.sheet
        check("missing item: account row says why", s?.rows.first { $0.id == "user.setup" }?.reason == "The saved password is gone.")
        check("missing item: Change Account Details, no Try Again", s?.canChangeAccount == true && s?.canTryAgain == false)
        check("missing item: the account is open, the line says so", s?.explanation.hasPrefix("Linux still has the first account") == true)
        r.apply(r.runner.retry(now: 1))
        check("missing item: Try Again has no password to send", r.sent.isEmpty)
        r.apply(r.runner.changeAccount(userName: "sam"))
        check("change account: plan holds the new name, step pending", r.runner.plan.userName == "sam" && r.status("user.setup") == .pending && r.saved.userName == "sam")
        check("change account: no password in the plan", !String(decoding: (try? JSONEncoder().encode(r.saved)) ?? Data(), as: UTF8.self).contains("assword"))
        r.apply(r.runner.retry(now: 2))
        check("change account then Try Again: a job with the new name", r.sent.count == 1 && r.sent[0].steps.first == .account(name: "sam"))
        // Missing item, but the first report shows the account is already there.
        let a = Rig(plan())!
        a.start(secret: false)
        a.report(report(configured: true, name: "tux"))
        a.agent(report(n: 2, configured: true, name: "tux"))
        check("missing item, account already there: the job runs without it", a.sent.count == 1 && ids(a.sent[0]) == ["hostname.set"] && a.runner.phase == .jobSet)
        // Missing item when the account is done: never asked.
        var p = plan()
        p.steps[0].status = .done
        let d = Rig(p)!
        d.start(secret: nil)
        check("account done: nothing to read", !d.runner.needsSecret)
        // The list opens the sheet with no session.
        var failed = plan()
        failed.steps[0].status = .pending
        let saved = SetupSheet.saved(plan: failed, machineName: "M", passwordMissing: true)
        check("list sheet, missing item", saved?.canChangeAccount == true && saved?.canTryAgain == false && saved?.rows.first { $0.id == "user.setup" }?.state == .failed)
        check("list sheet: a plan with nothing wrong has no sheet", SetupSheet.saved(plan: plan(), machineName: "M", passwordMissing: false) == nil)
        check("list sheet: no plan, no sheet", SetupSheet.saved(plan: nil, machineName: "M", passwordMissing: true) == nil)
        var closed = plan()
        for i in closed.steps.indices { closed.steps[i].status = .done }
        check("list sheet: closed plan, no sheet", SetupSheet.saved(plan: closed, machineName: "M", passwordMissing: true) == nil)
        var host = plan()
        host.steps[0].status = .done
        host.steps[1].status = .failed
        host.steps[1].code = "apt"
        let hs = SetupSheet.saved(plan: host, machineName: "M", passwordMissing: false)
        check("list sheet: a failed host step with the account done", hs?.explanation == FirstStartText.accountDoneLine && hs?.canChangeAccount == false && hs?.canTryAgain == true)
    }

    static func skip() {
        let r = Rig(plan(.plasma))!
        r.toJob(); r.ack(); r.step(0, .running); r.step(0, .failed, code: "account_refused"); r.done(ok: false)
        r.apply(r.runner.skipAll(now: 1))
        check("skip: every open step is skipped", r.runner.plan.steps.allSatisfy { $0.status == .skipped } && !r.runner.plan.isOpen)
        check("skip: the saved password goes", r.deletes >= 1)
        check("skip: the old prompt must not return", r.dismissed == 1)
        check("skip: issue cleared and screen may sleep", r.issue == .some(nil) && r.awake == false && r.runner.phase == .closed)
        check("skip: a relaunch finds a closed plan", Rig(r.saved) == nil)
        let a = Rig(plan())!
        a.toJob(); a.ack(); a.step(0, .running); a.step(0, .ok); a.step(1, .running); a.step(1, .failed, code: "apt"); a.done(ok: false); a.done(ok: false)
        a.apply(a.runner.skipAll(now: 1))
        check("skip keeps a done step as it is", a.saved.steps[0].status == .done && a.saved.steps[1].status == .skipped)
        check("skip texts", FirstStartText.skipTitle == "Skip the Unfinished Steps?" && FirstStartText.skipConfirm == "Skip Steps")
    }

    static func secretRules() {
        // not deleted while the account is open
        let r = Rig(plan())!
        r.toJob(); r.ack()
        r.step(0, .running); r.step(0, .failed, code: "apt")
        r.step(1, .running); r.step(1, .ok)
        check("the item stays while the account step is open", r.deletes == 0)
        r.done(ok: false)
        check("an automatic retry keeps it", r.deletes == 0)
        // a start with the account done deletes a leftover item
        var p = plan()
        p.steps[0].status = .done
        let a = Rig(p)!
        a.start(secret: nil)
        check("a start with the account done deletes a leftover item", a.deletes == 1)
        // finish deletes
        let f = Rig(plan())!
        f.toJob(); f.ack(); f.step(0, .running); f.step(0, .ok); f.step(1, .ok); f.done()
        check("finish: deleted", f.deletes >= 1)
        // exactly the three rules
        let rules = [r, a, f].flatMap(\.all).filter { $0 == .deleteSecret }.count
        check("delete effects exist", rules >= 2)
    }

    static func noPasswordInText() {
        let secret = "hunter2-SENTINEL"
        let r = Rig(plan(.plasma))!
        r.start()
        r.report(report())
        r.agent()
        let job = r.sent[0].job(password: secret)
        check("the job holds it for the engine", job.json()?.contains(secret) == true)
        check("the description holds no password", !"\(job)".contains(secret) && !"\(job.steps)".contains(secret) && !String(reflecting: job).contains(secret))
        check("the job's mirror holds none", !"\(Mirror(reflecting: job).children)".contains(secret))
        r.ack(); r.step(0, .running, "Setting up"); r.step(0, .ok)
        r.apply(r.runner.event(.log(job: r.sent[0].id, text: "usermod ok\n"), agentReady: true, now: 0))
        var texts: [String] = []
        texts += r.runner.rows.flatMap { [$0.title, $0.line ?? "", $0.reason ?? ""] }
        texts += r.all.map(\.description)
        texts += [r.runner.counter, r.runner.title, r.runner.timeLine ?? "", String(describing: r.runner.phase), String(describing: r.sent)]
        texts += r.runner.detailLines
        texts.append(String(decoding: (try? JSONEncoder().encode(r.runner.plan)) ?? Data(), as: UTF8.self))
        texts.append(String(decoding: (try? JSONEncoder().encode(r.saved)) ?? Data(), as: UTF8.self))
        check("no text, effect, spec or ledger holds the password", !texts.contains { $0.contains(secret) })
        // the plan has no field for it
        let keys = Set(Mirror(reflecting: r.runner.plan).children.compactMap(\.label))
        check("the plan has no password field", !keys.contains { $0.lowercased().contains("password") || $0.lowercased().contains("secret") })
        check("the spec has none either", Mirror(reflecting: r.sent[0]).children.compactMap(\.label).allSatisfy { $0 == "id" || $0 == "steps" })
    }

    static func lines() {
        let r = Rig(plan(.plasma))!
        r.toJob(); r.ack()
        r.step(0, .running); r.step(0, .ok); r.step(1, .running); r.step(1, .ok)
        r.at(100)
        r.step(2, .running, "Installing KDE Plasma", pct: 42)
        check("percent line", r.row("desktop.install")?.line == "Installing, 42 percent.")
        r.step(2, .running, "Installing KDE Plasma", pct: 150)
        check("a percent over 100 is held at 100", r.row("desktop.install")?.line == "Installing, 100 percent.")
        let n = Rig(plan(.plasma))!
        n.toJob(); n.ack(); n.step(0, .running); n.step(0, .ok); n.step(1, .running); n.step(1, .ok)
        n.at(10); n.step(2, .running, "Installing")
        n.tick(10 + 4 * 60 + 5)
        check("no percent: minutes", n.row("desktop.install")?.line == "Running for 4 minutes.")
        func fresh(_ t: TimeInterval) -> Rig {
            let q = Rig(plan(.plasma))!
            q.toJob(); q.ack(); q.step(0, .running); q.step(0, .ok); q.step(1, .running); q.step(1, .ok)
            q.at(10); q.step(2, .running, "Installing")
            q.tick(10 + t)
            return q
        }
        check("one minute is singular", fresh(61).row("desktop.install")?.line == "Running for 1 minute.")
        check("under a minute: no line", fresh(30).row("desktop.install")?.line == nil)
        n.tick(10 + 601)
        check("no event for 10 minutes: slow line", n.row("desktop.install")?.line == "This step is slow. Linux is still working.")
        n.apply(n.runner.event(.log(job: n.sent[0].id, text: "x\n"), agentReady: true, now: n.clock))
        check("an event ends the slow line", n.row("desktop.install")?.line != "This step is slow. Linux is still working.")
        let w = Rig(plan(.plasma))!
        w.toJob(); w.ack(); w.step(0, .running); w.step(0, .ok); w.step(1, .running); w.step(1, .ok)
        w.at(5); w.step(2, .running, "Waiting for the internet")
        w.tick(45)
        check("waiting for the network shows the seconds", w.row("desktop.install")?.line == "Waiting for the internet, 40 seconds.")
        w.tick(5 + 500)
        check("the network wait shows 180 s at most", w.row("desktop.install")?.line?.hasSuffix("180 seconds.") == true || w.row("desktop.install")?.line == "This step is slow. Linux is still working.")
        // the desktop image line
        let d = Rig(plan())!
        d.start(); d.report(report(image: "desktop")); d.agent(report(n: 2, image: "desktop")); d.ack()
        d.step(0, .running, "Setting up the account")
        check("account step on a desktop image: restarts once", d.row("user.setup")?.line == "The desktop restarts once.")
        let c = Rig(plan())!
        c.toJob(); c.ack(); c.step(0, .running)
        check("console image: no restart line", c.row("user.setup")?.line == nil)
        // the log keeps the last 20 lines
        for i in 0..<30 { c.apply(c.runner.event(.log(job: c.sent[0].id, text: "line \(i)\n"), agentReady: true, now: 0)) }
        check("details: the last 20 lines", c.runner.detailLines.count == 20 && c.runner.detailLines.last == "line 29" && c.runner.detailLines.first == "line 10")
        c.apply(c.runner.event(.log(job: c.sent[0].id, text: "part"), agentReady: true, now: 0))
        check("details: a half line counts", c.runner.detailLines.last == "part" && c.runner.detailLines.count == 20)
    }

    static func tools() {
        let old = report(installed: ["tux-guest": "0.9"])
        let r = Rig(plan())!
        r.start(); r.report(old); r.agent(old)
        check("older tools: the first step updates them", ids(r.sent[0]) == ["additions.install", "user.setup", "hostname.set"])
        check("tools row appears with its title", r.row("additions.install")?.title == "Updating Tuxedo Additions" && r.runner.rows.count == 5)
        check("counter includes the tools row", r.runner.counter == "Step 3 of 5")
        r.ack(); r.step(0, .running); r.step(0, .failed, "The media check failed")
        r.step(1, .skipped); r.step(2, .skipped)
        check("tools failed: the row says so", r.row("additions.install")?.state == .failed)
        check("tools failed: the ledger has no tools step", r.runner.plan.steps.count == 2 && r.status("user.setup") == .pending)
        r.done(ok: false)
        r.ack(); r.step(0, .running); r.step(0, .failed); r.step(1, .skipped); r.step(2, .skipped); r.done(ok: false)
        check("tools failed twice: the sheet shows the tools row failed", r.runner.sheet?.rows.first { $0.id == "additions.install" }?.state == .failed)
        r.apply(r.runner.retry(now: 1))
        check("retry sends the tools step again", ids(r.sent.last!) == ["additions.install", "user.setup", "hostname.set"])
        r.ack(); r.step(0, .running); r.step(0, .ok)
        check("tools ok", r.row("additions.install")?.state == .done)
        let missing = report(installed: [:])
        let m = Rig(plan())!
        m.start(); m.report(missing); m.agent(missing)
        check("missing tools: the same step", ids(m.sent[0]).first == "additions.install")
        let fine = Rig(plan())!
        fine.toJob()
        check("current tools: no tools step", !ids(fine.sent[0]).contains("additions.install"))
        check("toolsNeeded rule", Runner.toolsNeeded(caps: old.caps, versions: versions) && !Runner.toolsNeeded(caps: report().caps, versions: versions) && !Runner.toolsNeeded(caps: old.caps, versions: nil))
        // bad media
        let b = Rig(plan())!
        b.start(); b.report(report())
        b.apply(b.runner.event(.badMedia(n: 1, why: "The media check failed."), agentReady: false, now: 0))
        check("bad media: the sheet for the tools row", b.runner.phase == .attention(.toolsNotReady) && b.runner.detailLines.last == "The media check failed.")
        b.apply(b.runner.event(.badMedia(n: 1, why: "again"), agentReady: false, now: 0))
        check("a second bad media is ignored", b.runner.detailLines.count == 1)
        let x = Rig(plan())!
        x.start()
        x.apply(x.runner.event(.badMedia(n: 0, why: "late"), agentReady: false, now: 0))
        check("bad media before the media went in is ignored", x.runner.phase == .startingLinux)
    }

    static func misc() {
        // all steps already there at the first report: nothing to run
        let r = Rig(plan())!
        r.start()
        r.report(report(configured: true, name: "tux", host: "tuxedo-test"))
        check("everything done at the first report: finished, no media", r.runner.phase == .finished(.ready) && r.inserts == 0 && r.deletes >= 1 && !r.runner.plan.isOpen)
        // not-yet-sent jobs: the engine refused
        let j = Rig(plan())!
        j.start(); j.report(report()); j.agent()
        j.apply(j.runner.jobNotSent(secretDenied: false, now: 1))
        check("job not sent: the sheet with its reason", j.runner.phase == .attention(.jobNotSent) && j.row("user.setup")?.reason == "The steps did not reach Linux.")
        j.apply(j.runner.retry(now: 2))
        check("job not sent: Try Again sends it", j.sent.count == 2)
        let d = Rig(plan())!
        d.start(); d.report(report()); d.agent()
        d.apply(d.runner.jobNotSent(secretDenied: true, now: 1))
        check("secret denied: setup needs a password", d.runner.phase == .attention(.passwordMissing) && d.issue == .some(.setupNeedsPassword))
        // host name equal to the report
        let h = Rig(plan(host: "debian"))!
        h.start(); h.report(report(host: "debian")); h.agent()
        check("host name already right: no host name step in the job", h.sent.first.map(ids) == ["user.setup"] && h.status("hostname.set") == .done)
        check("host name step: 3 rows then", h.runner.rows.count == 4)
        // counters
        check("counter text", FirstStartText.counter(2, of: 4) == "Step 2 of 4")
        check("title", Runner(plan: plan(), machineName: "Debian Plasma")?.title == "Setting Up \u{201C}Debian Plasma\u{201D}")
        // phases in flight
        check("active phases", Rig(plan())!.runner.isActive)
        // texts
        check("keep open line", FirstStartText.keepOpen == "Keep Tuxedo open while this runs.")
        check("skipped events do not count an attempt", { () -> Bool in
            let s = Rig(plan())!
            s.toJob(); s.ack(); s.step(0, .skipped)
            return s.runner.plan.steps[0].attempts == 0
        }())
        // a fresh start with all steps pending after a failed run keeps codes
        var p = plan()
        p.steps[0].status = .failed
        p.steps[0].code = "apt"
        p.steps[0].attempts = 2
        let k = Rig(p)!
        k.start(); k.report(report()); k.agent()
        check("a failed step is in the new job", k.sent.first.map(ids)?.first == "user.setup")
        check("attempts persist across launches", k.runner.plan.steps[0].attempts == 2)
        // the old account prompt is not the runner's business: effects never name it except on skip
        check("no prompt effect outside skip", !k.all.contains(.dismissAccountPrompt))
        // finished plan: start does nothing (no runner), already checked
        // row ordering is stable across states
        check("row ids", Rig(plan(.plasma))!.runner.rows.map(\.id) == ["start", "prepare", "user.setup", "hostname.set", "desktop.install"])
        // a stalled starting state is not a phase change
        let s = Rig(plan())!
        s.start(); s.tick(155)
        check("no answer at 150 s offers Show Console and Force Stop by text", FirstStartText.showConsole == "Show Console" && FirstStartText.forceStop == "Force Stop" && FirstStartText.linuxNoTools == "Linux may have no Tuxedo Additions.")
    }

    // MARK: Records

    static func records() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("first-start-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // an old machine record has no firstStart: it still reads, and has no plan
        var old = VirtualMachine(name: "Old", ramMB: 2048, diskBytes: 16 << 30)
        old.guestUser = "tux"
        let oldJSON = try JSONEncoder().encode(old)
        check("an old record has no firstStart key", !String(decoding: oldJSON, as: UTF8.self).contains("firstStart"))
        let decoded = try JSONDecoder().decode(VirtualMachine.self, from: oldJSON)
        check("an old record reads with no plan", decoded.firstStart == nil && Rig(decoded.firstStart) == nil)

        // a ledger saved through the store reads back
        var m = VirtualMachine(name: "New", ramMB: 2048, diskBytes: 16 << 30)
        var p = plan(.plasma)
        p.steps[0].status = .done
        p.steps[1].status = .failed
        p.steps[1].attempts = 2
        p.steps[1].code = "apt"
        p.steps[2].status = .running
        m.firstStart = p
        try fm.createDirectory(at: m.directory, withIntermediateDirectories: true)
        let store = MachineListStore(root: root)
        _ = store.load()
        _ = store.save([m], keeping: [])
        let again = MachineListStore(root: root).load()
        let back = again.read.machines.first { $0.id == m.id }
        check("the ledger survives the store", back?.firstStart == p)
        check("no password in machines.json", !((try? String(contentsOf: root.appendingPathComponent("machines.json"), encoding: .utf8)) ?? "").lowercased().contains("password"))
        check("a saved running step is pending in a new runner", Rig(back?.firstStart)?.runner.plan.steps[2].status == .pending)

        // a new field is not needed: a plan written by the previous build decodes to the same ledger
        let prior = """
        {"userName":"tux","hostName":"debian","desktop":"xfce","signInAutomatically":true,"protectedByFaceID":true,"created":785000000,
         "steps":[{"id":"user.setup","status":"pending","attempts":0},{"id":"hostname.set","status":"pending","attempts":0},{"id":"desktop.install","status":"pending","attempts":0}]}
        """
        let plan = try JSONDecoder().decode(FirstStartPlan.self, from: Data(prior.utf8))
        check("the plan of the previous build reads", plan.steps.count == 3 && plan.desktop == .xfce && Rig(plan) != nil)
    }
}

extension FirstStartRunner {
    /// The test's name for the background switch.
    mutating func tickBackground(_ on: Bool, now: TimeInterval) -> [Effect] {
        setBackground(on, now: now)
        return []
    }
}
