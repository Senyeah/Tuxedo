// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The pages of the Tuxedo Additions wizard: one page of choices with the account first, the pages it opens, then the job.
enum AdditionsStep: String, CaseIterable, Identifiable {
    case connect, account, applications, ssh, swap, progress, done

    var id: String { rawValue }

    /// Pushed over the choices, as Hardware is over New Machine.
    var isPage: Bool { [.applications, .ssh, .swap].contains(self) }

    var title: String {
        switch self {
        case .applications: return "Applications"
        case .ssh: return "SSH"
        case .swap: return "Swap Disk"
        case .connect, .account, .progress, .done: return AdditionsText.sectionTitle
        }
    }
}

enum AdditionsAccountMode: Equatable {
    /// The job does not touch the account.
    case unchanged
    /// The account the guest has: the job can set its password and the console login.
    case existing
    /// A name the person types: the job makes the account when it is missing.
    case new
}

enum AdditionsAction: Equatable { case none, install, update }

/// The choices of the wizard and the rules on them: what shows, what is on, the job. A value, so the view holds it in
/// @State. The password is a field of it and goes only into the job: print, dump and logs do not show it (see the
/// extension at the end of this file), and wipeSecrets() empties it.
struct AdditionsWizardModel {
    var caps: AdditionsCaps?
    /// The protocol of the agent that reported (nil: it did not say).
    var guestProtocol: Int?
    var versions: AdditionsVersions?
    var catalogue: AdditionsCatalogue?
    /// connect, account, progress or done.
    private(set) var step: AdditionsStep
    /// The page over the choices.
    var path: [AdditionsStep]

    var accountMode = AdditionsAccountMode.unchanged
    var userName = AdditionsPolicy.defaultUser
    var password = ""
    var sudo = true
    var autologin = true
    var lockRoot = true
    var hostName = ""
    var installAdditions = false
    var systemUpdate = false
    /// nil: keep what the machine starts now (the console, or its desktop).
    var desktop: String?
    /// The machine restarts when the job ends, so a new desktop starts.
    var restartAfter = true
    var apps: Set<String> = []
    var sshEnabled = false
    var sshPortText = "22"
    var sshPasswordLogin = true
    var sshKey = ""
    var swapDisk = false
    /// The old swaps to remove when the swap disk goes on.
    var swapRemove: Set<String> = []
    /// What the swap disk would be now, in MB (SwapDisk.estimateMB); 0: no room.
    var swapEstimateMB: UInt64 = 0

    private(set) var defaultsApplied = false

    init(caps: AdditionsCaps? = nil, guestProtocol: Int? = nil, versions: AdditionsVersions? = nil,
         catalogue: AdditionsCatalogue? = nil, start: AdditionsStep? = nil) {
        self.caps = caps
        self.guestProtocol = guestProtocol
        self.versions = versions
        self.catalogue = catalogue
        step = caps == nil ? .connect : .account
        path = start.map { $0.isPage ? [$0] : [] } ?? []
        if start == .progress || start == .done { step = start! }
        if caps != nil { applyDefaults() }
    }

    // MARK: Caps

    /// A new report: the first one sets the defaults, and every one turns off what the guest cannot do.
    mutating func update(report: AdditionsReport?) {
        guard let report else { return }
        let new = report.caps
        guestProtocol = report.protocolVersion
        caps = new
        if !defaultsApplied { applyDefaults() }
        enforceCaps()
        if step == .connect { step = .account }
    }

    private mutating func applyDefaults() {
        guard let caps else { return }
        defaultsApplied = true
        let account = caps.account
        let configured = account?.configured == true
        if configured || account == nil {
            accountMode = .unchanged
        } else {
            accountMode = account?.exists == true ? .existing : .new
        }
        if let name = account?.name, account?.exists == true { userName = name }
        sudo = configured ? (account?.sudo ?? true) : true
        autologin = configured ? account?.autologin == "user" : true
        lockRoot = true
        installAdditions = additionsAction != .none
        if let ssh = caps.ssh {
            sshEnabled = ssh.enabled
            sshPortText = String(ssh.port)
            sshPasswordLogin = ssh.passwordAuth
        } else {
            sshPortText = String(catalogue?.ssh.defaultPort ?? 22)
        }
        if let swap = caps.swap {
            swapDisk = swap.tuxInstalled
            swapRemove = Set(swap.removable.map(\.path)) // the disk takes their place
        }
        enforceCaps()
    }

