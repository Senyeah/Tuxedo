// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A machine name, as a name and as a folder name. Every place a name becomes a path uses folderName.
enum MachineName {
    enum Problem: Equatable { case empty, dotName, slash, control }

    /// nil when the name may be saved.
    static func problem(_ name: String) -> Problem? {
        let s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return .empty }
        if s == "." || s == ".." { return .dotName }
        if s.contains("/") { return .slash }
        if s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return .control }
        return nil
    }

    /// A name from a file: as it is when valid, with the slash and control characters swapped when not, the fallback when empty or a dot name.
    static func cleaned(_ name: String?, fallback: String) -> String {
        guard let name else { return folderName(for: fallback) }
        switch problem(name) {
        case nil: return name.trimmingCharacters(in: .whitespacesAndNewlines)
        case .empty?, .dotName?: return folderName(for: fallback)
        case .slash?, .control?: return folderName(for: name)
        }
    }

    /// Safe as one folder name in Files: no slash, colon or control character, no leading dot, 1 to 100 characters.
    static func folderName(for name: String) -> String {
        var s = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "\\", with: "-")
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        s = String(s.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Machine" : s
    }
}


/// A size in pixels, saved with a machine.
struct PixelSize: Codable, Hashable {
    var width: Int
    var height: Int
}

/// The fixed sizes the screen choices offer (R9).
enum ScreenPreset {
    static let qhd = PixelSize(width: 2560, height: 1440)
    static let fhd = PixelSize(width: 1920, height: 1080)
}

/// A machine brought over or made here: its files and its settings.
struct VirtualMachine: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var ramMB: Int
    var diskBytes: Int64
    var added = Date()
    var osName: String?
    var lastUsed: Date?
    /// The size the guest is told its screen is. Missing: the phone's own screen, or 16:9 on an iPad.
    var screenWidth: Int?
    var screenHeight: Int?
    /// This machine's own CPU count. Missing: the global tux.cpus setting.
    var cpus: Int?
    /// The external screen this machine last ran on; the "External display" choice boots at its size when none is there.
    var lastExternalScreen: PixelSize?
    /// R9: the "External display" choice. Boots at the remembered external size when no screen is there.
    var screenFollowsExternal: Bool?
    /// A9: Linux "Graphics acceleration" (virgl). Missing: off.
    var accel: Bool?
    /// Linux "Video decode": with acceleration, the guest's VA-API decodes on VideoToolbox. Missing: off.
    var video: Bool?
    var decodesVideo: Bool { accel == true && video == true }
    /// Linux "Video encode": the guest's ffmpeg on VideoToolbox (hvcodec), at 10.0.2.4:8470 and /dev/hvcodec. Missing: off.
    var encode: Bool?
    var encodesVideo: Bool { encode == true }
    /// LINUX-PLAN-12: the picture takes direct touches (the toolbar's touch switch). Missing: the pointer.
    var touchInput: Bool?
    var usesTouch: Bool { touchInput == true }
    /// Linux on the phone, upright: the picture takes the whole screen, under the status bar and the home bar. Missing: off.
    var wholeScreen: Bool?
    /// Linux: the session opens on the serial console, as it was left. Missing: the screen.
    var showsConsole: Bool?
    /// Linux: folders from the Files app, at /media/tux/<name> in the guest. Missing: none.
    var folders: [SharedFolder]?
    /// Linux: TCP ports on the phone's local networks that lead into the guest (ForwardPolicy). Missing: none.
    var forwards: [PortForward]?
    /// Linux: the guest's login user, from its image. Missing: the legacy name (a machine from before Tuxedo).
    var guestUser: String?
    var user: String { guestUser ?? Self.legacyGuestUser }
    static let legacyGuestUser = "henge" // legacy name
    /// Linux: what the guest's Tuxedo Additions agent last reported (AdditionsReport). Missing: unknown.
    var additionsReport: AdditionsReport?
    /// Linux: the person chose Not now on the account prompt (docs/guest-additions-design.md, section 8). Missing: no.
    var additionsPromptDismissed: Bool?
    /// Linux: install state (InstallQueue); missing means whole.
    var install: InstallState?
    /// What happens when the person leaves the running machine. Missing: it keeps running.
    var onClose: OnClose?
    /// When Face ID is asked. Missing: by the app's one approval (AppApproval).
    var requireFaceID: RequireFaceID?
    /// The vault's entries show in this machine's Linux wallet (VaultExposure). Missing: they do.
    var sharesVault: Bool?
    /// 1Password in Linux unlocks with no password while the vault is open to this machine. Missing: it does.
    var unlocks1Password: Bool?
    /// The problem this machine shows on its row until it is fixed or dismissed. Missing: none.
    var issue: MachineIssue?
    /// What the person chose in New Machine for the first start, with no password. Missing: a machine made before it, or added.
    var firstStart: FirstStartPlan?
    /// Linux gets a swap disk at /dev/vda0, from free storage (Tuxedo Additions turns it on). Missing: off.
    var swapDisk: Bool?
    /// The scale Linux draws at on the phone's own screen (TextScale). Missing: 2.
    var textScale: Double?
    /// The control bar is away and Linux has its room. Missing: off.
    var fullScreen: Bool?
    /// How the last session ended, with its last figures. Missing: never ran, or ran before this was kept.
    var lastRun: LastRun?

    var directory: URL { MachinePaths.directory(for: id) }
    var disk: URL { directory.appendingPathComponent("disk.img") }
    var firmware: URL { directory.appendingPathComponent("u-boot.bin") }

    static let cpuRange = 1...6
    func cpuCount(fallback: Int) -> Int { min(max(cpus ?? fallback, Self.cpuRange.lowerBound), Self.cpuRange.upperBound) }

    /// disk.img's size as the guest sees it (the file is sparse, so this is not what it takes on flash).
    var logicalDiskBytes: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: disk.path)[.size] as? Int64) ?? diskBytes
    }
}

