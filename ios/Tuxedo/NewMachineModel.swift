// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The four systems of the System page. The catalogue has no desktop family: the Tuxedo desktop is the entry of kind
/// "desktop"; the other three are the entry of kind "console", where Plasma and Xfce add a desktop install at first start.
enum NewMachineSystem: String, CaseIterable, Identifiable {
    case tuxedoDesktop, plasma, xfce, terminal

    var id: String { rawValue }
    var imageKind: String { self == .tuxedoDesktop ? "desktop" : "console" }

    var desktop: FirstStartPlan.Desktop {
        switch self {
        case .plasma: return .plasma
        case .xfce: return .xfce
        default: return .none
        }
    }

    /// The id of the desktop in actions.json.
    var actionID: String? { desktop == .none ? nil : desktop.rawValue }

    var title: String {
        switch self {
        case .tuxedoDesktop: return "Debian 13 with Tuxedo Desktop"
        case .plasma: return "Debian 13 with KDE Plasma"
        case .xfce: return "Debian 13 with Xfce"
        case .terminal: return "Debian 13, Terminal Only"
        }
    }

    var defaultName: String {
        switch self {
        case .tuxedoDesktop: return "Debian Desktop"
        case .plasma: return "Debian Plasma"
        case .xfce: return "Debian Xfce"
        case .terminal: return "Debian Terminal"
        }
    }

    var defaultTouch: Bool { self != .terminal }
    /// The first start installs a desktop, so Linux needs the internet.
    var installsDesktop: Bool { desktop != .none }
}

struct SystemOption: Equatable, Identifiable {
    enum Availability: Equatable { case available, missing, needsNewerApp }

    var system: NewMachineSystem
    var image: LinuxImage?
    /// What the desktop adds inside Linux, in MB (actions.json size_mb). nil: not known.
    var extraMB: Int?
    var availability: Availability

    var id: String { system.id }
    var isAvailable: Bool { availability == .available }

    var detail: String {
        switch availability {
        case .missing: return "Not available now"
        case .needsNewerApp: return "Needs a newer Tuxedo"
        case .available: break
        }
        let n = (image?.downloadBytes ?? 0) / 1_000_000
        switch system {
        case .tuxedoDesktop: return "A light desktop for touch and pointer. Downloads \(n) MB."
        case .terminal: return "No desktop, for commands and servers. Downloads \(n) MB."
        case .plasma, .xfce:
            let kind = system == .plasma ? "A full desktop" : "A small desktop"
            guard let extraMB else { return "\(kind). Downloads \(n) MB, then more inside Linux." }
            return "\(kind). Downloads \(n) MB, then \(extraMB) MB more inside Linux."
        }
    }

    var footer: String {
        system.installsDesktop ? "The desktop installs at first start, 15 minutes or more. Keep Tuxedo open."
                               : "Tuxedo sets up your account when the machine first starts."
    }
}

enum ScreenChoice: String, CaseIterable, Identifiable {
    case device, fullHD, quadHD

    var id: String { rawValue }
    var size: PixelSize? {
        switch self {
        case .device: return nil
        case .fullHD: return ScreenPreset.fhd
        case .quadHD: return ScreenPreset.qhd
        }
    }

    func title(device: String) -> String {
        switch self {
        case .device: return "Fit This \(device)"
        case .fullHD: return "1920 × 1080"
        case .quadHD: return "2560 × 1440"
        }
    }
}

/// The two pages of the New Machine assistant: the choices, their rules and the values they make. No UI, no engine.
struct NewMachineModel: Equatable {
    enum Page: Equatable { case system, setUp }

    // MARK: Facts from the device and the catalogue (the adapter fills them)

    var images: [LinuxImage] = []
    /// Desktop id ("plasma", "xfce") to the MB it adds inside Linux.
    var extraMB: [String: Int] = [:]
    /// The names of every machine, installing ones too.
    var existingNames: [String] = []
    var suggestedRAMGB = 4
    var defaultCPUs = 4
    var appBuild = 0

    // MARK: Choices

    var system = NewMachineSystem.tuxedoDesktop
    var name = ""
    private(set) var nameEdited = false
    var userName = "tux"
    var password = ""
    var confirm = ""
    var cpus: Int
    var memoryText: String
    var diskGB: Int = 16
    var touch: Bool
    var screen = ScreenChoice.device
    var folders: [SharedFolder] = []
    var keepDownload = true