    private mutating func enforceCaps() {
        guard let caps else { return }
        if !caps.network {
            if let d = desktop, !caps.desktops.contains(d) { desktop = nil }
            apps = []
            systemUpdate = false
        }
        if let d = desktop, caps.desktop == d { desktop = nil }
        apps = apps.filter { caps.apps[$0] != true }
    }

    var network: Bool { caps?.network ?? false }

    /// Why the wizard cannot go on: a legacy guest, or an agent with another protocol.
    var blocker: String? {
        guard let caps else { return nil }
        if caps.legacy { return AdditionsText.legacyGuest }
        if !AdditionsPolicy.protocolSupported(AdditionsReport(protocolVersion: guestProtocol)) { return AdditionsText.protocolOld }
        return nil
    }

    // MARK: What shows

    /// What Tuxedo Additions would do in the guest: install what is missing, or update what is older.
    var additionsAction: AdditionsAction {
        guard let caps, let versions, !versions.packages.isEmpty else { return .none }
        if !AdditionsPolicy.outdated(installed: caps.installed, bundled: versions.packages).isEmpty { return .update }
        if !AdditionsPolicy.missing(installed: caps.installed, bundled: versions.packages, optional: versions.optional).isEmpty { return .install }
        return .none
    }

    /// The packages the tools step would change: not the ones that are current.
    var additionsChanges: [AdditionsPolicy.Change] {
        guard let caps, let versions else { return [] }
        return AdditionsPolicy.changes(installed: caps.installed, bundled: versions.packages, optional: versions.optional)
    }

    var showsAdditions: Bool { additionsAction != .none }
    var showsDesktops: Bool { !(catalogue?.desktops.isEmpty ?? true) }

    /// The pages that the choices open. Swap: only for an agent that reports it.
    var pages: [AdditionsStep] {
        (catalogue?.apps.isEmpty ?? true ? [] : [.applications]) + [.ssh] + (caps?.swap == nil ? [] : [.swap])
    }

    /// The value beside the link to a page.
    func summary(_ page: AdditionsStep) -> String {
        switch page {
        case .applications:
            let n = apps.count
            return n == 0 ? "None" : n == 1 ? chosenApps[0].title : "\(n)"
        case .ssh: return sshEnabled ? "Port \(sshPortText)" : "Off"
        case .swap: return swapDisk ? "On" : "Off"
        case .connect, .account, .progress, .done: return ""
        }
    }

    /// The job is set. The password leaves the model: the job holds it now.
    mutating func jobStarted() {
        wipeSecrets()
        path = []
        step = .progress
    }

    mutating func jobFinished() {
        wipeSecrets()
        step = .done
    }

    /// Swift cannot overwrite a String's bytes; the model drops its copies at once (the job's byte array is wiped apart).
    mutating func wipeSecrets() { password = "" }

    // MARK: Account

    var existingName: String? {
        guard let a = caps?.account, a.exists, let name = a.name, !name.isEmpty else { return nil }
        return name
    }

    /// The agent turns the images' tux, while it has no password, into the new account: uid 1000, the home and ~/Tux move.
    var renamesStock: Bool { accountMode == .new && hasStockAccount && userName != AdditionsPolicy.defaultUser }
    var hasStockAccount: Bool { caps?.account.map { $0.exists && $0.name == AdditionsPolicy.defaultUser && !$0.passwordSet } ?? false }

    var accountModes: [AdditionsAccountMode] {
        (existingName == nil ? [] : [.existing]) + [.new, .unchanged]
    }