/// The end of a session. Only an end nobody asked for shows it.
struct LastRun: Codable, Equatable, Hashable {
    enum Cause: String, Codable {
        case asked, engine, tuxedoClosed, memory

        init(from decoder: Decoder) throws {
            let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
            self = Self(rawValue: raw) ?? .engine
        }
    }

    var cause: Cause
    var started: Date
    var ended: Date
    var usedMB: Int
    /// What Tuxedo could still take. 0: unknown.
    var freeMB: Int
    /// ProcessInfo.ThermalState.
    var heat: Int
    /// The engine's own words.
    var detail: String?

    var seconds: TimeInterval { max(ended.timeIntervalSince(started), 0) }
    var limitMB: Int? { freeMB > 0 ? usedMB + freeMB : nil }

    /// iOS says nothing when it ends an app: little room at the last look points to memory.
    static func closedCause(usedMB: Int, freeMB: Int) -> Cause {
        freeMB > 0 && Double(freeMB) < Double(usedMB + freeMB) * 0.08 ? .memory : .tuxedoClosed
    }
}

/// The scales the phone's own screen offers.
enum TextScale {
    static let choices: [Double] = [1, 1.5, 2, 2.5, 3]
    static let standard = 2.0
    static func clamped(_ v: Double?) -> Double {
        guard let v, v.isFinite else { return standard }
        return choices.min { abs($0 - v) < abs($1 - v) } ?? standard
    }
}

/// The catalogue entry, saved so a relaunch needs no catalogue (LinuxImage's fields).
struct InstallImage: Codable, Hashable {
    var id: String
    var name: String
    var version: String
    var kind: String
    var diskURL: URL
    var diskBytes: Int64
    var diskSHA256: String
    var unpackedBytes: Int64
    var logicalBytes: Int64
    var firmwareURL: URL
    var firmwareBytes: Int64
    var firmwareSHA256: String
    var kernel: String?
    var minBuild: Int?
    var touch: Bool?
    var guestUser: String?

    var downloadBytes: Int64 { diskBytes + firmwareBytes }
    /// A new version is another download.
    var key: String { "\(id)@\(version)" }
}

enum InstallPhase: String, Codable {
    case queued, downloading, paused, waiting, checking, preparing, finishing, failed, cancelled, done
}

enum PreparePart: String, Codable { case decode, unpack }

/// Why an install waits; saved so a relaunch shows it before the queue runs.
enum InstallWait: Codable, Equatable, Hashable {
    case wifi
    case internet
    case storage(shortBy: Int64)
    case otherMachine(UUID)
    case diskPreparation
    case openApp
}

struct InstallFailure: Codable, Equatable, Hashable {
    enum Kind: String, Codable {
        case serverStopped, notFound, damaged, lowStorage, needsNewerApp, prepareFailed, wrongSize, other
    }
    var kind: Kind
    var bytes: Int64?
    var detail: String?

    init(_ kind: Kind, bytes: Int64? = nil, detail: String? = nil) {
        self.kind = kind
        self.bytes = bytes
        self.detail = detail
    }

    var retryable: Bool { kind != .needsNewerApp }
    var redownloads: Bool { [.damaged, .prepareFailed, .wrongSize].contains(kind) }
}

/// Install state on a machine record; a record without it is a whole machine.
struct InstallState: Codable, Equatable, Hashable {
    var image: InstallImage
    var phase: InstallPhase = .queued
    var wait: InstallWait?
    var failure: InstallFailure?
    var part: PreparePart?
    var keepDownload = true
    var deleteFile: Bool?

    init(image: InstallImage, keepDownload: Bool = true) {
        self.image = image
        self.keepDownload = keepDownload
    }
}

/// Configuration > Options > On Close. An unknown value (from a newer Tuxedo) reads as the default.
enum OnClose: String, Codable, CaseIterable {
    case askMe, shutDown, keepRunning

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .keepRunning
    }
}

