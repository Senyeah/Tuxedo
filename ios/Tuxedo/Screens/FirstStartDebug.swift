// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import LocalAuthentication

/// Debug builds only (Release answers false and holds none of this): launch environment that puts each first-start view in each state.
///   TUX_UI_FS=starting|starting-slow|starting-stuck|tools-slow|account|account-desktop|tools-update|network|install-pct|install-min|slow-step|
///             ready|restart|fail-unlock|fail-apt|fail-account|fail-nocode|fail-network|fail-pw|fail-tools|fail-noanswer|change|saved-fail|saved-pw|saved-open
///   TUX_UI_FS_DESKTOP=plasma|xfce|none   the plan's desktop (default plasma where a desktop makes the state clearer)
///   TUX_UI_FS_OPEN=stop,skip,details,refused     opens the stop alert, the skip alert, the details
///   TUX_UI_FS_FAKE=happy|desktop|fail|refused|password   a real FirstStartSession against a made-up guest and Keychain (no engine)
enum FirstStartDebug {
    static func opens(_ what: String) -> Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["TUX_UI_FS_OPEN"]?.split(separator: ",").contains(Substring(what)) == true
        #else
        return false
        #endif
    }
}

#if DEBUG
extension FirstStartDebug {
    static var env: [String: String] { ProcessInfo.processInfo.environment }

    static var desktop: FirstStartPlan.Desktop? { env["TUX_UI_FS_DESKTOP"].flatMap(FirstStartPlan.Desktop.init(rawValue:)) }

    static func report(n: Int = 1, configured: Bool = false, network: Bool = true, image: String = "console", installed: [String: String] = ["tux-guest": "1.0"]) -> AdditionsReport {
        var caps = AdditionsCaps()
        caps.network = network
        caps.hostname = "debian"
        caps.image = image
        caps.installed = installed
        var account = AdditionsAccount()
        account.configured = configured
        caps.account = account
        return AdditionsReport(n: n, agent: "1.0", protocolVersion: 1, caps: caps)
    }

    static let versions = AdditionsVersions(additions: "1", protocolVersion: 1, packages: ["tux-guest": "1.0"], optional: [], built: "")