    var accountName: String? {
        switch accountMode {
        case .unchanged: return nil
        case .existing: return existingName
        case .new: return userName
        }
    }

    /// The account has a password once the job ran: a new one in the form, or the one the guest reports.
    var accountWillHavePassword: Bool {
        if accountMode != .unchanged && !password.isEmpty { return true }
        if accountMode == .new { return false }
        return caps?.account?.passwordSet == true
    }

    // MARK: Desktop and applications

    struct Choice: Equatable, Identifiable {
        var id: String
        var title: String
        var sizeMB: Int
        var selected: Bool
        /// nil: the person can pick it. Else why not.
        var disabledReason: String?
        /// The line under the title.
        var detail: String? = nil
    }

    static let keepConsoleID = "console"

    /// The desktop the guest starts now ("none": the console).
    var currentDesktop: String { caps?.desktop ?? "none" }

    func desktopInstalled(_ id: String) -> Bool { caps?.desktops.contains(id) ?? false }

    var desktopChoices: [Choice] {
        let keep = currentDesktop == "none" ? "Console" : catalogue?.desktop(currentDesktop)?.title ?? currentDesktop
        var list = [Choice(id: Self.keepConsoleID, title: keep, sizeMB: 0, selected: desktop == nil, disabledReason: nil,
                           detail: AdditionsText.current)]
        for d in catalogue?.desktops ?? [] where d.id != currentDesktop {
            let installed = desktopInstalled(d.id)
            var reason: String?
            var detail: String?
            if installed {
                detail = AdditionsText.installed
            } else if !network {
                reason = AdditionsText.noNetwork
            }
            list.append(Choice(id: d.id, title: d.title, sizeMB: installed ? 0 : d.sizeMB, selected: desktop == d.id,
                               disabledReason: reason, detail: detail))
        }
        return list
    }

    mutating func chooseDesktop(_ id: String) {
        if id == Self.keepConsoleID { desktop = nil; return }
        guard let choice = desktopChoices.first(where: { $0.id == id }), choice.disabledReason == nil else { return }
        desktop = id
    }

    func appChoices(group: String) -> [Choice] {
        (catalogue?.apps ?? []).filter { $0.group == group }.map { a in
            let installed = caps?.apps[a.id] == true
            return Choice(id: a.id, title: a.title, sizeMB: a.sizeMB, selected: apps.contains(a.id),
                          disabledReason: installed ? AdditionsText.installed : (network ? nil : AdditionsText.noNetwork))
        }
    }

    mutating func toggleApp(_ id: String) {
        guard let a = catalogue?.app(id), caps?.apps[id] != true, network else { return }
        if apps.contains(a.id) { apps.remove(a.id) } else { apps.insert(a.id) }
    }

    /// The applications in the catalogue's order.
    var chosenApps: [AdditionsCatalogue.App] { (catalogue?.apps ?? []).filter { apps.contains($0.id) } }

    // MARK: SSH

    var sshPort: Int? {
        guard let p = AdditionsPolicy.port(sshPortText) else { return nil }
        let limits = catalogue?.ssh ?? AdditionsCatalogue.SSHLimits()
        return AdditionsPolicy.validPort(p, range: limits.portMin...max(limits.portMin, limits.portMax)) ? p : nil
    }

    var sshKeyTrimmed: String { AdditionsPolicy.trimmedKey(sshKey) }

    // MARK: Checks

    /// What stops the job, for one page. `account` has the account and the host name.
    func problems(for step: AdditionsStep) -> [String] {
        var out: [String] = []
        switch step {
        case .account:
            if accountMode == .new && !AdditionsPolicy.validUserName(userName) { out.append(AdditionsText.userNameRule) }
            if accountMode != .unchanged {
                if let p = AdditionsPolicy.passwordProblem(password, confirm: password) { out.append(p) }
                if !sudo && lockRoot { out.append(AdditionsText.sudoOrRoot) }
            }
            if !hostName.isEmpty && !AdditionsPolicy.validHostName(hostName) { out.append(AdditionsText.hostNameRule) }
        case .ssh:
            guard sshEnabled else { break }
            if sshPort == nil { out.append(AdditionsText.portRule) }
            if !sshKeyTrimmed.isEmpty && !AdditionsPolicy.validAuthorizedKey(sshKeyTrimmed) { out.append(AdditionsText.keyRule) }
            if sshKeyTrimmed.isEmpty && (!sshPasswordLogin || !accountWillHavePassword) { out.append(AdditionsText.sshNeedsLogin) }
        case .connect, .applications, .swap, .progress, .done:
            break
        }
        return out
    }

