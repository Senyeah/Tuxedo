// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import Foundation

/// Debug builds only: launch environment that puts the Tuxedo Additions screens in a state, with a made-up guest and no engine.
///   TUX_UI_ADD=connect|account|configured|switch|offline|applications|ssh|swap|waiting|progress|done|restart|fail|noanswer|cancelled   the wizard
///   TUX_UI_ADD_PAGE=noreport|current|update|agent|updating|restart|updated|uptodate|fail|noagent|refused|stopped|off|nomedia
///       the Additions page of the first made-up machine (with TUX_UI_ROWS=running TUX_UI_ROUTE=page:0 TUX_UI_PAGE=additions)
///   TUX_UI_ADD_SHEET=1   the update's sheet over that page
///   TUX_UI_ADD_LOG=1     its log is open
@MainActor
final class AdditionsDebug {
    static let shared = AdditionsDebug()
    private nonisolated static var env: [String: String] { ProcessInfo.processInfo.environment }

    static var wizardKey: String? { env["TUX_UI_ADD"] }
    nonisolated static var opensSheet: Bool { env["TUX_UI_ADD_SHEET"] != nil }
    nonisolated static var opensLog: Bool { env["TUX_UI_ADD_LOG"] != nil }
    static var running: Bool { !["off", "stopped"].contains(env["TUX_UI_ADD_PAGE"] ?? "") }

    static func machine(_ m: VirtualMachine) -> VirtualMachine {
        var m = m
        m.guestUser = "sam"
        if env["TUX_UI_ADD_PAGE"] == "off" { m.additionsReport = report(old) }
        return m
    }

    // MARK: The made-up guest

    private static let old = ["tux-guest": "1.13.0", "tux-va": "1.0.1", "tux-ffmpeg": "9.0.2-tux1"]
    private static let new = ["tux-guest": "1.14.0", "tux-va": "1.0.1", "tux-ffmpeg": "9.0.2-tux2"]
    private static let versions = AdditionsVersions(additions: "1.14.0+5", protocolVersion: 1, packages: new, built: "24/12/2026")

    static func report(_ installed: [String: String], n: Int = 1, configured: Bool = true, _ edit: (inout AdditionsCaps) -> Void = { _ in }) -> AdditionsReport {
        var caps = AdditionsCaps()
        caps.installed = installed
        caps.network = true
        caps.hostname = "debian"
        caps.kernel = "6.12.57+deb13-arm64-16k"
        caps.diskFreeMB = 9800
        caps.ips = ["10.0.2.15"]
        caps.apps = ["git": true]
        caps.ssh = AdditionsSSH()
        caps.account = configured ? AdditionsAccount(name: "sam", uid: 1000, exists: true, passwordSet: true, configured: true, sudo: true, autologin: "user")
                                  : AdditionsAccount(name: "tux", uid: 1000, exists: true, configured: false, sudo: true, autologin: "root")
        if configured {
            caps.desktop = "labwc"
            caps.desktops = ["labwc", "plasma"]
            caps.image = "desktop"
            caps.ssh?.installed = true
            caps.ssh?.enabled = true
        }
        caps.swap = AdditionsSwap(devices: [.init(path: "/swapfile", kind: "file", sizeMB: 2048, usedMB: 868, active: true, fstab: true)])
        edit(&caps)
        return AdditionsReport(n: n, agent: "1.14.0+5", protocolVersion: 1, caps: caps)
    }

    private static let catalogue = AdditionsCatalogue.decode(Data("""
    {"protocol":1,"desktops":[{"id":"labwc","title":"Tuxedo desktop (labwc)","size_mb":84},{"id":"plasma","title":"KDE Plasma","size_mb":455},
     {"id":"xfce","title":"Xfce","size_mb":95}],
     "apps":[{"id":"firefox","title":"Firefox","group":"web","size_mb":90},{"id":"chromium","title":"Chromium","group":"web","size_mb":179},
     {"id":"libreoffice","title":"LibreOffice","group":"office","size_mb":149},{"id":"vlc","title":"VLC","group":"media","size_mb":121},
     {"id":"git","title":"Git","group":"develop","size_mb":22},{"id":"build-essential","title":"Build tools (gcc, make)","group":"develop","size_mb":73},
     {"id":"htop","title":"htop","group":"tools","size_mb":1}],
     "ssh":{"port_min":1,"port_max":65535,"default_port":22}}
    """.utf8))

    private static let log = """
    $ sh /var/lib/tux/additions/current/install
    The media is good.
    Get:1 file:/var/lib/tux-additions/media/apt trixie/main arm64 Packages [2,871 B]
    The following packages will be upgraded:
      tux-ffmpeg tux-guest
    2 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.
    Preparing to unpack .../tux-guest_1.14.0_all.deb ...
    Unpacking tux-guest (1.14.0) over (1.13.0) ...
    Setting up tux-guest (1.14.0) ...

    """

    private static func additions(_ report: AdditionsReport?, media: Bool = true) -> TuxAdditions {
        TuxAdditions(demo: report, versions: media ? versions : nil, catalogue: catalogue)
    }

    private static func state(_ report: AdditionsReport?, job: AdditionsJobProgress? = nil, inserted: Bool = true) -> AdditionsState {
        var s = AdditionsState()
        s.inserted = inserted
        s.n = inserted ? 1 : 0
        s.report = report
        s.job = job
        return s
    }