    /// A runner driven to a state with the real events, so a screenshot shows what the rules give.
    static func runner(_ key: String, desktop requested: FirstStartPlan.Desktop?) -> FirstStartRunner? {
        let wantsDesktop = ["network", "install-pct", "install-min", "slow-step", "restart", "fail-apt", "fail-network"].contains(key)
        let desktop = requested ?? (wantsDesktop ? .plasma : .none)
        let name = desktop == .plasma ? "Debian Plasma" : desktop == .xfce ? "Debian Xfce" : "Debian Terminal"
        let plan = FirstStartPlan(userName: "tux", hostName: "debian-test", desktop: desktop)
        guard var r = FirstStartRunner(plan: plan, machineName: name, device: Device.name, makeID: { "j-debug" }) else { return nil }
        var t: TimeInterval = 0
        func tick(_ dt: TimeInterval) { t += dt; _ = r.tick(now: t) }
        func send(_ e: AdditionsEvent) { _ = r.event(e, agentReady: true, now: t) }
        func step(_ i: Int, _ s: AdditionsStepStatus, _ msg: String = "", code: String? = nil, pct: Int? = nil) {
            send(.step(job: "j-debug", index: i, status: s, message: msg, code: code, pct: pct))
        }
        func toJob(_ rep: AdditionsReport = report(), tools: Bool = false) {
            _ = r.start(now: t)
            r.secret(.found)
            send(.report(rep))
            _ = r.agentReady(report: tools ? report(n: 2, installed: ["tux-guest": "0.9"]) : report(n: 2), versions: versions, now: t)
            send(.ack(job: "j-debug"))
        }
        func okThroughHost() { step(0, .running); step(0, .ok); step(1, .running); step(1, .ok) }
        switch key {
        case "starting": _ = r.start(now: t); tick(5)
        case "starting-slow": _ = r.start(now: t); tick(61)
        case "starting-stuck": _ = r.start(now: t); tick(151)
        case "tools-slow": _ = r.start(now: t); send(.report(report())); tick(61)
        case "account": toJob(); step(0, .running, "Setting up the account"); tick(8)
        case "account-desktop": toJob(report(image: "desktop")); step(0, .running); tick(3)
        case "tools-update": toJob(tools: true); step(0, .running, "Installing"); tick(30)
        case "network": toJob(); okThroughHost(); step(2, .running, "Waiting for the internet"); tick(40)
        case "install-pct":
            toJob(); okThroughHost(); step(2, .running, "Installing", pct: 42)
            send(.log(job: "j-debug", text: "$ apt-get install --no-install-recommends -y plasma-desktop\nNeed to get 412 MB of archives.\n"))
            for i in 1...40 { send(.log(job: "j-debug", text: "Get:\(i) https://deb.debian.org/debian trixie/main arm64 libkf6-\(i) arm64 6.13.0-2 [\(i * 37) kB]\n")) }
            tick(300)
        case "install-min": toJob(); okThroughHost(); step(2, .running, "Installing"); tick(250)
        case "slow-step": toJob(); okThroughHost(); step(2, .running, "Installing"); tick(660)
        case "ready":
            toJob(); okThroughHost()
            if desktop != .none { step(2, .running); step(2, .ok) }
            _ = r.event(.done(job: "j-debug", ok: true, reboot: false, info: AdditionsDoneInfo()), agentReady: true, now: t)
        case "restart":
            toJob(); okThroughHost(); step(2, .running); step(2, .ok)
            _ = r.event(.done(job: "j-debug", ok: true, reboot: true, info: AdditionsDoneInfo()), agentReady: true, now: t)
        case "fail-apt", "fail-network":
            toJob(); okThroughHost(); step(2, .running)
            let code = key == "fail-apt" ? "apt" : "no_network"
            step(2, .failed, "failed", code: code)
            send(.done(job: "j-debug", ok: false, reboot: false, info: AdditionsDoneInfo()))
            toRetry(&r, &t, code: code)
        case "fail-account":
            toJob(); step(0, .running); step(0, .failed, "refused", code: "account_refused"); step(1, .skipped)
            send(.done(job: "j-debug", ok: false, reboot: false, info: AdditionsDoneInfo()))
        case "fail-nocode":
            toJob(); okThroughHost(); step(2, .running); step(2, .failed, "No network")
            send(.done(job: "j-debug", ok: false, reboot: false, info: AdditionsDoneInfo()))
            toRetry(&r, &t, code: nil)
        case "fail-pw":
            _ = r.start(now: t); r.secret(.absent); send(.report(report()))
            _ = r.agentReady(report: report(n: 2), versions: versions, now: t)
        case "fail-unlock":
            _ = r.start(now: t); r.secret(.notRead); send(.report(report()))
            _ = r.agentReady(report: report(n: 2), versions: versions, now: t)
        case "fail-tools": _ = r.start(now: t); send(.report(report())); tick(121)
        case "fail-noanswer":
            _ = r.start(now: t); r.secret(.found); send(.report(report()))
            _ = r.agentReady(report: report(n: 2), versions: versions, now: t); tick(91)
        default: return nil
        }
        return r
    }

    /// The automatic try fails as well: the sheet shows after two attempts.
    private static func toRetry(_ r: inout FirstStartRunner, _ t: inout TimeInterval, code: String?) {
        guard case .jobSet = r.phase else { return }
        _ = r.event(.ack(job: "j-debug"), agentReady: true, now: t)
        _ = r.event(.step(job: "j-debug", index: 0, status: .running, message: "", code: nil, pct: nil), agentReady: true, now: t)
        _ = r.event(.step(job: "j-debug", index: 0, status: .failed, message: "failed", code: code, pct: nil), agentReady: true, now: t)
        _ = r.event(.done(job: "j-debug", ok: false, reboot: false, info: AdditionsDoneInfo()), agentReady: true, now: t)
    }
}

/// Shows the state named by TUX_UI_FS over the machine list.
struct FirstStartDebugPresenter: ViewModifier {
    @State private var item: Fixture? = {
        guard let key = FirstStartDebug.env["TUX_UI_FS"] else { return nil }
        return Fixture(key: key)
    }()
    @StateObject private var fake = FakeRun()