    /// Everything that stops the job, in the order of the pages.
    var problems: [String] { problems(for: .account) + problems(for: .ssh) }

    // MARK: The job

    /// The steps the choices make, in the order the agent runs them.
    func jobSteps() -> [AdditionsJob.Step] {
        var steps: [AdditionsJob.Step] = []
        if installAdditions && additionsAction != .none { steps.append(.additionsInstall) }
        if let name = accountName {
            steps.append(.userSetup(name: name, password: password.isEmpty ? nil : password, sudo: sudo, autologin: autologin,
                                    lockRoot: lockRoot))
        }
        if !hostName.isEmpty && hostName != caps?.hostname { steps.append(.hostnameSet(name: hostName)) }
        if let d = desktop, network || desktopInstalled(d) { steps.append(.desktopInstall(id: d)) }
        let ids = chosenApps.map(\.id)
        if !ids.isEmpty && network { steps.append(.appsInstall(ids: ids)) }
        if sshEnabled || caps?.ssh?.enabled == true {
            steps.append(.sshConfigure(enabled: sshEnabled, port: sshPort ?? 22, passwordAuth: sshPasswordLogin, rootLogin: false,
                                       authorizedKey: sshEnabled && !sshKeyTrimmed.isEmpty ? sshKeyTrimmed : nil))
        }
        if systemUpdate && network { steps.append(.systemUpdate) }
        if let swap = caps?.swap, swapDisk {
            let remove = swap.removable.map(\.path).filter { swapRemove.contains($0) }
            if !swap.tuxInstalled || !remove.isEmpty { steps.append(.swapDevice(remove: remove)) }
        }
        return steps
    }

    /// nil while a step has a problem or there is nothing to do.
    func job(id: String = AdditionsJob.newID()) -> AdditionsJob? {
        guard blocker == nil, problems.isEmpty, !jobSteps().isEmpty else { return nil }
        return AdditionsJob(id: id, steps: jobSteps(), rebootAfter: restartsAfter)
    }

    /// A desktop is in the job, or a swap disk the machine does not have yet: it starts at the next start.
    var needsRestart: Bool {
        jobSteps().contains {
            switch $0 {
            case .desktopInstall: return true
            case .swapDevice: return caps?.swap?.tuxDevice != true
            default: return false
            }
        }
    }

    // MARK: Swap

    mutating func toggleSwapRemove(_ path: String) {
        if swapRemove.contains(path) { swapRemove.remove(path) } else { swapRemove.insert(path) }
    }
    var restartsAfter: Bool { needsRestart && restartAfter }

    // MARK: Review

    struct ReviewLine: Equatable {
        var title: String
        var detail: String
    }