    static let cpuRange = VirtualMachine.cpuRange
    static let diskChoices = [8, 16, 32, 64, 128, 256, 512]
    static let defaultDiskGB = 16
    static let passwordMinLength = 4
    static let nameMaxLength = 100

    init(images: [LinuxImage] = [], extraMB: [String: Int] = [:], existingNames: [String] = [], suggestedRAMGB: Int = 4,
         defaultCPUs: Int = 4, appBuild: Int = 0) {
        self.images = images
        self.extraMB = extraMB
        self.existingNames = existingNames
        self.suggestedRAMGB = suggestedRAMGB
        self.defaultCPUs = min(max(defaultCPUs, Self.cpuRange.lowerBound), Self.cpuRange.upperBound)
        self.appBuild = appBuild
        cpus = self.defaultCPUs
        memoryText = MemoryAmount.text(suggestedRAMGB * 1024)
        touch = NewMachineSystem.tuxedoDesktop.defaultTouch
        name = Self.unique(NewMachineSystem.tuxedoDesktop.defaultName, among: existingNames)
    }

    // MARK: System page

    var options: [SystemOption] {
        NewMachineSystem.allCases.map { system in
            let image = images.first { $0.kind == system.imageKind }
            var availability = SystemOption.Availability.available
            if image == nil { availability = .missing } else if let min = image?.minBuild, min > appBuild { availability = .needsNewerApp }
            return SystemOption(system: system, image: image, extraMB: system.actionID.flatMap { extraMB[$0] }, availability: availability)
        }
    }

    var selected: SystemOption { options.first { $0.system == system } ?? options[0] }

    /// Continue needs a system that can be installed.
    var canContinue: Bool { selected.isAvailable }

    /// After the list changes: a selected row that cannot be installed gives way to the first one that can.
    mutating func ensureAvailable() {
        guard !selected.isAvailable, let first = options.first(where: \.isAvailable) else { return }
        choose(first.system)
    }

    /// Choosing a row sets what depends on it: the name unless the person typed one, and touch or pointer.
    mutating func choose(_ next: NewMachineSystem) {
        system = next
        touch = next.defaultTouch
        if !nameEdited { name = Self.unique(next.defaultName, among: existingNames) }
        if diskGB < diskFloorGB { diskGB = diskFloorGB }
    }

    mutating func rename(_ text: String) {
        name = text
        nameEdited = true
    }