    struct Fixture: Identifiable { let key: String; var id: String { key } }

    func body(content: Content) -> some View {
        content
            .sheet(item: $item) { fixture in
                FixtureSheet(key: fixture.key)
            }
            .overlay { FakeSheetAnchor(session: fake.session).allowsHitTesting(false) }
            .task { fake.startIfAsked() }
    }
}

/// Watches the session itself, so the sheet follows its runner.
private struct FakeSheetAnchor: View {
    @ObservedObject var session: FirstStartSession

    var body: some View {
        Color.clear.sheet(isPresented: Binding(get: { session.panelShown }, set: { _ in })) {
            FirstStartPanel(session: session)
        }
        .overlay(alignment: .bottom) { FirstStartReopen(session: session) }
    }
}

struct FixtureSheet: View {
    let key: String

    var body: some View {
        NavigationStack {
            content.navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(key.hasPrefix("fail") || key.hasPrefix("saved") ? FirstStartText.close : FirstStartText.hide) {} } }
        }
        .presentationDetents([.large])
    }

    static let log = ["$ apt-get install plasma-desktop", "Get:96 deb.debian.org trixie/main arm64 kio6", "Err:97 deb.debian.org trixie/main arm64 kio6",
                      "  Could not connect to deb.debian.org:80", "E: Unable to fetch some archives"]

    @ViewBuilder private var content: some View {
        let desktop = FirstStartDebug.desktop
        if key == "change" {
            ChangeAccountDetailsSheet(machineName: "Debian Terminal", userName: "sam", blocked: ["sam"]) { _, _ in true }
        } else if key.hasPrefix("saved") {
            let d = desktop ?? .plasma
            let plan = savedPlan(d, key: key)
            let reason = key == "saved-open" ? FirstStartText.toolsNotReady : nil
            if let sheet = SetupSheet.saved(plan: plan, machineName: "Debian Plasma", passwordMissing: key == "saved-pw", reason: reason, device: Device.name) {
                SetupPage(content: SetupContent(title: sheet.headline, subtitle: sheet.summary, rows: sheet.rows, log: [], mode: .failed(sheet)),
                          tryAgainLabel: FirstStartText.start)
            }
        } else if let runner = FirstStartDebug.runner(key, desktop: desktop) {
            SetupPage(content: page(runner))
        } else {
            ContentUnavailableView("No such state", systemImage: "questionmark")
        }
    }

    private func page(_ runner: FirstStartRunner) -> SetupContent {
        var c = SetupContent.live(runner, restartRefused: FirstStartDebug.opens("refused"))
        if key.hasPrefix("fail") { c.log = Self.log }
        return c
    }

    private func savedPlan(_ d: FirstStartPlan.Desktop, key: String) -> FirstStartPlan {
        var p = FirstStartPlan(userName: "tux", hostName: "debian-plasma", desktop: d)
        if key == "saved-pw" || key == "saved-open" { return p }
        p.steps[0].status = .done
        p.steps[1].status = .done
        if p.steps.count > 2 { p.steps[2].status = .failed; p.steps[2].code = "no_network"; p.steps[2].attempts = 2 }
        return p
    }
}

// MARK: A real session against a made-up guest

/// A guest that answers on a timeline: the real FirstStartSession runs against it with no engine.
@MainActor
final class FakeGuest: FirstStartGuest {
    enum Scenario: String { case happy, desktop, fail, refused, password, unlock, close, stop }

    let scenario: Scenario
    var hasMedia: Bool { true }
    private(set) var agentReady = false
    private(set) var guestReport: AdditionsReport?
    var guestVersions: AdditionsVersions? { FirstStartDebug.versions }
    var eventSink: (([AdditionsEvent]) -> Void)?
    private(set) var inserted = 0
    private(set) var jobs: [AdditionsJob] = []
    private var attempt = 0

    init(_ scenario: Scenario) { self.scenario = scenario }

    private func log(_ text: String) { TuxLog.log("firststart-fake", text) }