/// Configuration > Security > Require Face ID. An unknown value reads as the stricter one.
enum RequireFaceID: String, Codable, CaseIterable {
    /// eachLaunch is the name in the file: the app's approval, with the time from Settings.
    case eachLaunch, everyReturn

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .everyReturn
    }
}

/// A problem saved on one machine (SHARED 3.1 "Needs attention"). The row shows it until a fix or a dismiss.
struct MachineIssue: Codable, Equatable, Hashable {
    enum Reason: String, Codable, CaseIterable {
        case noInternet, stoppedAtStart, folderUnreadable, lowStorage, needsNewerTuxedo
        case restartForSetup, restartForAdditions
        case setupStopped, setupNeedsAttention, setupNeedsPassword
        case stoppedByItself
        case other

        init(from decoder: Decoder) throws {
            let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
            self = Self(rawValue: raw) ?? .other
        }
    }

    enum Fix: Equatable { case tryAgain, details, fixFolders, freeUpSpace, restartNow, start, show, changeAccountDetails }

    var reason: Reason
    var date = Date()
    var dismissed = false
    /// Log lines for Details.
    var detail: String?

    init(_ reason: Reason, date: Date = Date(), detail: String? = nil) {
        self.reason = reason
        self.date = date
        self.detail = detail
    }

    var fix: Fix? {
        switch reason {
        case .noInternet: return .tryAgain
        case .stoppedAtStart: return .details
        case .folderUnreadable: return .fixFolders
        case .lowStorage: return .freeUpSpace
        case .needsNewerTuxedo, .other: return nil
        case .restartForSetup, .restartForAdditions: return .restartNow
        case .setupStopped, .stoppedByItself: return .start
        case .setupNeedsAttention: return .show
        case .setupNeedsPassword: return .changeAccountDetails
        }
    }

    /// Only an update fixes a machine that needs a newer Tuxedo: there is nothing to dismiss.
    var dismissable: Bool { reason != .needsNewerTuxedo }
    var showing: Bool { !dismissed }
    /// The first-start setup has not finished: it stopped, or it waits for the person.
    var setupOpen: Bool { [.setupStopped, .setupNeedsAttention, .setupNeedsPassword, .noInternet].contains(reason) }
}

/// A folder from the Files app that a Linux machine sees at /media/tux/<name> (docs/files-mount-plan.md).
struct SharedFolder: Codable, Hashable, Identifiable {
    var id = UUID()
    /// The guest's name for it (FolderPolicy.safeName).
    var name: String
    /// Only this app on this device can resolve it, so an export of the machine leaves it out.
    var bookmark: Data
    var mode: Mode = .readWrite
    /// Where it is, for settings only, e.g. "iCloud Drive › Projects".
    var displayPath: String?
    /// The last session could not resolve the bookmark: it must be picked again. Missing: no.
    var lost: Bool?

    /// Read-write is the default (the owner's decision 1). The host serves Copy-on-write read-only; the guest's overlay
    /// keeps the changes on the machine's disk.
    enum Mode: String, Codable, CaseIterable {
        case readWrite, copyOnWrite, readOnly
    }
}

/// What the guest's Tuxedo Additions agent reports (docs/guest-additions-design.md, 5.3 and 5.4). A guest of another
/// version can leave out any member: each one has a default, and a value of the wrong type counts as missing.
struct AdditionsReport: Codable, Hashable {
    var n: Int?
    var agent: String?
    var protocolVersion: Int?
    var caps = AdditionsCaps()

    enum CodingKeys: String, CodingKey { case n, agent, caps, protocolVersion = "protocol" }

    init(n: Int? = nil, agent: String? = nil, protocolVersion: Int? = nil, caps: AdditionsCaps = AdditionsCaps()) {
        self.n = n
        self.agent = agent
        self.protocolVersion = protocolVersion
        self.caps = caps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = c.lenient(Int.self, .n)
        agent = c.lenient(String.self, .agent)
        protocolVersion = c.lenient(Int.self, .protocolVersion)
        caps = c.lenient(AdditionsCaps.self, .caps) ?? AdditionsCaps()
    }
}

/// What the guest has (the `caps` of a report).
struct AdditionsCaps: Codable, Hashable {
    /// Package name to version; a package that is not installed is not in it.
    var installed: [String: String] = [:]
    var legacy = false
    /// nil: the report has no account object (a guest that cannot say).
    var account: AdditionsAccount?
    var root = false
    var network = false
    /// "labwc", "plasma", "xfce" or "none".
    var desktop = "none"
    /// Every desktop that is installed (`desktop` is the one that starts).
    var desktops: [String] = []
    var ssh: AdditionsSSH?
    var apps: [String: Bool] = [:]
    var hostname = ""
    var diskFreeMB: Int?
    /// "desktop" or "console".
    var image = "console"
    var ips: [String] = []
    var kernel = ""
    /// nil: an agent from before the swap disk.
    var swap: AdditionsSwap?
    /// How 1Password is installed. nil: it is not, or the additions are from before 1.14.0.
    var onePassword: OnePasswordInstall?

