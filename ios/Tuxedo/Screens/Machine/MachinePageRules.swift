// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What a machine's page shows in each state.
struct PagePlan: Equatable {
    /// Another area's view in place of the top and the actions.
    enum Body: Equatable { case none, install, setup }
    enum Top: Equatable { case live, held, off }
    enum Primary: Equatable { case none, start, show, unlock, cancel, remove }
    enum Power: Equatable { case shutDown, restart, forceStop }
    enum End: Equatable { case duplicate, export, remove }

    var body = Body.none
    var top = Top.off
    var primary = Primary.none
    var powers: [Power] = []
    var rows = true
    var end: [End] = []
    var menuForceStop = false
    var renames = true

    /// `setupOpen`: the first start has steps left, or runs now; its page stands for the machine's.
    init(state: ListRowState, installing: Bool, setupOpen: Bool, context: MachinePageContext) {
        if installing || state.isInstall {
            (body, rows) = (.install, false)
            return
        }
        switch state {
        case .settingUp, .setupStopped, .setupNeedsAttention, .setupNeedsPassword, .needsAttention(.noInternet), .restartNeeded(.restartForSetup):
            if setupOpen { body = .setup }
        default: break
        }
        switch state {
        case .running, .updatingAdditions:
            top = .live
            primary = context == .list ? .show : .none // the picture is already behind the sheet
            powers = [.shutDown, .restart]
        case .starting:
            top = .held
            primary = context == .list ? .show : .none
        case .settingUp:
            top = .held
            primary = context == .list ? .show : .none
        case .shuttingDown(let overdue):
            top = .held
            powers = overdue ? [.forceStop] : []
        case .locked: (top, primary, rows) = (.held, .unlock, false)
        case .busy: rows = false
        case .diskMissing: (primary, rows, end) = (.remove, false, [.remove])
        default:
            switch state.control {
            case .start: primary = .start
            case .cancel: primary = .cancel
            default: break
            }
            if state != .waitingToStart { end = [.duplicate, .export, .remove] }
        }
        menuForceStop = state.canShutDown || state == .shuttingDown(overdue: false) || state == .shuttingDown(overdue: true)
    }
}

/// The six rows, in the order they never leave.
enum PageRows {
    /// While Linux runs, the first three stand above the power buttons.
    static let first: [MachineRoute] = [.hardware, .folders, .network]
    static let rest: [MachineRoute] = [.screen, .protection, .additions]

    static func title(_ r: MachineRoute) -> String {
        switch r {
        case .hardware: return "Hardware"
        case .folders: return "Folders"
        case .network: return "Network"
        case .screen: return "Screen and Control"
        case .protection: return "Protection"
        case .additions: return "Tuxedo Additions"
        }
    }

    static func symbol(_ r: MachineRoute) -> String {
        switch r {
        case .hardware: return "cpu"
        case .folders: return "folder"
        case .network: return "globe"
        case .screen: return "arrow.up.left.and.arrow.down.right"
        case .protection: return "lock"
        case .additions: return "opticaldisc"
        }
    }

    static func hardware(cpus: Int, ramMB: Int) -> String {
        "\(cpus) \(cpus == 1 ? "processor" : "processors"), \(memory(ramMB))"
    }

    static func memory(_ mb: Int) -> String { MemoryAmount.text(mb) + " GB" }

    static func folders(_ count: Int) -> String { count == 0 ? "None" : "\(count)" }

    static func network(_ forwards: [PortForward]) -> String {
        if SSHRules.isOn(forwards) { return "SSH on" }
        let n = ForwardPolicy.active(forwards).count
        return n == 0 ? "SSH off" : n == 1 ? "1 port" : "\(n) ports"
    }

    static func screen(touch: Bool) -> String { touch ? "Touch" : "Pointer" }

    static func additions(caps: AdditionsCaps?, versions: AdditionsVersions?, legacy: Bool, restart: Bool = false) -> String {
        if legacy || caps?.legacy == true { return "Older machine" }
        if restart { return "Restart needed" }
        guard let caps else { return "No report yet" }
        if AdditionsPolicy.guestVersion(caps) == nil { return "Not installed" }
        return AdditionsPolicy.updateAvailable(caps, versions: versions) ? "Update available" : "Up to date"
    }
}

/// The SSH switch: a forward from the phone to port 22 of Linux, and the server behind it.
enum SSHRules {
    static let guestPort = 22

    /// The rule the switch stands for: an enabled one first.
    static func index(_ list: [PortForward]) -> Int? {
        list.firstIndex { $0.guestPort == guestPort && $0.enabled } ?? list.firstIndex { $0.guestPort == guestPort }
    }

    static func rule(_ list: [PortForward]) -> PortForward? { index(list).map { list[$0] } }

    static func isOn(_ list: [PortForward]) -> Bool { ForwardPolicy.active(list).contains { $0.guestPort == guestPort } }

    static func others(_ list: [PortForward]) -> [PortForward] {
        let ssh = rule(list)?.id
        return list.filter { $0.id != ssh }
    }

    /// The first phone port from 2222 that no other rule has.
    static func freePhonePort(_ list: [PortForward], except: UUID? = nil) -> Int {
        let taken = Set(list.filter { $0.id != except }.map(\.phonePort))
        return (ForwardPolicy.sshPhonePort...ForwardPolicy.phonePorts.upperBound).first { !taken.contains($0) } ?? ForwardPolicy.sshPhonePort
    }