    func boot() {
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guestReport = FirstStartDebug.report(n: 0)
            eventSink?([.report(guestReport!)])
            log("first report sent")
        }
    }

    func insertMedia() -> Bool {
        inserted += 1
        log("media in (\(inserted))")
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            agentReady = true
            guestReport = FirstStartDebug.report(n: 1)
            eventSink?([.report(guestReport!)])
            log("agent report sent")
        }
        return true
    }

    func askAgain() { log("asked the agent again") }
    func typeBootstrap() { log("typed the install command") }
    private var cancelled = false
    func cancelJob() { cancelled = true; log("job cancelled") }

    func sendJob(_ job: AdditionsJob) -> Bool {
        jobs.append(job)
        attempt += 1
        let hasPassword = (job.json() ?? "").contains("\"password\"")
        log("job set: \(job.steps.map(\.action).joined(separator: ",")), password present \(hasPassword)") // never the value
        let id = job.id
        let actions = job.steps.map(\.action)
        let attempt = attempt
        Task {
            @MainActor func step(_ i: Int, _ s: AdditionsStepStatus, _ msg: String = "", code: String? = nil, pct: Int? = nil) {
                eventSink?([.step(job: id, index: i, status: s, message: msg, code: code, pct: pct)])
            }
            func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
            await pause(0.8)
            cancelled = false
            eventSink?([.ack(job: id)])
            var ok = true
            var reboot = false
            for (i, action) in actions.enumerated() {
                step(i, .running, action)
                await pause(1)
                if cancelled {
                    step(i, .failed, "Cancelled")
                    ok = false
                    break
                }
                switch (scenario, action) {
                case (.refused, "user.setup"):
                    step(i, .failed, "refused", code: "account_refused")
                    for j in (i + 1)..<max(actions.count, i + 1) { step(j, .skipped) }
                    ok = false
                case (.fail, "desktop.install"):
                    for p in [20, 55, 80] { step(i, .running, "Installing", pct: p); await pause(0.7) }
                    step(i, .failed, "apt", code: "apt")
                    ok = false
                case (.desktop, "desktop.install"):
                    for p in [10, 35, 60, 90] {
                        step(i, .running, "Installing", pct: p)
                        await pause(0.7)
                        if cancelled { break }
                    }
                    if cancelled { step(i, .failed, "Cancelled"); ok = false; break }
                    step(i, .ok, "KDE Plasma is the desktop")
                    reboot = true
                default:
                    step(i, .ok, "Done")
                }
                if !ok { break }
            }
            _ = attempt
            eventSink?([.done(job: id, ok: ok, reboot: reboot, info: AdditionsDoneInfo())])
            log("job \(id) done ok \(ok)")
        }
        return true
    }
}

final class FakeSecrets: FirstStartSecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [UUID: String] = [:]
    private(set) var reads = 0
    /// The first read is refused, as a cancelled Face ID is: the item stays.
    private var refuseFirst: Bool

    init(machine: UUID, password: String?, refuseFirst: Bool = false) {
        if let password { items[machine] = password }
        self.refuseFirst = refuseFirst
    }

    func read(_ machine: UUID, reason: String, context: AnyObject?, silent: Bool) -> String? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        if refuseFirst {
            refuseFirst = false
            TuxLog.log("firststart-fake", "keychain read \(reads) refused")
            return nil
        }
        TuxLog.log("firststart-fake", "keychain read \(reads), silent \(silent), found \(items[machine] != nil)")
        return items[machine]
    }
    func exists(_ machine: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return items[machine] != nil }
    func delete(_ machine: UUID) {
        lock.lock(); defer { lock.unlock() }
        if items.removeValue(forKey: machine) != nil { TuxLog.log("firststart-fake", "keychain item deleted") }
    }
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        items[machine] = password
        TuxLog.log("firststart-fake", "keychain item written")
    }
}

@MainActor
final class FakeRun: ObservableObject {
    let session: FirstStartSession
    private let machineID = UUID()
    private let scenario: FakeGuest.Scenario?
    private var guest: FakeGuest?
    private var secrets: FakeSecrets?