    enum CodingKeys: String, CodingKey {
        case installed, legacy, account, root, network, desktop, desktops, ssh, apps, hostname, image, ips, kernel, swap
        case onePassword = "onepassword"
        case diskFreeMB = "disk_free_mb"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let versions = c.lenient([String: String?].self, .installed) ?? [:]
        installed = versions.compactMapValues { $0 }
        legacy = c.lenient(Bool.self, .legacy) ?? false
        account = c.lenient(AdditionsAccount.self, .account)
        root = c.lenient(Bool.self, .root) ?? false
        network = c.lenient(Bool.self, .network) ?? false
        desktop = c.lenient(String.self, .desktop) ?? "none"
        desktops = c.lenient([String].self, .desktops) ?? (desktop == "none" ? [] : [desktop])
        ssh = c.lenient(AdditionsSSH.self, .ssh)
        apps = c.lenient([String: Bool].self, .apps) ?? [:]
        hostname = c.lenient(String.self, .hostname) ?? ""
        diskFreeMB = c.lenient(Int.self, .diskFreeMB)
        image = c.lenient(String.self, .image) ?? "console"
        ips = c.lenient([String].self, .ips) ?? []
        kernel = c.lenient(String.self, .kernel) ?? ""
        swap = c.lenient(AdditionsSwap.self, .swap)
        onePassword = c.lenient(String.self, .onePassword).flatMap(OnePasswordInstall.init(rawValue:))
    }
}

enum OnePasswordInstall: String, Codable, Hashable {
    /// Its polkit action is there.
    case system
    /// In /opt/1Password, and its install script did not run.
    case unregistered
    case flatpak
}

/// The guest's swaps and its Tuxedo swap disk.
struct AdditionsSwap: Codable, Hashable {
    struct Device: Codable, Hashable {
        var path = ""
        /// "file", "partition", "zram" or "tux".
        var kind = "file"
        var sizeMB = 0
        var usedMB = 0
        var active = false
        var fstab = false
        /// The swap disk can take its place: a file or a partition, on now or at boot.
        var removable: Bool { kind == "file" || kind == "partition" }

        enum CodingKeys: String, CodingKey {
            case path, kind, active, fstab
            case sizeMB = "size_mb", usedMB = "used_mb"
        }

        init(path: String = "", kind: String = "file", sizeMB: Int = 0, usedMB: Int = 0, active: Bool = false, fstab: Bool = false) {
            self.path = path
            self.kind = kind
            self.sizeMB = sizeMB
            self.usedMB = usedMB
            self.active = active
            self.fstab = fstab
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = c.lenient(String.self, .path) ?? ""
            kind = c.lenient(String.self, .kind) ?? "file"
            sizeMB = c.lenient(Int.self, .sizeMB) ?? 0
            usedMB = c.lenient(Int.self, .usedMB) ?? 0
            active = c.lenient(Bool.self, .active) ?? false
            fstab = c.lenient(Bool.self, .fstab) ?? false
        }
    }

    var devices: [Device] = []
    /// The guest has the swap disk's rule and service.
    var tuxInstalled = false
    /// The machine has the swap disk now.
    var tuxDevice = false
    var tuxActive = false

    enum CodingKeys: String, CodingKey {
        case devices
        case tuxInstalled = "tux_installed", tuxDevice = "tux_device", tuxActive = "tux_active"
    }

    init(devices: [Device] = [], tuxInstalled: Bool = false, tuxDevice: Bool = false, tuxActive: Bool = false) {
        self.devices = devices
        self.tuxInstalled = tuxInstalled
        self.tuxDevice = tuxDevice
        self.tuxActive = tuxActive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        devices = (c.lenient([Device].self, .devices) ?? []).filter { !$0.path.isEmpty }
        tuxInstalled = c.lenient(Bool.self, .tuxInstalled) ?? false
        tuxDevice = c.lenient(Bool.self, .tuxDevice) ?? false
        tuxActive = c.lenient(Bool.self, .tuxActive) ?? false
    }

    var removable: [Device] { devices.filter(\.removable) }
}

struct AdditionsAccount: Codable, Hashable {
    var name: String?
    var uid: Int?
    var exists = false
    var passwordSet = false
    /// nil: the guest did not say. Only a false starts the account prompt.
    var configured: Bool?
    var sudo = false
    /// Who the console signs in as with no password: "root", "user" or "none".
    var autologin = "none"

    enum CodingKeys: String, CodingKey {
        case name, uid, exists, configured, sudo, autologin
        case passwordSet = "password_set"
    }

