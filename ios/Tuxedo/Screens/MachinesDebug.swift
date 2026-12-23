// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import SwiftUI

/// Debug builds only: launch environment that puts the Machines screens in a state, for repeatable screenshots.
///   TUX_UI_ROWS=off,never,running,...  made-up rows in those states (nothing is stored; actions find no machine)
///   TUX_UI_EMPTY=1                     no machines
///   TUX_UI_BANNERS=setup,low,notices   banners and notices
///   TUX_UI_PROMPT=other|shut|force|low|cancel|remove|removenew|rename|duplicate|export|details
///   TUX_UI_ROUTE=page:N|settings|install|configure   open the Nth made-up machine's page, or a sheet
///   TUX_UI_ROWS=stopped|stoppedclosed|stoppedengine   the card of a machine that stopped by itself, one for each cause
///   TUX_UI_VPN=on|off                  the line about LocalDevVPN under the machines
///   TUX_UI_PICTURE=NAME                the file NAME of Documents as the first made-up machine's last picture
///   TUX_UI_START=vpn|allow|boot|waits|stall|pairing|helper|bootfail   the start screen of the first made-up machine
enum MachinesDebug {
    private static var env: [String: String] { ProcessInfo.processInfo.environment }

    static func fixture(_ index: Int, _ name: String, never: Bool = false) -> VirtualMachine {
        var m = VirtualMachine(name: name, ramMB: 4096, diskBytes: 16 << 30)
        m.id = UUID(uuid: (0xF1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(index)))
        m.osName = "Debian 13 desktop"
        m.lastUsed = never ? nil : Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 21))
        return m
    }

    private static let names = ["Work Debian", "Test Box", "Console Lab", "Old Disk", "Build Farm", "Notes", "Scratch", "Demo", "Extra", "Spare", "More", "Last"]

    static func rowState(_ key: String, other: UUID) -> (ListRowState, never: Bool)? {
        switch key {
        case "off": return (.off(lastUsed: Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 21))), false)
        case "never": return (.off(lastUsed: nil), true)
        case "starting": return (.starting, false)
        case "running": return (.running, false)
        case "shutting": return (.shuttingDown(overdue: false), false)
        case "overdue": return (.shuttingDown(overdue: true), false)
        case "setup": return (.settingUp, false)
        case "updating": return (.updatingAdditions, false)
        case "locked": return (.locked, false)
        case "stopped", "stoppedclosed", "stoppedengine": return (.stoppedUnexpectedly, false)
        case "queued": return (.waitingToStart, false)
        case "wifi": return (.waitingWiFi, true)
        case "internet": return (.waitingInternet, true)
        case "storage": return (.waitingStorage(shortBy: 1 << 30), true)
        case "other": return (.waitingOther(other), true)
        case "disk": return (.waitingDisk, true)
        case "down": return (.downloading(percent: 60), true)
        case "hold": return (.onHold(done: 212 << 20, total: 352 << 20), true)
        case "openapp": return (.openApp, true)
        case "prep": return (.preparing(percent: 45), true)
        case "dlstopped": return (.downloadStopped(InstallFailure(.serverStopped)), true)
        case "ready": return (.readyToStart, true)
        case "exporting": return (.busy(.exporting), false)
        case "duplicating": return (.busy(.duplicating), false)
        case "missing": return (.diskMissing, false)
        case "restart": return (.restartNeeded(.restartForAdditions), false)
        case "internetissue": return (.needsAttention(.noInternet), false)
        case "stoppedissue": return (.needsAttention(.stoppedAtStart), false)
        case "folderissue": return (.needsAttention(.folderUnreadable), false)
        case "lowissue": return (.needsAttention(.lowStorage), false)
        case "newer": return (.needsAttention(.needsNewerTuxedo), false)
        case "setupstopped": return (.setupStopped, false)
        case "setupattn": return (.setupNeedsAttention, false)
        case "setuppw": return (.setupNeedsPassword, false)
        default: return nil
        }
    }

    static func entries() -> [MachineEntry]? {
        if env["TUX_UI_EMPTY"] != nil { return [] }
        guard let rows = env["TUX_UI_ROWS"] else { return nil }
        let keys = rows.split(separator: ",").map(String.init)
        let other = fixture(1, names[1]).id
        return keys.enumerated().compactMap { i, key in
            guard let (state, never) = rowState(key, other: other) else { return nil }
            var m = fixture(i, names[i % names.count], never: never)
            if case .off(let d) = state { m.lastUsed = d }
            if state == .stoppedUnexpectedly { m.lastRun = lastRun(key) }
            if i == 0 { m.firstStart = plan }
            if key.hasSuffix("issue") || key == "newer" {
                m.issue = MachineIssue(key == "internetissue" ? .noInternet : key == "stoppedissue" ? .stoppedAtStart : key == "folderissue" ? .folderUnreadable : key == "lowissue" ? .lowStorage : .needsNewerTuxedo, detail: "boot: kernel panic\nboot: not syncing")
            }
            return MachineEntry(machine: m, fixed: state)
        }
    }

    private static var plan: FirstStartPlan {
        var p = FirstStartPlan(userName: "tux", hostName: "work-debian", desktop: .plasma)
        for i in p.steps.indices { p.steps[i].status = .done }
        return p
    }

    private static func lastRun(_ key: String) -> LastRun {
        let ended = Date().addingTimeInterval(-600)
        let cause: LastRun.Cause = key == "stoppedclosed" ? .tuxedoClosed : key == "stoppedengine" ? .engine : .memory
        return LastRun(cause: cause, started: ended.addingTimeInterval(-10_920), ended: ended, usedMB: 7782, freeMB: 410, heat: 2,
                       detail: cause == .engine ? "the guest stopped: kernel panic" : nil)
    }

    /// Made-up figures for the card of a made-up machine.
    static func live(_ state: ListRowState) -> CardLive? {
        guard env["TUX_UI_ROWS"] != nil else { return nil }
        let vitals = Vitals(cpuPercent: 105, cores: [0.46, 0.38, 0.12, 0.09], usedMB: 5018, freeMB: 3174,
                            packetsInPerSecond: 0, packetsOutPerSecond: 0, heat: 1)
        let asked = Date().addingTimeInterval(-31)
        var live = CardLive(vitals: vitals, started: Date().addingTimeInterval(-8040))
        if case .shuttingDown(let overdue) = state { live.shutdownSince = overdue ? asked : Date().addingTimeInterval(-6) }
        return live
    }

    static func vpn() -> HomeLogic.VPNFacts? {
        env["TUX_UI_VPN"].map { HomeLogic.VPNFacts(builtIn: true, paired: true, installed: true, connected: $0 == "on") }
    }

    @MainActor private static func startFixture(_ kind: String) {
        guard let m = entries()?.first?.machine else { return }
        let other = entries().flatMap { $0.count > 1 ? $0[1].machine : nil }
        let now = StartModel.now
        var p = StartProgress(waitsForOther: kind == "waits", vpn: true, opens: kind == "vpn" ? .localDevVPN : nil, now: now - 4)
        switch kind {
        case "allow": p.connect(.connectingVPN(stalled: false), now: now - 4); p.connect(.startingHelper, now: now - 2)
        case "boot", "bootfail":
            p.connect(.connectingVPN(stalled: false), now: now - 12)
            p.connect(.startingHelper, now: now - 10)
            p.live(now: now - 4)
            p.session(.booting, drew: false, error: nil, now: now - 4)
            if kind == "bootfail" { p.session(.failed, drew: false, error: "There is not room for this machine's memory: it needs a few GB of free storage.", now: now) }
        case "stall": p.connect(.connectingVPN(stalled: true), now: now)
        case "pairing": p.connect(.failed(.noPairing), now: now)
        case "helper": p.connect(.connectingVPN(stalled: false), now: now - 8); p.connect(.startingHelper, now: now - 6); p.connect(.failed(.helperTimeout), now: now)
        default: break
        }
        StartModel.shared.debugShow(m, other: kind == "waits" ? other : nil, p, usual: [.vpn: 2, .allow: 6, .boot: 9])
    }

    static func banner(_ name: String) -> Bool? {
        guard let list = env["TUX_UI_BANNERS"] else { return nil }
        return list.split(separator: ",").contains { $0 == Substring(name) }
    }

    static func notices() -> [MachineNotice]? {
        guard banner("notices") == true else { return nil }
        return [
            MachineNotice(kind: .duplicating, machine: "Work Debian"),
            MachineNotice(kind: .exporting, machine: "Work Debian", progress: 0.41),
            MachineNotice(kind: .exportFinished, machine: "Work Debian"),
            MachineNotice(kind: .exportFailed, machine: "Work Debian", detail: "The place you chose has too little space."),
            MachineNotice(kind: .machinesFound, count: 2),
        ]
    }

    /// TUX_UI_DRIVE="start NAME;wait 20;leave;shutdown;rename A|B;duplicate A|B;removekeep NAME;rescan": the real actions
    /// of the screens, one after the other, each logged to tux.log as "ui-drive".
    @MainActor static func drive(_ c: MachinesController) {
        guard let script = env["TUX_UI_DRIVE"] else { return }
        Task { @MainActor in
            let machines = Machines.shared, owner = SessionOwner.shared
            @MainActor func named(_ n: String) -> VirtualMachine? { (machines.all + machines.installing + machines.missingDisk).first { $0.name == n } }
            for raw in script.split(separator: ";") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                let arg = parts.count > 1 ? parts[1] : ""
                TuxLog.log("ui-drive", parts[0] == "nm-password" ? "nm-password …" : line)
                switch parts[0] {
                case "wait": try? await Task.sleep(nanoseconds: UInt64((Double(arg) ?? 1) * 1e9))
                case "start": if let m = named(arg) { c.start(m) }
                case "leave": owner.debugLeaveAndReturn(away: 600)
                case "waitphase": // "waitphase running 240": until the session phase is running, logging how long it took
                    let p = arg.split(separator: " ").map(String.init)
                    let limit = Double(p.last ?? "120") ?? 120
                    let began = Date()
                    while Date().timeIntervalSince(began) < limit, "\(owner.phase)" != p.first { try? await Task.sleep(nanoseconds: 250_000_000) }
                    TuxLog.log("ui-drive", "phase \(owner.phase) after \(Int(Date().timeIntervalSince(began))) s")
                case "waitrow": // "waitrow NAME running 240": until the row of NAME reads that state
                    let p = arg.split(separator: " ").map(String.init)
                    let limit = Double(p.last ?? "120") ?? 120
                    let began = Date()
                    while Date().timeIntervalSince(began) < limit, !(named(p[0]).map { "\(c.state(of: $0))".hasPrefix(p[1]) } ?? false) { try? await Task.sleep(nanoseconds: 250_000_000) }
                    TuxLog.log("ui-drive", "row \(p[0]) is \(named(p[0]).map { "\(c.state(of: $0))" } ?? "gone") after \(Int(Date().timeIntervalSince(began))) s")
                case "select": c.selection = named(arg)?.id
                case "cancelinstall": // the circle x, then Keep Downloaded File in its alert
                    if let m = (machines.installing + machines.all).first(where: { $0.name == arg }) { c.present(.cancelInstall(m.id)); try? await Task.sleep(nanoseconds: 3_000_000_000); LinuxInstaller.shared.cancel(m.id, deleteFile: false) }
                case "rows": TuxLog.log("ui-drive", "rows: " + (machines.installing + machines.all).map { "\($0.name) [\(c.state(of: $0))]" }.joined(separator: ", "))
                case "cancelconnect": if let id = c.connecting { c.cancelWait(id) }
                case "show": if let m = owner.machine { c.show(m) }
                case "forcestop": c.forceStop(owner.core.machine)
                case "catalogue": // "catalogue URL": the catalogue setting, then load it
                    UserDefaults.standard.set(arg, forKey: LinuxCatalogue.urlKey)
                    await LinuxInstaller.shared.refresh()
                case "enqueue": // "enqueue debian-console Made-up Install": two installs at once show the waiting row
                    if case .loaded(let images) = LinuxInstaller.shared.catalogue {
                        let w = arg.split(separator: " ", maxSplits: 1).map(String.init)
                        if w.count == 2, let image = images.first(where: { $0.id == w[0] }) {
                            _ = try? LinuxInstaller.shared.enqueue(image, options: .init(name: w[1], ramMB: 1024, diskBytes: 4 << 30, keepDownload: true))
                        }
                    }
                case "shutdown": c.shutDown(owner.core.machine)
                case "waitoff":
                    for _ in 0..<600 where owner.phase != .off { try? await Task.sleep(nanoseconds: 200_000_000) }
                    TuxLog.log("ui-drive", "session phase \(owner.phase)")
                case "rename":
                    let p = arg.components(separatedBy: "|")
                    if p.count == 2, let m = named(p[0]) { c.rename(m.id, to: p[1]) }
                case "duplicate":
                    let p = arg.components(separatedBy: "|")
                    if p.count == 2, let m = named(p[0]) { c.duplicate(m.id, name: p[1]); try? await Task.sleep(nanoseconds: 3_000_000_000) }
                case "removekeep": if let m = named(arg) { c.remove(m.id, mode: .keepFiles) }
                case "rescan": c.rescan()
                case "list": TuxLog.log("ui-drive", "machines: " + (machines.installing + machines.all).map { "\($0.name) [\(c.state(of: $0))]" }.joined(separator: ", "))
                default:
                    if await !NewMachineDebug.drive(parts[0], arg, c, named: named) { TuxLog.log("ui-drive", "unknown command") }
                }
            }
        }
    }

    /// TUX_UI_JIT=needsSetup | slow:SECONDS | fail:SECONDS: Start finds Linux not set up, or a connect that ends live or
    /// failed after that long. Readiness itself is covered by test-readiness; this drives the screens' side of it.
    @MainActor static func jitProbe() -> ConnectProbe? {
        guard let mode = env["TUX_UI_JIT"] else { return nil }
        let parts = mode.split(separator: ":").map(String.init)
        let secs = Double(parts.count > 1 ? parts[1] : "5") ?? 5
        final class Box { var began: Date?; var stopped = false }
        let box = Box()
        let live = { parts[0] == "slow" && !box.stopped && (box.began.map { Date().timeIntervalSince($0) >= secs } ?? false) }
        return ConnectProbe(
            isLive: live,
            needsSetup: { parts[0] == "needsSetup" },
            begin: { box.began = Date(); box.stopped = false; TuxLog.log("ui-drive", "connect began (stand-in \(mode))") },
            progressing: { !box.stopped && (box.began.map { Date().timeIntervalSince($0) < secs } ?? false) },
            cancelled: { box.stopped },
            cancel: { box.stopped = true; TuxLog.log("ui-drive", "connect cancelled") })
    }

    @MainActor static func apply(_ c: MachinesController, select: @escaping (UUID) -> Void) {
        if let probe = jitProbe() { c.probe = probe }
        drive(c)
        VaultDebug.start(c)
        let first = entries()?.first?.id
        let second = entries().flatMap { $0.count > 1 ? $0[1].id : nil }
        let route = env["TUX_UI_ROUTE"] ?? ""
        if let name = env["TUX_UI_PICTURE"], let m = entries()?.first?.machine {
            AppLock.shared.approveForScreenshot()
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try? FileManager.default.createDirectory(at: m.directory, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: documents.appendingPathComponent(name), to: MachinePreview.file(for: m))
        }
        if let kind = env["TUX_UI_START"] { startFixture(kind) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if route.hasPrefix("page:"), let n = Int(route.dropFirst(5)), let id = entries()?[safe: n]?.id { select(id) }
            if route == "settings" { c.showSettings = true }
            if route == "install" { c.showInstall = true }
            if route.hasPrefix("installing:") { NewMachineDebug.shared.installing = String(route.dropFirst(11)) }
            if route == "configure", let first { c.selection = first }
            guard let kind = env["TUX_UI_PROMPT"], let first else { return }
            switch kind {
            case "other": c.prompt = .otherRunning(running: first, next: second ?? first)
            case "shut": c.prompt = .shutDown(first)
            case "force": c.prompt = .forceStop(first)
            case "low": c.prompt = .lowSpace(free: 2_200_000_000)
            case "cancel": c.prompt = .cancelInstall(first)
            case "remove", "removenew": c.prompt = .remove(first)
            case "rename": c.prompt = .rename(first)
            case "duplicate": c.prompt = .duplicate(first)
            case "export": c.prompt = .export(first)
            case "details": c.prompt = .details(first)
            case "notices": c.showNotices = true
            default: break
            }
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

#Preview("Rows, every state") {
    List {
        ForEach(["off", "never", "starting", "running", "shutting", "overdue", "setup", "updating", "locked", "stopped", "queued",
                 "wifi", "internet", "storage", "other", "disk", "down", "hold", "openapp", "prep", "dlstopped", "ready", "exporting",
                 "missing", "restart", "internetissue", "stoppedissue", "folderissue", "lowissue", "newer", "setupstopped", "setupattn", "setuppw"], id: \.self) { key in
            if let (state, never) = MachinesDebug.rowState(key, other: MachinesDebug.fixture(1, "Test Box").id) {
                MachineRow(machine: MachinesDebug.fixture(0, "Work Debian", never: never), display: RowDisplay(state, offLine: MachineText.offLine(MachinesDebug.fixture(0, "Work Debian", never: never)), nameOf: { _ in "Test Box" }, waitingFor: "Test Box"))
            }
        }
    }
}

#Preview("Machine page, off") {
    NavigationStack {
        MachinePageBody(machine: MachinesDebug.fixture(0, "Work Debian"), state: .off(lastUsed: Date()), display: RowDisplay(.off(lastUsed: Date()), offLine: "Debian 13 · last used 21/11/2026"), cpus: 4)
    }
}

#Preview("Machine page, running") {
    NavigationStack {
        MachinePageBody(machine: MachinesDebug.fixture(0, "Work Debian"), state: .running, display: RowDisplay(.running), cpus: 4)
    }
}
#endif