    /// "Debian Desktop", or "Debian Desktop 2" when taken.
    static func unique(_ base: String, among existing: [String]) -> String {
        let taken = Set(existing.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }

    // MARK: Names

    /// The name Linux uses: lower case, no accents, other runs become "-", at most 63 characters. Empty when nothing is left.
    static func hostName(from name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var out = ""
        var dash = false
        for u in folded.unicodeScalars {
            let ok = (u.value >= 97 && u.value <= 122) || (u.value >= 48 && u.value <= 57)
            if ok {
                if dash, !out.isEmpty { out.append("-") }
                dash = false
                out.unicodeScalars.append(u)
            } else {
                dash = true
            }
        }
        out = String(out.prefix(AdditionsPolicy.hostNameMaxBytes))
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    var hostName: String { Self.hostName(from: name) }

    var nameProblem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a name for the machine." }
        if MachineName.problem(name) != nil { return "Use a name with no slash and no control character." }
        if trimmed.count > Self.nameMaxLength { return "Use \(Self.nameMaxLength) characters or fewer." }
        if existingNames.contains(where: { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "Another machine has this name."
        }
        if hostName.isEmpty { return "Use at least one letter or number in the name." }
        return nil
    }

    // MARK: Account

    /// Account and group names of a fresh Debian 13: a new account cannot take them.
    static let builtInReserved: Set<String> = [
        "root", "daemon", "bin", "sys", "sync", "games", "man", "lp", "mail", "news", "uucp", "proxy", "www-data", "backup", "list", "irc",
        "nobody", "messagebus", "sshd", "avahi", "polkitd", "rtkit", "colord", "geoclue", "pipewire", "bluetooth", "ntp", "dnsmasq", "usbmux",
        "adm", "tty", "disk", "kmem", "dialout", "fax", "voice", "cdrom", "floppy", "tape", "sudo", "audio", "dip", "operator", "src", "shadow",
        "utmp", "video", "sasl", "plugdev", "staff", "users", "nogroup", "input", "sgx", "kvm", "render", "crontab", "ssh", "netdev", "lpadmin",
        "scanner", "wheel", "admin", "systemd-journal", "systemd-network", "systemd-timesync", "systemd-resolve", "systemd-coredump",
    ]

    /// The built-in names plus the catalogue's `reservedUsers`. The image's own account is allowed: the guest keeps it (user id 1000).
    static func reservedUsers(for image: LinuxImage?) -> Set<String> {
        var names = builtInReserved.union((image?.reservedUsers ?? []).map { $0.lowercased() })
        if let own = image?.guestUser?.lowercased() { names.remove(own) }
        return names
    }

    static func isReserved(_ user: String, image: LinuxImage?) -> Bool {
        user.hasPrefix("systemd-") || (user.hasPrefix("_") && user.count > 1) || reservedUsers(for: image).contains(user)
    }

    /// `extra`: names the guest refused for this machine; they are blocked as well.
    static func userNameProblem(_ user: String, image: LinuxImage?, extra: Set<String> = []) -> String? {
        if user.isEmpty { return "Enter a user name." }
        if !AdditionsPolicy.validUserName(user) { return "Use lowercase letters, numbers, - or _, starting with a letter or _, up to 32 characters." }
        if isReserved(user, image: image) || extra.contains(user) { return "Linux already uses this name. Choose another name." }
        return nil
    }

    static func passwordProblem(_ password: String) -> String? {
        if password.isEmpty { return "Enter a password." }
        if password.count < passwordMinLength { return "Use at least \(passwordMinLength) characters." }
        return AdditionsPolicy.passwordProblem(password, confirm: password)
    }

    static func confirmProblem(_ password: String, _ confirm: String) -> String? {
        guard !password.isEmpty else { return nil }
        return confirm == password ? nil : AdditionsText.passwordMismatch
    }

    var userNameProblem: String? { Self.userNameProblem(userName, image: selected.image) }
    var passwordProblem: String? { Self.passwordProblem(password) }
    var confirmProblem: String? { Self.confirmProblem(password, confirm) }

    // MARK: Hardware

    var memoryResult: Result<Int, MemoryAmount.Problem> { MemoryAmount.parse(memoryText) }
    var memoryMB: Int? { try? memoryResult.get() }
    var memoryProblem: String? {
        if case .failure(let p) = memoryResult { return p.message }
        return nil
    }

    var memoryNote: String? {
        guard let mb = memoryMB, mb > suggestedRAMGB * 1024 else { return nil }
        return "More than \(suggestedRAMGB) GB can make iOS close Tuxedo when Linux is busy."
    }

    /// What the engine would give at this free space, when it is less than asked (SHARED 3.14).
    func memoryCut(free: Int64, largestMappingMB: UInt64) -> String? {
        guard let mb = memoryMB else { return nil }
        let plan = GuestMemoryRule.plan(askedMB: mb, free: free, largestMappingMB: largestMappingMB)
        guard plan.cut, !plan.refused else { return nil }
        return "Running with \(MemoryAmount.text(Int(plan.ramMB))) GB, not the \(MemoryAmount.text(mb)) GB you chose. Free storage for the full amount."
    }

    /// The disk cannot be smaller than the image's disk. A desktop that installs at first start needs room: 16 GB.
    var diskFloorGB: Int {
        let image = Int(((selected.image?.logicalBytes ?? 0) + (1 << 30) - 1) >> 30)
        return max(image, system.installsDesktop ? Self.defaultDiskGB : 1)
    }

    /// The menu's sizes at or above the floor; a floor that is not one of them is added, so the picker always shows its value.
    var diskOptions: [Int] {
        let top = LinuxCatalogue.maxDiskGB
        var sizes = Set(Self.diskChoices.filter { $0 >= diskFloorGB && $0 <= top })
        if diskFloorGB <= top { sizes.insert(diskFloorGB) }
        return sizes.sorted()
    }

    var effectiveDiskGB: Int { max(diskGB, diskFloorGB) }

    var hardwareDiffers: Bool {
        cpus != defaultCPUs || memoryMB != suggestedRAMGB * 1024 || effectiveDiskGB != max(Self.defaultDiskGB, diskFloorGB)
    }

    /// Something in Customize is not the recommended value.
    var differsFromRecommended: Bool { hardwareDiffers || touch != system.defaultTouch || screen != .device }

    mutating func useRecommended() {
        cpus = defaultCPUs
        memoryText = MemoryAmount.text(suggestedRAMGB * 1024)
        diskGB = max(Self.defaultDiskGB, diskFloorGB)
        touch = system.defaultTouch
        screen = .device
    }

    // MARK: Storage

    struct Storage: Equatable {
        enum Verdict: Equatable { case fits, short(by: Int64), unknown }

        /// Includes what the desktop adds inside Linux, when it is known.
        var needed: Int64
        var afterwards: Int64
        var desktopMB: Int?
        var free: Int64
        var savedFile: Bool
        var verdict: Verdict

        var isShort: Bool { if case .short = verdict { return true }; return false }

        func text(device: String) -> String {
            let n = NewMachineModel.sizeText(needed)
            let left = free > 0 ? " This \(device) has \(NewMachineModel.sizeText(free)) free." : ""
            if isShort { return "Needs \(n) to install.\(left)" }
            let desktop = desktopMB.map { ", including \($0) MB for the desktop" } ?? ""
            if savedFile { return "Needs \(n) to install\(desktop), using the saved system file.\(left)" }
            return "Needs \(n) to install, \(NewMachineModel.sizeText(afterwards)) afterwards\(desktop).\(left)"
        }
    }

    /// `needed`: the install queue's figure for this image, which counts what is already waiting and what is on disk.
    /// The free space against it; an unknown free figure lets the install go on (InstallSpace.verdict).
    func storage(needed: Int64, free: Int64, savedFile: Bool) -> Storage {
        let image = selected.image
        let extra = Int64(selected.extraMB ?? 0) * 1_000_000
        let needed = needed + extra
        let after = (image?.unpackedBytes ?? 0) + (keepDownload ? image?.downloadBytes ?? 0 : 0) + extra
        let verdict: Storage.Verdict
        switch InstallSpace.verdict(needed: needed, free: free) {
        case .fits: verdict = .fits
        case .short(let by): verdict = .short(by: by)
        case .unknown: verdict = .unknown
        }
        return Storage(needed: needed, afterwards: after, desktopMB: selected.extraMB, free: free, savedFile: savedFile, verdict: verdict)
    }

    /// Decimal sizes as the system shows storage: "3.2 GB", "2 GB", "850 MB".
    static func sizeText(_ bytes: Int64) -> String {
        let b = Double(max(bytes, 0))
        guard (b / 1e6).rounded() >= 1000 else { return "\(Int((b / 1e6).rounded())) MB" }
        let s = String(format: "%.1f", (b / 1e8).rounded() / 10)
        return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + " GB"
    }

    // MARK: Create

    /// Why Create cannot be tapped yet; nil when it can.
    func createBlocker(storage: Storage) -> String? {
        if !selected.isAvailable { return "Choose a system." }
        if let p = nameProblem ?? userNameProblem ?? passwordProblem ?? confirmProblem ?? memoryProblem { return p }
        if storage.isShort { return storage.text(device: "device") }
        return nil
    }

    func canCreate(storage: Storage) -> Bool { createBlocker(storage: storage) == nil }

    var machineName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func diskBytes() -> Int64 { Int64(effectiveDiskGB) << 30 }

    /// What the first start needs. No password.
    func plan(now: Date = Date()) -> FirstStartPlan {
        FirstStartPlan(userName: userName, hostName: hostName, desktop: system.desktop, created: now)
    }

    /// Sets the new machine's record from the choices (the installer calls it before it saves the record).
    func configure(_ machine: inout VirtualMachine, now: Date = Date()) {
        machine.cpus = cpus
        machine.touchInput = touch
        if let size = screen.size {
            machine.screenWidth = size.width
            machine.screenHeight = size.height
        }
        machine.folders = folders.isEmpty ? nil : folders
        machine.firstStart = plan(now: now)
    }

    /// Values for the summary lines of Set Up.
    var hardwareSummary: (processors: String, memory: String, disk: String) {
        ("\(cpus)", memoryMB.map { "\(MemoryAmount.text($0)) GB" } ?? "—", "\(effectiveDiskGB) GB")
    }
}