    init(name: String? = nil, uid: Int? = nil, exists: Bool = false, passwordSet: Bool = false, configured: Bool? = nil,
         sudo: Bool = false, autologin: String = "none") {
        self.name = name
        self.uid = uid
        self.exists = exists
        self.passwordSet = passwordSet
        self.configured = configured
        self.sudo = sudo
        self.autologin = autologin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.lenient(String.self, .name)
        uid = c.lenient(Int.self, .uid)
        exists = c.lenient(Bool.self, .exists) ?? false
        passwordSet = c.lenient(Bool.self, .passwordSet) ?? false
        configured = c.lenient(Bool.self, .configured)
        sudo = c.lenient(Bool.self, .sudo) ?? false
        autologin = c.lenient(String.self, .autologin) ?? "none"
    }
}

struct AdditionsSSH: Codable, Hashable {
    var installed = false
    var enabled = false
    var port = 22
    var passwordAuth = true

    enum CodingKeys: String, CodingKey {
        case installed, enabled, port
        case passwordAuth = "password_auth"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        installed = c.lenient(Bool.self, .installed) ?? false
        enabled = c.lenient(Bool.self, .enabled) ?? false
        port = c.lenient(Int.self, .port) ?? 22
        passwordAuth = c.lenient(Bool.self, .passwordAuth) ?? true
    }
}

private extension KeyedDecodingContainer {
    /// nil for a missing key, a null, or a value of the wrong type.
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    /// A list where each bad element is left out. nil for a missing key or a value that is not a list.
    func lenientList<T: Decodable>(_ type: T.Type, _ key: Key) -> [T]? {
        guard let items = lenient([Lossy<T>].self, key) else { return nil }
        return items.compactMap(\.value)
    }
}

/// A port on the phone's local networks that leads to a port in a Linux guest (host/net_forward.h).
struct PortForward: Codable, Hashable, Identifiable {
    var id = UUID()
    /// Shown in settings and Details, e.g. "SSH". Missing: the guest port.
    var name: String?
    var phonePort: Int
    var guestPort: Int
    var enabled = true
}

enum MachinePaths {
    nonisolated static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Machines", isDirectory: true)
    }
    nonisolated static func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    /// The file the installer puts in a machine's folder once the guest is on its disk (it holds the release's name).
    nonisolated static let installedMarker = "installed"
    /// In a machine's folder while this app fills it (an install or an import). Removed when the folder is complete.
    nonisolated static let installingMarker = "installing"
}

/// A port forward as machine.json holds it.
struct ExportedForward: Codable, Equatable {
    var name: String?
    var phonePort: Int
    var guestPort: Int
    var enabled: Bool
}

/// A shared folder as machine.json holds it: the link is device-bound, so only the name, the mode and the place text travel.
struct ExportedFolder: Codable, Equatable {
    var name: String
    var mode: SharedFolder.Mode
    var location: String?
}

enum MachineFileError: Error, Equatable {
    case unreadable
    /// Written by a newer Tuxedo: its fields may mean something this build does not know.
    case newerFormat(Int)
}

/// machine.json in an exported or kept machine folder (SHARED 3.23). Every field but `format` is optional: an older
/// file loads, and a value of the wrong type counts as missing.
struct MachineFile: Codable, Equatable {
    static let currentFormat = 2

