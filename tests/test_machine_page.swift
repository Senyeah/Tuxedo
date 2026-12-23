// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// The machine page: which rows and actions each state shows, the SSH switch, the ports and the words.
enum Device { static let name = "iPhone" }

@main
struct MachinePageTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static func main() {
        states()
        rows()
        ssh()
        words()
        if failures > 0 { exit(1) }
        print("machine page: ok")
    }

    static let installs: [ListRowState] = [.waitingWiFi, .waitingInternet, .waitingStorage(shortBy: 1), .waitingOther(UUID()), .waitingDisk,
        .downloading(percent: 3), .onHold(done: 1, total: 2), .openApp, .preparing(percent: 4), .finishing, .cancelling,
        .downloadStopped(InstallFailure(.other))]
    static let setups: [ListRowState] = [.settingUp, .setupStopped, .setupNeedsAttention, .setupNeedsPassword,
        .needsAttention(.noInternet), .restartNeeded(.restartForSetup)]
    static let offs: [ListRowState] = [.off(lastUsed: nil), .off(lastUsed: Date()), .readyToStart, .stoppedUnexpectedly,
        .restartNeeded(.restartForAdditions), .needsAttention(.stoppedAtStart), .needsAttention(.folderUnreadable),
        .needsAttention(.lowStorage), .needsAttention(.needsNewerTuxedo), .needsAttention(.other)]

    static func plan(_ s: ListRowState, _ context: MachinePageContext = .list, installing: Bool = false, setupOpen: Bool = true) -> PagePlan {
        PagePlan(state: s, installing: installing, setupOpen: setupOpen, context: context)
    }

    static func states() {
        for s in installs {
            let p = plan(s)
            check("install \(s): the install view, no rows, no actions", p.body == .install && !p.rows && p.primary == .none && p.powers.isEmpty && p.end.isEmpty && !p.menuForceStop)
        }
        check("a record with an install is an install", plan(.off(lastUsed: nil), installing: true).body == .install)
        for s in setups { check("\(s): the setup view, rows stay", plan(s).body == .setup && plan(s).rows) }
        for s in setups where s != .settingUp { check("\(s): it can still be removed", plan(s).end.contains(.remove)) }
        for s in setups { check("\(s): no setup left, the machine's own page", plan(s, setupOpen: false).body == .none) }
        check("setting up without a first start: Show from the list", plan(.settingUp, setupOpen: false).primary == .show)
        check("setting up: Force Stop, no power buttons", plan(.settingUp).menuForceStop && plan(.settingUp).powers.isEmpty && plan(.settingUp).end.isEmpty)

        for s: ListRowState in [.running, .updatingAdditions] {
            let list = plan(s), session = plan(s, .session)
            check("\(s): figures and both power buttons", list.top == .live && list.powers == [.shutDown, .restart])
            check("\(s): Show from the list only", list.primary == .show && session.primary == .none)
            check("\(s): rows, no Duplicate, Export or Remove, Force Stop", list.rows && list.end.isEmpty && list.menuForceStop)
        }
        check("starting: no figures, no power buttons", plan(.starting).top == .held && plan(.starting).powers.isEmpty && !plan(.starting).menuForceStop)
        let waiting = plan(.shuttingDown(overdue: false)), overdue = plan(.shuttingDown(overdue: true))
        check("shutting down", waiting.powers.isEmpty && waiting.menuForceStop && waiting.end.isEmpty && waiting.rows)
        check("overdue: Force Stop", overdue.powers == [.forceStop])
        let locked = plan(.locked)
        check("locked: Unlock only", locked.primary == .unlock && !locked.rows && locked.powers.isEmpty && locked.end.isEmpty && !locked.menuForceStop)

        for s: ListRowState in [.off(lastUsed: nil), .readyToStart, .stoppedUnexpectedly] {
            let p = plan(s)
            check("\(s): Start, rows, the end actions", p.top == .off && p.primary == .start && p.rows && p.end == [.duplicate, .export, .remove])
        }
        for s in offs { check("\(s): off, no power, no Force Stop", plan(s).top == .off && plan(s).powers.isEmpty && !plan(s).menuForceStop && plan(s).end.contains(.remove)) }
        check("waiting to start: Cancel, no Remove", plan(.waitingToStart).primary == .cancel && plan(.waitingToStart).end.isEmpty)
        for job: MachineJob in [.exporting, .duplicating] {
            let p = plan(.busy(job))
            check("busy \(job): nothing to change", !p.rows && p.primary == .none && p.end.isEmpty && p.powers.isEmpty)
        }
        let missing = plan(.diskMissing)
        check("disk missing: Remove only", missing.primary == .remove && !missing.rows && missing.end == [.remove])
    }

    static func rows() {
        check("the six rows keep their order", PageRows.first + PageRows.rest == MachineRoute.allCases)
        check("over the picture: hardware, folders, network", PageRows.first == [.hardware, .folders, .network])
        check("hardware", PageRows.hardware(cpus: 4, ramMB: 8192) == "4 processors, 8 GB" && PageRows.hardware(cpus: 1, ramMB: 2560) == "1 processor, 2.5 GB")
        check("folders", PageRows.folders(0) == "None" && PageRows.folders(2) == "2")
        let web = PortForward(phonePort: 8080, guestPort: 80)
        check("network", PageRows.network([]) == "SSH off" && PageRows.network([web]) == "1 port" && PageRows.network([web, PortForward(phonePort: 2222, guestPort: 22)]) == "SSH on")
        check("screen", PageRows.screen(touch: true) == "Touch" && PageRows.screen(touch: false) == "Pointer")
        var caps = AdditionsCaps()
        check("additions: no report", PageRows.additions(caps: nil, versions: nil, legacy: false) == "No report yet")
        check("additions: not there", PageRows.additions(caps: caps, versions: nil, legacy: false) == "Not installed")
        caps.installed = ["tux-guest": "1.0"]
        check("additions: there", PageRows.additions(caps: caps, versions: nil, legacy: false) == "Up to date")
        check("additions: old machine", PageRows.additions(caps: caps, versions: nil, legacy: true) == "Older machine")
    }

    static func ssh() {
        var list: [PortForward] = []
        check("off with no rule", !SSHRules.isOn(list) && SSHRules.canTurnOn(list))
        SSHRules.turn(true, &list)
        check("on adds 2222 to 22", list.count == 1 && list[0].phonePort == 2222 && list[0].guestPort == 22 && list[0].name == "SSH" && SSHRules.isOn(list))
        let id = list[0].id
        SSHRules.turn(false, &list)
        check("off keeps the rule", list.count == 1 && !list[0].enabled && !SSHRules.isOn(list))
        SSHRules.turn(true, &list)
        check("on again enables the same rule", list.count == 1 && list[0].id == id && list[0].enabled)

        var taken = [PortForward(phonePort: 2222, guestPort: 80), PortForward(phonePort: 2223, guestPort: 81)]
        SSHRules.turn(true, &taken)
        check("the next free phone port", taken.count == 3 && taken[2].phonePort == 2224)
        var clash = [PortForward(phonePort: 2222, guestPort: 80), PortForward(phonePort: 2222, guestPort: 22, enabled: false)]
        SSHRules.turn(true, &clash)
        check("a rule whose port is taken moves", clash.count == 2 && clash[1].phonePort == 2223 && SSHRules.isOn(clash))
        var custom = [PortForward(name: "Shell", phonePort: 4000, guestPort: 22, enabled: false)]
        SSHRules.turn(true, &custom)
        check("a person's own SSH rule is kept", custom.count == 1 && custom[0].phonePort == 4000 && custom[0].enabled)

        let full = (0..<ForwardPolicy.maxRules).map { PortForward(phonePort: 3000 + $0, guestPort: 80) }
        var list16 = full
        SSHRules.turn(true, &list16)
        check("no room", !SSHRules.canTurnOn(full) && list16 == full)

        let two = [PortForward(phonePort: 2222, guestPort: 22, enabled: false), PortForward(phonePort: 2300, guestPort: 22)]
        check("the enabled rule stands for the switch", SSHRules.rule(two)?.phonePort == 2300)
        check("the others are the rest", SSHRules.others(two).map(\.phonePort) == [2222])

        var caps = AdditionsCaps()
        check("no report, nothing to offer", SSHRules.server(nil) == .unknown && SSHRules.server(caps) == .unknown)
        caps.ssh = AdditionsSSH()
        check("missing", SSHRules.server(caps) == .missing)
        func offer(_ running: Bool = true, media: Bool = true, job: Bool = false) -> SSHRules.Offer {
            SSHRules.offer(caps: caps, running: running, hasMedia: media, jobRunning: job)
        }
        check("off: start first", offer(false) == .startFirst)
        check("no media: nothing", offer(media: false) == .none)
        check("a job runs", offer(job: true) == .busy)
        check("no password: the wizard asks", offer() == .wizard)
        caps.account = AdditionsAccount(name: "tux", exists: true, passwordSet: true, configured: true)
        check("a password: the job runs", offer() == .install)
        caps.ssh?.passwordAuth = false
        check("keys only: the wizard asks", offer() == .wizard)
        caps.ssh?.installed = true
        check("installed and off is offered", SSHRules.server(caps) == .disabled)
        caps.ssh?.enabled = true
        check("ready: nothing", SSHRules.server(caps) == .ready && offer() == .none)
        caps.legacy = true
        check("an old machine: nothing", SSHRules.server(caps) == .unknown)
        check("the job", SSHRules.job(id: "j-1").json()?.contains("\"action\":\"ssh.configure\"") == true && SSHRules.job(id: "j-1").json()?.contains("\"port\":22") == true)
    }

    static func words() {
        check("one change", PendingText.title(1) == "1 change waits" && PendingText.title(2) == "2 changes wait")
        let started = VirtualMachine(name: "A", ramMB: 8192, diskBytes: 1)
        var now = started
        now.ramMB = 12288
        now.accel = true
        let p = PendingChanges.between(started: started, now: now, fallbackCpus: 4)
        check("the names of the changes", PendingText.names(p) == "Memory, Graphics Acceleration")
        check("the value in use", PendingText.now(.memory, started: started, fallbackCpus: 4) == "8 GB" && PendingText.now(.graphics, started: started, fallbackCpus: 4) == "off" && PendingText.now(.processors, started: started, fallbackCpus: 3) == "3")
        check("no note for a safe choice", PageText.memoryNotes(ramMB: 4096, suggestedGB: 6, startsWithMB: 4096, free: 1 << 34).isEmpty)
        check("two notes", PageText.memoryNotes(ramMB: 8192, suggestedGB: 6, startsWithMB: 4096, free: 1 << 33).count == 2)
        check("no room at all", PageText.memoryNotes(ramMB: 2048, suggestedGB: 6, startsWithMB: 0, free: 1).first == "Not enough free space to start")

        let now2 = Date(timeIntervalSince1970: 1_800_000_000)
        check("off today", PageText.off(since: now2, neverStarted: false, used: 4 << 30, total: 16 << 30, now: now2).hasSuffix("today · 4 of 16 GB"))
        check("off before", PageText.off(since: now2.addingTimeInterval(-3 * 86400), neverStarted: false, used: 0, total: 1, now: now2).hasPrefix("Off since"))
        check("never", PageText.off(since: nil, neverStarted: true, used: 0, total: 1) == "Never started")
        check("paste keys", PageText.pasteKeys("control") == "Ctrl+V" && PageText.pasteKeys("controlShift") == "Ctrl+Shift+V")
        let levels: [Double] = [1, 1.5, 2]
        check("zoom cycles", PageText.nextZoom(1, in: levels) == 1.5 && PageText.nextZoom(1.5, in: levels) == 2 && PageText.nextZoom(2, in: levels) == 1)
        check("percent", PageText.zoom(1.5) == "150%" && PageText.zoom(3) == "300%")

        var folder = SharedFolder(name: "Projects", bookmark: Data(), displayPath: "iCloud Drive › Projects")
        check("the place, once", PageText.folderLine(folder) == "iCloud Drive · Read and write")
        folder.mode = .readOnly
        folder.displayPath = "On My iPhone › Photos › Export"
        folder.name = "Photos Export"
        check("another name keeps the path", PageText.folderLine(folder) == "On My iPhone › Photos › Export · Read only")
        folder.displayPath = nil
        check("no place", PageText.folderLine(folder) == "Read only")
    }
}