    /// What the job does, in words. It never holds the password.
    var reviewLines: [ReviewLine] {
        jobSteps().map { s in
            switch s {
            case .additionsInstall:
                return ReviewLine(title: s.title(catalogue), detail: additionsChanges.map(AdditionsUpdate.line).joined(separator: "\n"))
            case let .userSetup(name, password, sudo, autologin, lockRoot):
                var parts = [password == nil ? "no new password" : "new password"]
                parts.append(sudo ? "sudo on" : "sudo off")
                parts.append(autologin ? "console autologin" : "console login prompt")
                if lockRoot { parts.append("root locked") }
                return ReviewLine(title: "Account \(name)", detail: parts.joined(separator: ", "))
            case .hostnameSet(let name):
                return ReviewLine(title: s.title(catalogue), detail: name)
            case .desktopInstall(let id):
                let d = catalogue?.desktop(id)
                if desktopInstalled(id) { return ReviewLine(title: "Switch to \(d?.title ?? id)", detail: "No download") }
                return ReviewLine(title: s.title(catalogue), detail: d.map { "\(AdditionsCatalogue.sizeText($0.sizeMB)) download" } ?? "")
            case .appsInstall(let ids):
                // The title names one or two applications: the detail then gives the size, not the same names again.
                guard ids.count > 2 else {
                    let mb = ids.reduce(0) { $0 + (catalogue?.app($1)?.sizeMB ?? 0) }
                    return ReviewLine(title: s.title(catalogue), detail: mb > 0 ? "\(AdditionsCatalogue.sizeText(mb)) download" : "")
                }
                return ReviewLine(title: s.title(catalogue), detail: ids.map { catalogue?.app($0)?.title ?? $0 }.joined(separator: ", "))
            case let .sshConfigure(enabled, port, passwordAuth, _, key):
                guard enabled else { return ReviewLine(title: s.title(catalogue), detail: "Stops ssh.service") }
                var parts = ["port \(port)", passwordAuth ? "password login" : "keys only", "no root login"]
                if key != nil { parts.append("adds 1 key") }
                return ReviewLine(title: s.title(catalogue), detail: parts.joined(separator: ", "))
            case .systemUpdate:
                return ReviewLine(title: s.title(catalogue), detail: "apt-get upgrade")
            case .swapDevice(let remove):
                let size = swapEstimateMB > 0 ? "/dev/vda0, up to \(AdditionsCatalogue.sizeText(Int(swapEstimateMB)))" : "/dev/vda0"
                return ReviewLine(title: s.title(catalogue), detail: remove.isEmpty ? size : size + "\nRemoves " + remove.joined(separator: ", "))
            }
        }
    }

    /// The download the catalogue names: the desktop and the applications.
    var estimateMB: Int {
        guard network else { return 0 }
        let d = desktop.flatMap { desktopInstalled($0) ? 0 : catalogue?.desktop($0)?.sizeMB } ?? 0
        return d + chosenApps.reduce(0) { $0 + $1.sizeMB }
    }

    /// Under the choices: the download and the room for it.
    var spaceText: String? {
        guard let free = caps?.diskFreeMB else { return nil }
        let room = "\(AdditionsCatalogue.sizeText(free)) free in Linux."
        return estimateMB > 0 ? "\(AdditionsCatalogue.sizeText(estimateMB)) download. " + room : room
    }

    var lacksSpace: Bool { caps?.diskFreeMB.map { estimateMB > $0 } ?? false }

    /// What the person should know before the job. These do not stop it.
    var accountWarnings: [String] {
        guard accountMode != .unchanged else { return [] }
        var out: [String] = []
        if !autologin && !accountWillHavePassword { out.append(AdditionsText.noPasswordWarning) }
        if accountMode == .new, userName != AdditionsPolicy.defaultUser, !renamesStock { out.append(AdditionsText.tuxMountNote) }
        return out
    }

    var spaceWarning: String? {
        guard lacksSpace, let free = caps?.diskFreeMB else { return nil }
        return AdditionsText.diskShort(free: AdditionsCatalogue.sizeText(free))
    }

    var warnings: [String] { accountWarnings + [spaceWarning].compactMap { $0 } }
}

/// The model holds the new password. Print, dump, String(reflecting:) and the debugger show whether a password is set,
/// never its text.
extension AdditionsWizardModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "AdditionsWizardModel(step: \(step.rawValue), account: \(accountName ?? "unchanged"), password: \(password.isEmpty ? "none" : "hidden"))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: ["step": step.rawValue, "accountMode": accountMode, "userName": userName,
                                "passwordSet": !password.isEmpty, "sudo": sudo, "autologin": autologin, "lockRoot": lockRoot,
                                "desktop": desktop ?? "none", "apps": apps.sorted(), "sshEnabled": sshEnabled])
    }
}