    /// Missing: format 1.
    var format: Int?
    var name: String?
    var ramMB: Int?
    /// Missing: VirtualMachine.legacyGuestUser.
    var guestUser: String?
    var osName: String?
    var cpus: Int?
    var screenWidth: Int?
    var screenHeight: Int?
    var screenFollowsExternal: Bool?
    var lastExternalScreen: PixelSize?
    var wholeScreen: Bool?
    var accel: Bool?
    var video: Bool?
    var encode: Bool?
    var touchInput: Bool?
    var onClose: OnClose?
    var requireFaceID: RequireFaceID?
    var sharesVault: Bool?
    var unlocks1Password: Bool?
    var textScale: Double?
    var fullScreen: Bool?
    var forwards: [ExportedForward]?
    var folders: [ExportedFolder]?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = c.lenient(Int.self, .format)
        name = c.lenient(String.self, .name)
        ramMB = c.lenient(Int.self, .ramMB)
        guestUser = c.lenient(String.self, .guestUser)
        osName = c.lenient(String.self, .osName)
        cpus = c.lenient(Int.self, .cpus)
        screenWidth = c.lenient(Int.self, .screenWidth)
        screenHeight = c.lenient(Int.self, .screenHeight)
        screenFollowsExternal = c.lenient(Bool.self, .screenFollowsExternal)
        lastExternalScreen = c.lenient(PixelSize.self, .lastExternalScreen)
        wholeScreen = c.lenient(Bool.self, .wholeScreen)
        accel = c.lenient(Bool.self, .accel)
        video = c.lenient(Bool.self, .video)
        encode = c.lenient(Bool.self, .encode)
        touchInput = c.lenient(Bool.self, .touchInput)
        onClose = c.lenient(OnClose.self, .onClose)
        requireFaceID = c.lenient(RequireFaceID.self, .requireFaceID)
        sharesVault = c.lenient(Bool.self, .sharesVault)
        unlocks1Password = c.lenient(Bool.self, .unlocks1Password)
        textScale = c.lenient(Double.self, .textScale)
        fullScreen = c.lenient(Bool.self, .fullScreen)
        forwards = c.lenientList(ExportedForward.self, .forwards)
        folders = c.lenientList(ExportedFolder.self, .folders)
    }

    /// What a machine carries into its folder. The id, dates, disk size, report, wallet and picture stay behind.
    init(_ machine: VirtualMachine) {
        format = Self.currentFormat
        name = machine.name
        ramMB = machine.ramMB
        guestUser = machine.guestUser
        osName = machine.osName
        cpus = machine.cpus
        screenWidth = machine.screenWidth
        screenHeight = machine.screenHeight
        screenFollowsExternal = machine.screenFollowsExternal
        lastExternalScreen = machine.lastExternalScreen
        wholeScreen = machine.wholeScreen
        accel = machine.accel
        video = machine.video
        encode = machine.encode
        touchInput = machine.touchInput
        onClose = machine.onClose
        requireFaceID = machine.requireFaceID
        sharesVault = machine.sharesVault
        unlocks1Password = machine.unlocks1Password
        textScale = machine.textScale
        fullScreen = machine.fullScreen
        forwards = machine.forwards.map { $0.map { ExportedForward(name: $0.name, phonePort: $0.phonePort, guestPort: $0.guestPort, enabled: $0.enabled) } }
        folders = machine.folders.map { $0.map { ExportedFolder(name: $0.name, mode: $0.mode, location: $0.displayPath) } }
    }

    /// A machine for this file's folder. A folder comes back marked lost: the person chooses it again.
    func machine(id: UUID = UUID(), diskBytes: Int64, fallbackName: String, fallbackRAMMB: Int) -> VirtualMachine {
        var m = VirtualMachine(id: id, name: MachineName.cleaned(name, fallback: fallbackName), ramMB: ramMB ?? fallbackRAMMB, diskBytes: diskBytes)
        m.guestUser = guestUser
        m.osName = osName
        m.cpus = cpus
        m.screenWidth = screenWidth
        m.screenHeight = screenHeight
        m.screenFollowsExternal = screenFollowsExternal
        m.lastExternalScreen = lastExternalScreen
        m.wholeScreen = wholeScreen
        m.accel = accel
        m.video = video
        m.encode = encode
        m.touchInput = touchInput
        m.onClose = onClose
        m.requireFaceID = requireFaceID
        m.sharesVault = sharesVault
        m.unlocks1Password = unlocks1Password
        m.textScale = textScale
        m.fullScreen = fullScreen
        m.forwards = forwards.flatMap { $0.isEmpty ? nil : $0.map { PortForward(name: $0.name, phonePort: $0.phonePort, guestPort: $0.guestPort, enabled: $0.enabled) } }
        m.folders = folders.flatMap { $0.isEmpty ? nil : $0.map { SharedFolder(name: $0.name, bookmark: Data(), mode: $0.mode, displayPath: $0.location, lost: true) } }
        return m
    }

    /// A machine that a person adds from a folder. Its disk can come from someone else, and one Face ID check would give
    /// it every shared password: the switches start off, whatever the file says.
    func added(diskBytes: Int64, fallbackName: String, fallbackRAMMB: Int) -> VirtualMachine {
        var m = machine(diskBytes: diskBytes, fallbackName: fallbackName, fallbackRAMMB: fallbackRAMMB)
        m.sharesVault = false
        m.unlocks1Password = false
        return m
    }

    /// A file from a newer format is refused, not read as if it were this one.
    static func read(_ data: Data) -> Result<MachineFile, MachineFileError> {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failure(.unreadable) }
        if let format = object["format"] as? Int, format > currentFormat { return .failure(.newerFormat(format)) }
        guard let file = try? JSONDecoder().decode(MachineFile.self, from: data) else { return .failure(.unreadable) }
        return .success(file)
    }
}

/// What an exported machine folder holds.
enum MachineFolder {
    /// Files that must be there (the disk is checked apart: disk.img or disk.img.hvsparse).
    static let required = ["u-boot.bin", "machine.json"]

    /// Files adopt moves or copies as they are; the packed disk is unpacked apart.
    static let files = required + ["disk.img"]

    /// Files in a machine folder that nothing needs once its disk is elsewhere: the picture, the old machine.json, the markers, the memory file.
    static let disposable = ["preview.jpg", "machine.json", MachinePaths.installedMarker, MachinePaths.installingMarker, "ram.tmp"]