    private static func time(_ from: Double, _ to: Double? = nil) -> AdditionsStepTime {
        AdditionsStepTime(began: Date().addingTimeInterval(-from), ended: to.map { Date().addingTimeInterval(-$0) })
    }

    // MARK: The wizard

    static func wizard(_ key: String) -> AdditionsDemo {
        var step = AdditionsStep(rawValue: key)
        var given: AdditionsReport? = report(old, configured: false)
        switch key {
        case "connect": given = nil
        case "configured", "switch": given = report(old)
        case "offline": given = report(old, configured: false) { $0.network = false }
        default: break
        }
        let a = additions(given)
        var job = AdditionsJobProgress(id: "j-demo", local: true)
        let plan = ["Install Tuxedo Additions", "Account sam", "Install KDE Plasma", "Install Firefox and VLC"]
        job.log = log
        job.taken = true
        var times: [Int: AdditionsStepTime] = [:]
        func ok(_ i: Int, _ text: String) { job.steps[i] = .init(status: .ok, message: text) }
        ok(0, "Tuxedo Additions are installed")
        ok(1, "Account sam is ready and signs in on the console by itself")
        times = [0: time(70, 58), 1: time(58, 55), 2: time(55)]
        switch key {
        case "waiting":
            job = AdditionsJobProgress(id: "j-demo", local: true)
            times = [:]
            step = .progress
        case "progress": job.steps[2] = .init(status: .running, message: "Installing the desktop", pct: 42)
        case "done", "restart":
            ok(2, "KDE Plasma is installed")
            ok(3, "Installed")
            times[2] = time(55, 5)
            times[3] = time(5, 1)
            job.done = .init(ok: true, reboot: key == "restart", info: .init(ips: ["10.0.2.15"], sshFingerprints: ["256 SHA256:4hVx0y7mB3nq8Zk1tWc5rJd9LfPzQ2sXeUaGo6iYbTk root@debian (ED25519)"], user: "sam"))
            step = .done
        case "fail":
            job.steps[2] = .init(status: .failed, message: "The disk is full", code: "no_space")
            job.steps[3] = .init(status: .skipped, message: "Cancelled")
            times[2] = time(55, 5)
            job.done = .init(ok: false, reboot: false, info: .init())
            step = .done
        case "noanswer", "cancelled":
            job = AdditionsJobProgress(id: "j-demo", local: true)
            job.stopped = key == "cancelled" ? .cancelled : .noAnswer
            times = [:]
            step = .done
        default: return AdditionsDemo(request: AdditionsWizardRequest(step: step, intro: key == "account"), additions: a)
        }
        a.debugShow(state(given, job: job), plan: plan, times: times)
        return AdditionsDemo(request: AdditionsWizardRequest(step: step), additions: a)
    }

    // MARK: The page

    /// The page's guest, driven by the real rules of the update.
    private(set) lazy var page = Self.makePage()

    private static func makePage() -> TuxAdditions? {
        guard let key = Self.env["TUX_UI_ADD_PAGE"], let machine = MachinesDebug.entries()?.first?.machine.id else { return nil }
        let before = Self.report(Self.old, n: 0), after = Self.report(Self.new, n: 1)
        let a = Self.additions(before, media: key != "nomedia")
        var s = Self.state(before, inserted: false)
        var u: AdditionsUpdate?
        var times: [Int: AdditionsStepTime] = [:]
        var restart = false
        func begin() {
            u = AdditionsUpdate(target: 1, state: s, versions: Self.versions)
            s = Self.state(before)
        }
        func send(_ status: AdditionsStepStatus?, _ message: String = "", done: Bool? = nil) {
            begin()
            s.report = Self.report(Self.old, n: 1)
            _ = u?.advance(s, versions: Self.versions, makeID: { "j-demo" })
            var job = AdditionsJobProgress(id: "j-demo", local: true)
            job.log = Self.log
            if let status { job.steps[0] = .init(status: status, message: message) }
            job.done = done.map { .init(ok: $0, reboot: false, info: .init()) }
            s.job = job
            times[0] = done == nil ? Self.time(8) : Self.time(20, 6)
            if done == true { s.report = after }
            _ = u?.advance(s, versions: Self.versions)
        }
        switch key {
        case "noreport": s.report = nil
        case "current": s.report = after
        case "agent": begin()
        case "updating": send(.running)
        case "restart":
            s.report = after
            restart = true
        case "updated":
            send(.ok, done: true)
            restart = true
        case "uptodate":
            begin()
            s.report = after
            _ = u?.advance(s, versions: Self.versions)
        case "fail": send(.failed, "Another program is using the package manager", done: false)
        case "noagent":
            s.report = nil
            begin()
            s.report = nil
            for _ in 0..<AdditionsUpdate.firstReportLimit { u?.tick() }
        case "refused":
            begin()
            s.badMedia = "bad signature: gpgv: BAD signature"
            _ = u?.advance(s, versions: Self.versions)
        case "stopped":
            send(.running)
            u?.machineStopped()
            s = Self.state(before, inserted: false)
        case "off": s.report = nil
        default: break
        }
        a.debugShow(s, plan: [AdditionsText.installStep], times: times, update: u, machine: machine, restart: restart)
        return a
    }
}
#endif