    static func canTurnOn(_ list: [PortForward]) -> Bool { index(list) != nil || list.count < ForwardPolicy.maxRules }

    /// Off keeps the rules, so their ports come back.
    static func turn(_ on: Bool, _ list: inout [PortForward]) {
        guard on else {
            for i in list.indices where list[i].guestPort == guestPort { list[i].enabled = false }
            return
        }
        if let i = index(list) {
            list[i].enabled = true
            if ForwardPolicy.problem(list, at: i) != nil { list[i].phonePort = freePhonePort(list, except: list[i].id) }
        } else if list.count < ForwardPolicy.maxRules {
            list.append(PortForward(name: "SSH", phonePort: freePhonePort(list), guestPort: guestPort))
        }
    }

    enum Server: Equatable { case unknown, missing, disabled, ready }

    static func server(_ caps: AdditionsCaps?) -> Server {
        guard let caps, !caps.legacy, let ssh = caps.ssh else { return .unknown }
        return !ssh.installed ? .missing : ssh.enabled ? .ready : .disabled
    }

    enum Offer: Equatable { case none, startFirst, busy, install, wizard }

    /// `install` runs the job at once; `wizard` when SSH needs a password or a key that only the wizard asks for.
    static func offer(caps: AdditionsCaps?, running: Bool, hasMedia: Bool, jobRunning: Bool) -> Offer {
        let server = server(caps)
        guard server == .missing || server == .disabled, hasMedia else { return .none }
        if !running { return .startFirst }
        if jobRunning { return .busy }
        return caps?.account?.passwordSet == true && caps?.ssh?.passwordAuth == true ? .install : .wizard
    }

    static func job(id: String = AdditionsJob.newID()) -> AdditionsJob {
        AdditionsJob(id: id, steps: [.sshConfigure(enabled: true, port: guestPort, passwordAuth: true, rootLogin: false, authorizedKey: nil)])
    }
}

/// The saved changes that wait for a restart, as the bar and the rows say them.
enum PendingText {
    static func title(_ count: Int) -> String { count == 1 ? "1 change waits" : "\(count) changes wait" }

    static func name(_ item: PendingChanges.Item) -> String {
        switch item {
        case .memory: return "Memory"
        case .processors: return "Processors"
        case .graphics: return "Graphics Acceleration"
        case .videoDecoding: return "Video Decoding"
        case .videoEncoding: return "Video Encoding"
        }
    }

    static func names(_ p: PendingChanges) -> String { p.items.map(name).joined(separator: ", ") }

    /// The value Linux runs with now.
    static func now(_ item: PendingChanges.Item, started: VirtualMachine, fallbackCpus: Int) -> String {
        switch item {
        case .memory: return PageRows.memory(started.ramMB)
        case .processors: return "\(started.cpuCount(fallback: fallbackCpus))"
        case .graphics: return started.accel == true ? "on" : "off"
        case .videoDecoding: return started.decodesVideo ? "on" : "off"
        case .videoEncoding: return started.encodesVideo ? "on" : "off"
        }
    }
}

enum PageText {
    /// What the memory choice risks, and what the next start gets when storage is short.
    static func memoryNotes(ramMB: Int, suggestedGB: Int, startsWithMB: Int, free: Int64) -> [String] {
        var out: [String] = []
        if ramMB > suggestedGB * 1024 { out.append("Above \(suggestedGB) GB, iOS can close Tuxedo when Linux is busy") }
        if startsWithMB < 1024 { out.append("Not enough free space to start") }
        else if startsWithMB < ramMB { out.append("Starts with \(PageRows.memory(startsWithMB)) while \(MachineSize.string(free)) is free") }
        return out
    }

    /// "Off since 11:52 today · 4.2 of 16 GB"
    static func off(since: Date?, neverStarted: Bool, used: Int64, total: Int64, now: Date = Date(), calendar: Calendar = .current) -> String {
        var parts: [String] = []
        if neverStarted { parts.append("Never started") }
        else if let since {
            parts.append(calendar.isDate(since, inSameDayAs: now) ? "Off since \(since.formatted(date: .omitted, time: .shortened)) today"
                         : "Off since \(since.formatted(date: .numeric, time: .omitted))")
        } else { parts.append("Off") }
        if used >= 1 << 20 { parts.append(MachineSize.used(used, of: total)) }
        return parts.joined(separator: " · ")
    }

    static func pasteKeys(_ raw: String) -> String { raw == "controlShift" ? "Ctrl+Shift+V" : "Ctrl+V" }

    static func modeTitle(_ mode: SharedFolder.Mode) -> String {
        switch mode {
        case .readWrite: return "Read and write"
        case .readOnly: return "Read only"
        case .copyOnWrite: return "Copy-on-write"
        }
    }

    /// Where the folder is, without its own name again.
    static func folderLine(_ folder: SharedFolder) -> String {
        var parts = (folder.displayPath ?? "").components(separatedBy: " › ").filter { !$0.isEmpty }
        if parts.count > 1, parts.last == folder.name { parts.removeLast() }
        return (parts.isEmpty ? [] : [parts.joined(separator: " › ")]).appending(modeTitle(folder.mode)).joined(separator: " · ")
    }

    static func zoom(_ z: Double) -> String { "\(Int((z * 100).rounded()))%" }

    static func nextZoom(_ z: Double, in levels: [Double]) -> Double { levels.first { $0 > z + 0.01 } ?? levels[0] }
}

private extension Array {
    func appending(_ e: Element) -> [Element] { self + [e] }
}