    static func read(_ folder: URL) -> Result<MachineFile, MachineFileError> {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("machine.json")) else { return .failure(.unreadable) }
        return MachineFile.read(data)
    }

    /// nil when the file is missing, damaged or from a newer format (read says which).
    static func info(_ folder: URL) -> MachineFile? { try? read(folder).get() }

    /// machine.json for an export.
    static func exportInfo(_ machine: VirtualMachine) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(MachineFile(machine)),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ["name": machine.name, "ramMB": machine.ramMB] }
        return object
    }

    static func infoData(_ machine: VirtualMachine) -> Data {
        (try? JSONSerialization.data(withJSONObject: exportInfo(machine), options: [.sortedKeys])) ?? Data()
    }

    /// machine.json, and the installed marker when it is not there: a folder that names itself can be found again.
    static func writeIdentity(of machine: VirtualMachine, in folder: URL) throws {
        try infoData(machine).write(to: folder.appendingPathComponent("machine.json"), options: .atomic)
        let marker = folder.appendingPathComponent(MachinePaths.installedMarker)
        if !FileManager.default.fileExists(atPath: marker.path) {
            try (machine.osName ?? "").write(to: marker, atomically: true, encoding: .utf8)
        }
    }
}

enum PreviewShape {
    /// The saved picture's own shape: a phone-native Linux screen is not 16:9.
    static func aspect(width: Double, height: Double, fallback: Double) -> Double {
        width > 0 && height > 0 && width.isFinite && height.isFinite ? width / height : fallback
    }
}

/// A record of machines.json that did not decode. It is kept as it was, so a save does not lose it.
struct RawRecord: Equatable {
    var data: Data
    var id: UUID?
}

/// machines.json, one record at a time.
struct ListRead: Equatable {
    var machines: [VirtualMachine]
    var unreadable: [RawRecord]
}

enum MachineList {
    private struct Lossy: Decodable {
        let value: VirtualMachine?
        init(from decoder: Decoder) throws { value = try? VirtualMachine(from: decoder) }
    }

    /// nil when the file is not a list at all. A bad record is left out and kept raw; the others load.
    static func read(_ data: Data) -> ListRead? {
        guard let objects = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              let records = try? JSONDecoder().decode([Lossy].self, from: data), records.count == objects.count else { return nil }
        var machines: [VirtualMachine] = []
        var bad: [RawRecord] = []
        for (record, object) in zip(records, objects) {
            if let machine = record.value { machines.append(machine); continue }
            let id = ((object as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:))
            // Wrapped in a list, so a number or a string is kept too; the brackets come off.
            if let wrapped = try? JSONSerialization.data(withJSONObject: [object]) {
                bad.append(RawRecord(data: Data(wrapped.dropFirst().dropLast()), id: id))
            }
        }
        return ListRead(machines: machines, unreadable: bad)
    }

    /// The records that load, minus a whole machine with no disk (partition keeps those). nil when the file is not a list.
    static func decode(_ data: Data, diskExists: (VirtualMachine) -> Bool = { FileManager.default.fileExists(atPath: $0.disk.path) }) -> [VirtualMachine]? {
        guard let read = read(data) else { return nil }
        let parts = partition(read.machines, diskExists: diskExists)
        return parts.whole + parts.installing
    }

    struct Parts: Equatable {
        var whole: [VirtualMachine]
        var installing: [VirtualMachine]
        /// The record is there and the disk is not: the record is kept, the row says so.
        var missingDisk: [VirtualMachine]
    }

    static func partition(_ machines: [VirtualMachine], diskExists: (VirtualMachine) -> Bool = { FileManager.default.fileExists(atPath: $0.disk.path) }) -> Parts {
        var parts = Parts(whole: [], installing: [], missingDisk: [])
        for m in machines {
            if m.install != nil { parts.installing.append(m) } // an install has no disk yet
            else if diskExists(m) { parts.whole.append(m) }
            else { parts.missingDisk.append(m) }
        }
        return parts
    }

    /// A finished install that was never listed: marker, readable machine.json, disk and firmware, and no installing marker.
    static func recover(id: UUID, folder: URL, defaultRAMMB: Int) -> VirtualMachine? {
        let fm = FileManager.default
        let marker = folder.appendingPathComponent(MachinePaths.installedMarker)
        guard !fm.fileExists(atPath: folder.appendingPathComponent(MachinePaths.installingMarker).path), // a job still fills it
              fm.fileExists(atPath: marker.path),
              case .success(let info) = MachineFolder.read(folder),
              fm.fileExists(atPath: folder.appendingPathComponent("disk.img").path) else { return nil }
        guard fm.fileExists(atPath: folder.appendingPathComponent("u-boot.bin").path) else { return nil }
        let size = (try? fm.attributesOfItem(atPath: folder.appendingPathComponent("disk.img").path)[.size] as? Int64) ?? 0
        var machine = info.machine(id: id, diskBytes: size, fallbackName: "Linux", fallbackRAMMB: defaultRAMMB)
        let os = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !os.isEmpty { machine.osName = os }
        return machine
    }

    static let tabTitle = "Machines"
    static let othersHeading = "Other machines"
}

enum DiskGrowth {
    /// Extends a sparse disk image. It never shrinks: the guest's partitions would be cut.
    static func grow(_ disk: URL, toBytes: Int64) throws {
        let handle = try FileHandle(forUpdating: disk)
        defer { try? handle.close() }
        let now = Int64(try handle.seekToEnd())
        guard toBytes > now else {
            throw NSError(domain: "Tux", code: 2, userInfo: [NSLocalizedDescriptionKey: "A disk can only grow."])
        }
        try handle.truncate(atOffset: UInt64(toBytes))
    }
}