    init() {
        let scenario = FirstStartDebug.env["TUX_UI_FS_FAKE"].flatMap(FakeGuest.Scenario.init(rawValue:))
        self.scenario = scenario
        let secrets = FakeSecrets(machine: machineID, password: scenario == .password ? nil : "made-up-pw-1", refuseFirst: scenario == .unlock)
        self.secrets = secrets
        var hooks = FirstStartHooks()
        hooks.saveLedger = { _, plan in TuxLog.log("firststart-fake", "ledger saved: \(plan?.steps.map { "\($0.id)=\($0.status.rawValue)" }.joined(separator: " ") ?? "none")") }
        hooks.setIssue = { _, reason, _ in TuxLog.log("firststart-fake", "issue \(reason?.rawValue ?? "cleared")") }
        hooks.dismissPrompt = { _ in TuxLog.log("firststart-fake", "account prompt dismissed") }
        hooks.keepAwake = { on in TuxLog.log("firststart-fake", "keep awake \(on)") }
        session = FirstStartSession(secrets: secrets, hooks: hooks, device: Device.name)
    }

    func startIfAsked() {
        guard let scenario, guest == nil else { return }
        let desktop: FirstStartPlan.Desktop = scenario == .desktop || scenario == .fail || scenario == .close || scenario == .stop ? .plasma : .none
        var machine = VirtualMachine(id: machineID, name: desktop == .none ? "Debian Terminal" : "Debian Plasma", ramMB: 2048, diskBytes: 1)
        machine.firstStart = FirstStartPlan(userName: "tux", hostName: "debian-test", desktop: desktop)
        let guest = FakeGuest(scenario == .close ? .fail : scenario == .unlock ? .happy : scenario == .stop ? .desktop : scenario)
        self.guest = guest
        TuxLog.log("firststart-fake", "begin \(scenario.rawValue)")
        _ = session.begin(machine: machine, guest: guest)
        guest.boot()
        drive(scenario)
    }

    /// What a finger would do, on a timeline, for the drives that need one.
    private func drive(_ scenario: FakeGuest.Scenario) {
        Task { [session] in
            func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
            switch scenario {
            case .unlock:
                await wait(9)
                TuxLog.log("firststart-fake", "sheet shows unlock: \(session.runner?.sheet?.primary == .unlock)")
                session.unlock()
            case .close:
                await wait(20)
                TuxLog.log("firststart-fake", "failure sheet shown: \(session.panelShown)")
                session.hidePanel()
                TuxLog.log("firststart-fake", "closed: shown \(session.panelShown), reopen offered \(session.canReopen)")
                await wait(5)
                session.showPanel()
                TuxLog.log("firststart-fake", "reopened: shown \(session.panelShown)")
            case .stop:
                await wait(9)
                TuxLog.log("firststart-fake", "stop pressed, panel shown \(session.panelShown)")
                session.stopSetup()
                await wait(3)
                TuxLog.log("firststart-fake", "after stop: runner nil \(session.runner == nil), panel shown \(session.panelShown), holds password \(session.holdsPassword)")
            default: break
            }
        }
    }
}

#Preview("Starting Linux") { FixtureSheet(key: "starting") }
#Preview("Linux has not answered") { FixtureSheet(key: "starting-stuck") }
#Preview("Account step") { FixtureSheet(key: "account") }
#Preview("Waiting for the internet") { FixtureSheet(key: "network") }
#Preview("Installing with a percent") { FixtureSheet(key: "install-pct") }
#Preview("Slow step") { FixtureSheet(key: "slow-step") }
#Preview("Ready") { FixtureSheet(key: "ready") }
#Preview("Failed: program") { FixtureSheet(key: "fail-apt") }
#Preview("Failed: account refused") { FixtureSheet(key: "fail-account") }
#Preview("Password gone") { FixtureSheet(key: "fail-pw") }
#Preview("Tools did not start") { FixtureSheet(key: "fail-tools") }
#Preview("Linux did not answer") { FixtureSheet(key: "fail-noanswer") }
#Preview("From the list") { FixtureSheet(key: "saved-fail") }
#Preview("Restart offer") { FixtureSheet(key: "restart") }
#Preview("Change account details") { FixtureSheet(key: "change") }
#endif