/// Why a machine stopped (the app maps TuxVmOutcome to this) and what to tell the person.
enum StopKind { case shutdown, restart, hostStop, error }

enum StopText {
    static func title(_ kind: StopKind) -> String {
        let name = "Debian"
        switch kind {
        case .shutdown: return "\(name) shut down"
        case .restart: return "\(name) requested a restart"
        case .hostStop: return "\(name) stopped"
        case .error: return "\(name) stopped unexpectedly"
        }
    }

    static func detail(_ kind: StopKind, reason: String) -> String {
        let next = "You can start this machine again or return to your machines."
        switch kind {
        case .shutdown, .hostStop: return next
        case .restart: return "The machine is ready to start again."
        case .error: return "The machine stopped: \(reason). " + next
        }
    }

    static let startLabel = "Start"
}

/// What the person chose in New Machine for the first start, kept on the machine record. It never holds the password
/// (that is the Keychain item, FirstBootSecret). Decoding never throws: a record with a bad plan still loads.
struct FirstStartPlan: Codable, Equatable, Hashable {
    /// The desktop Linux installs at the first start. The Tuxedo desktop image has its own, so it is `none`.
    enum Desktop: String, Codable { case none, plasma, xfce }

    enum Status: String, Codable { case pending, running, done, failed, skipped }

    /// One step of the first-start job (the ids are the agent's, AdditionsJob).
    struct Step: Codable, Equatable, Hashable {
        var id: String
        var status: Status = .pending
        var attempts = 0
        /// The last failure code the guest sent.
        var code: String?
    }

    static let accountStep = "user.setup"
    static let hostNameStep = "hostname.set"
    static let desktopStep = "desktop.install"
    static let sshStep = "ssh.configure"

    var userName: String
    var hostName: String
    var desktop: Desktop
    /// The screen signs in as this account with no password.
    var signInAutomatically: Bool
    /// The Keychain item asks for Face ID or the passcode.
    var protectedByFaceID: Bool
    var created: Date
    var steps: [Step]

    init(userName: String, hostName: String, desktop: Desktop = .none, ssh: Bool = false, signInAutomatically: Bool = true,
         protectedByFaceID: Bool = true, created: Date = Date()) {
        self.userName = userName
        self.hostName = hostName
        self.desktop = desktop
        self.signInAutomatically = signInAutomatically
        self.protectedByFaceID = protectedByFaceID
        self.created = created
        steps = Self.initialSteps(desktop: desktop, ssh: ssh)
    }

    /// SSH comes after the account and before the desktop.
    static func initialSteps(desktop: Desktop, ssh: Bool = false) -> [Step] {
        var ids = [accountStep, hostNameStep]
        if ssh { ids.append(sshStep) }
        if desktop != .none { ids.append(desktopStep) }
        return ids.map { Step(id: $0) }
    }

    /// Some step has not finished.
    var isOpen: Bool { steps.contains { $0.status != .done && $0.status != .skipped } }

    enum CodingKeys: String, CodingKey { case userName, hostName, desktop, signInAutomatically, protectedByFaceID, created, steps }

    /// A plan of the wrong type, or with no usable step, does not decode (a machine record reads it as no plan: see below).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let name = Self.value(String.self, c, .userName), let steps = Self.steps(c), !steps.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a first-start plan"))
        }
        userName = name
        hostName = Self.value(String.self, c, .hostName) ?? ""
        desktop = Self.value(String.self, c, .desktop).flatMap(Desktop.init(rawValue:)) ?? .none
        signInAutomatically = Self.value(Bool.self, c, .signInAutomatically) ?? true
        protectedByFaceID = Self.value(Bool.self, c, .protectedByFaceID) ?? true
        created = Self.value(Date.self, c, .created) ?? Date(timeIntervalSince1970: 0)
        self.steps = steps
    }

    private static func value<T: Decodable>(_ type: T.Type, _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> T? {
        (try? c.decodeIfPresent(type, forKey: key)) ?? nil
    }

    private struct Lossy: Decodable {
        let step: Step?
        init(from decoder: Decoder) throws { step = try? Step(from: decoder) }
    }

    /// Each bad step is left out; missing key or a value that is not a list gives nil.
    private static func steps(_ c: KeyedDecodingContainer<CodingKeys>) -> [Step]? {
        guard let items = value([Lossy].self, c, .steps) else { return nil }
        return items.compactMap(\.step)
    }
}

extension KeyedDecodingContainer {
    /// The record's `firstStart`: a value that is not a usable plan reads as none, so the machine still loads.
    func decodeIfPresent(_ type: FirstStartPlan.Type, forKey key: Key) throws -> FirstStartPlan? {
        guard contains(key) else { return nil }
        return try? decode(FirstStartPlan.self, forKey: key)
    }
}
