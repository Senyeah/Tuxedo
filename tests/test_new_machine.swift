// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// NewMachineModel: the two pages of the assistant (choices, rules, storage, the values Create makes), FirstStartPlan
// (old records still decode, no password) and FirstBootRules (which saved passwords the launch sweep deletes).
@main
struct NewMachineTests {
    static var failures = 0
    static var total = 0

    static func check(_ what: String, _ ok: Bool) {
        total += 1
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let gb: Int64 = 1_000_000_000
    static let gib: Int64 = 1 << 30

    // The live catalogue (23/11/2026) as the model sees it: no touch, no reservedUsers, no optional field at all.
    static func image(_ kind: String, disk: Int64, unpacked: Int64, minBuild: Int? = nil, guest: String? = "tux", reserved: [String]? = nil) -> LinuxImage {
        LinuxImage(id: "debian-\(kind)", name: "Debian 13 (\(kind))", version: "20261115", kind: kind,
                   diskURL: URL(string: "https://example.test/\(kind).lzfse")!, diskBytes: disk, diskSHA256: "x", unpackedBytes: unpacked,
                   logicalBytes: 3 << 30, firmwareURL: URL(string: "https://example.test/u-boot.bin")!, firmwareBytes: 1_506_312,
                   firmwareSHA256: "y", kernel: nil, minBuild: minBuild, touch: nil, guestUser: guest, reservedUsers: reserved)
    }

    static let desktop = image("desktop", disk: 352_426_547, unpacked: 893_421_344)
    static let console = image("console", disk: 239_156_970, unpacked: 558_924_960)

    static func model(_ images: [LinuxImage] = [desktop, console], names: [String] = []) -> NewMachineModel {
        NewMachineModel(images: images, extraMB: ["plasma": 455, "xfce": 95], existingNames: names, suggestedRAMGB: 4, defaultCPUs: 4, appBuild: 200)
    }

    static func main() throws {
        system()
        accountStatics()
        names()
        account()
        hardware()
        storage()
        create()
        try plan()
        try oldRecords()
        sweep()
        installing()
        if failures > 0 { exit(1) }
        print("new machine: ok (\(total) checks)")
    }

    // The rules Change Account Details reuses.
    static func accountStatics() {
        check("static user rule", NewMachineModel.userNameProblem("tux", image: desktop) == nil && NewMachineModel.userNameProblem("root", image: desktop) != nil)
        check("a name the guest refused is blocked for this edit", NewMachineModel.userNameProblem("sam", image: nil, extra: ["sam"]) == "Linux already uses this name. Choose another name.")
        check("the refused name is not blocked without it", NewMachineModel.userNameProblem("sam", image: nil) == nil)
        check("static password rules", NewMachineModel.passwordProblem("") == "Enter a password." && NewMachineModel.passwordProblem("abc") == "Use at least 4 characters." && NewMachineModel.passwordProblem("abcd") == nil)
        check("static confirm rule", NewMachineModel.confirmProblem("abcd", "abce") != nil && NewMachineModel.confirmProblem("abcd", "abcd") == nil && NewMachineModel.confirmProblem("", "x") == nil)
    }

    // MARK: System page

    static func system() {
        var m = model()
        let o = m.options
        check("four rows in order", o.map(\.system) == [.plasma, .xfce, .tuxedoDesktop, .terminal])
        check("the Tuxedo row is the desktop entry, the others the console entry", o[2].image?.kind == "desktop" && o[0].image?.kind == "console" && o[3].image?.kind == "console")
        check("all available", o.allSatisfy(\.isAvailable))
        check("row texts", o.map(\.system.title) == ["KDE Plasma", "Xfce", "Tuxedo Desktop", "Terminal"]
              && o.map(\.detail) == ["Full desktop, installs in Linux", "Small desktop, installs in Linux", "Light, made for touch", "No desktop"])
        check("sizes include what the desktop adds", o.map(\.size) == ["695 MB", "335 MB", "353 MB", "240 MB"])
        check("preselected row", m.system == .tuxedoDesktop && m.name == "Debian Desktop" && m.touch)

        // an entry with none of the optional fields, and no actions.json size
        let bare = NewMachineModel(images: [desktop, console])
        check("no extra size: the download alone", bare.options[0].size == "240 MB")
        check("a bare entry can be continued", bare.canContinue)

        // one kind missing
        let only = model([console])
        check("desktop row missing", only.options[2].availability == .missing && only.options[2].detail == "Not available now" && only.options[2].size == nil)
        check("console rows stay", only.options[0].isAvailable && only.options[3].isAvailable)
        check("Continue is off for the missing row", !only.canContinue)
        var chosen = only
        chosen.choose(.terminal)
        check("Continue is on for the terminal", chosen.canContinue)
        check("nothing at all", !model([]).canContinue && model([]).options.allSatisfy { $0.availability == .missing })

        // a row that cannot be installed gives way
        var fallback = model([console])
        check("the first row is selected but missing", !fallback.selected.isAvailable)
        fallback.ensureAvailable()
        check("the first available row takes over", fallback.system == .plasma && fallback.selected.isAvailable && fallback.canContinue && fallback.name == "Debian Plasma")
        var kept = model()
        kept.choose(.xfce)
        kept.ensureAvailable()
        check("an available choice stays", kept.system == .xfce)
        var none = model([])
        none.ensureAvailable()
        check("nothing available: nothing changes", none.system == .tuxedoDesktop)

        // needs a newer app
        let newer = model([image("desktop", disk: 1, unpacked: 1, minBuild: 999), console])
        check("minBuild above the app", newer.options[2].availability == .needsNewerApp && !newer.canContinue)
        check("minBuild equal to the app is fine", model([image("desktop", disk: 1, unpacked: 1, minBuild: 200), console]).canContinue)

        // choosing a row
        m.choose(.terminal)
        check("terminal: name and pointer", m.name == "Debian Terminal" && !m.touch)
        m.choose(.plasma)
        check("plasma: name and touch", m.name == "Debian Plasma" && m.touch && m.plan().desktop == .plasma)
        m.rename("My box")
        m.choose(.xfce)
        check("a typed name stays", m.name == "My box")
        let dup = model(names: ["Debian Desktop", "debian desktop 2"])
        check("default name already taken", dup.name == "Debian Desktop 3")
    }

    // MARK: Machine name

    static func names() {
        var m = model(names: ["Work"])
        check("default name is fine", m.nameProblem == nil)
        m.rename("")
        check("empty", m.nameProblem == "Enter a name for the machine.")
        m.rename("   ")
        check("blank", m.nameProblem == "Enter a name for the machine.")
        m.rename("work")
        check("duplicate, any case", m.nameProblem == "Another machine has this name.")
        m.rename(" Work ")
        check("duplicate with spaces", m.nameProblem == "Another machine has this name.")
        m.rename("a/b")
        check("slash", m.nameProblem == "Use a name with no slash and no control character.")
        m.rename("a\u{7}b")
        check("control character", m.nameProblem != nil)
        m.rename("..")
        check("dot name", m.nameProblem != nil)
        m.rename(String(repeating: "a", count: 101))
        check("too long", m.nameProblem == "Use 100 characters or fewer.")
        m.rename("日本語")
        check("only letters Linux cannot use: no host name", m.hostName == "" && m.nameProblem == "Use at least one letter or number in the name.")
        m.rename("Café Ünï 2")
        check("accents go, spaces become a dash", m.hostName == "cafe-uni-2" && m.nameProblem == nil)
        check("host name rule", AdditionsPolicy.validHostName(m.hostName))
        check("runs of other characters make one dash, ends are cut", NewMachineModel.hostName(from: "--A!!  b__") == "a-b")
        check("63 bytes at most", NewMachineModel.hostName(from: String(repeating: "ab-", count: 40)).utf8.count <= 63
              && !NewMachineModel.hostName(from: String(repeating: "ab-", count: 40)).hasSuffix("-"))
        check("a name is checked against installing machines too", model(names: ["Debian Desktop"]).name != "Debian Desktop")
    }

    // MARK: Account

    static func account() {
        var m = model()
        check("tux is allowed (the image's own account)", m.userName == "tux" && m.userNameProblem == nil)
        for bad in ["", "Tux", "1abc", "a b", "a:b", String(repeating: "a", count: 33), "tüx"] {
            m.userName = bad
            check("bad user name '\(bad)'", m.userNameProblem != nil)
        }
        m.userName = ""
        check("empty user name text", m.userNameProblem == "Enter a user name.")
        m.userName = "Tux"
        check("rule text", m.userNameProblem == "Use lowercase letters, numbers, - or _, starting with a letter or _, up to 32 characters.")
        for reserved in ["root", "daemon", "nobody", "www-data", "sys", "_apt", "systemd-network"] {
            m.userName = reserved
            check("reserved '\(reserved)'", m.userNameProblem == "Linux already uses this name. Choose another name.")
        }
        m.userName = "_"
        check("a single underscore is a valid name", m.userNameProblem == nil)
        m.userName = "sam-2"
        check("a normal name", m.userNameProblem == nil)

        // the catalogue's list adds to the built-in one
        let custom = model([image("desktop", disk: 1, unpacked: 1, reserved: ["root", "tux", "zzcustom"]), console])
        var c = custom
        c.userName = "zzcustom"
        check("a name only the catalogue lists", c.userNameProblem != nil)
        c.userName = "daemon"
        check("a built-in name the catalogue left out is still reserved", c.userNameProblem != nil)
        c.userName = "tux"
        check("the image's own account is never reserved", c.userNameProblem == nil)
        let empty = model([image("desktop", disk: 1, unpacked: 1, reserved: []), console])
        var e = empty
        for name in ["root", "sudo", "adm", "staff", "users", "sshd", "www-data", "messagebus", "avahi", "polkitd", "tty", "disk", "audio", "video",
                     "plugdev", "netdev", "shadow", "utmp", "input", "kvm", "render", "nogroup", "systemd-journal"] {
            e.userName = name
            check("an empty catalogue list still reserves \(name)", e.userNameProblem != nil)
        }
        let own = model([image("desktop", disk: 1, unpacked: 1, guest: "sudo"), console])
        var o = own
        o.userName = "sudo"
        check("the guestUser is allowed even when it is a built-in name", o.userNameProblem == nil)

        // password
        m.userName = "tux"
        check("empty password", m.passwordProblem == "Enter a password.")
        m.password = "abc"
        check("too short", m.passwordProblem == "Use at least 4 characters.")
        m.password = "abcd"
        check("four characters pass", m.passwordProblem == nil)
        m.password = "ab\ncd"
        check("line break", m.passwordProblem == AdditionsText.passwordControl)
        m.password = "ab\u{7f}cd"
        check("control character", m.passwordProblem == AdditionsText.passwordControl)
        m.password = String(repeating: "é", count: 65)
        check("129 bytes", m.passwordProblem == AdditionsText.passwordLong)
        m.password = String(repeating: "é", count: 64)
        check("128 bytes pass", m.passwordProblem == nil)
        m.password = "pa:ss word"
        check("colon and space are allowed", m.passwordProblem == nil)
    }

    // MARK: Hardware

    static func hardware() {
        var m = model()
        check("memory default is the device's value", m.memoryText == "4" && m.memoryMB == 4096 && m.memoryNote == nil)
        check("processors default", m.cpus == 4)
        check("disk default 16 GB", m.effectiveDiskGB == 16 && m.diskBytes() == 16 * gib)
        check("not changed", !m.hardwareDiffers)
        m.memoryText = "6"
        check("above the suggested value warns", m.memoryNote == "More than 4 GB can make iOS close Tuxedo when Linux is busy." && m.hardwareDiffers)
        m.memoryText = "1.25"
        check("a step of 0.5 only", m.memoryProblem == MemoryAmount.Problem.notAStep.message && m.memoryMB == nil)
        m.memoryText = "17"
        check("16 GB at most", m.memoryProblem == MemoryAmount.Problem.tooLarge.message)
        m.memoryText = "0.5"
        check("1 GB at least", m.memoryProblem == MemoryAmount.Problem.tooSmall.message)
        m.memoryText = ""
        check("empty memory", m.memoryProblem == MemoryAmount.Problem.empty.message)
        m.memoryText = "1,5"
        check("a comma works", m.memoryMB == 1536)
        let big = NewMachineModel(images: [desktop, console], suggestedRAMGB: 8)
        check("the suggested memory follows the device", big.memoryText == "8" && big.memoryMB == 8192)
        // what the engine would give
        check("room for the memory: no cut", m.memoryCut(free: 100 * gib, largestMappingMB: 16896) == nil)
        m.memoryText = "4"
        check("5 GB free cuts 4 GB to 3", m.memoryCut(free: 5 * gib, largestMappingMB: 16896) == "Running with 3 GB, not the 4 GB you chose. Free storage for the full amount.")
        check("unknown free space cuts nothing", m.memoryCut(free: 0, largestMappingMB: 16896) == nil)

        // disk menu
        let ds = m.diskOptions
        check("the image's own 3 GB floor is a choice, so the picker always has a value", ds == [3, 8, 16, 32, 64, 128, 256, 512] && ds.contains(m.effectiveDiskGB))
        var p = model()
        p.choose(.plasma)
        check("a desktop that installs later needs 16 GB at least", p.diskOptions == [16, 32, 64, 128, 256, 512] && p.effectiveDiskGB == 16)
        var big2 = model([image("desktop", disk: 1, unpacked: 1), LinuxImage(id: "c", name: "c", version: "1", kind: "console",
                         diskURL: URL(string: "https://e.test/a")!, diskBytes: 1, diskSHA256: "", unpackedBytes: 1, logicalBytes: 20 << 30,
                         firmwareURL: URL(string: "https://e.test/b")!, firmwareBytes: 1, firmwareSHA256: "")])
        big2.choose(.terminal)
        check("the disk cannot be under the image's disk", big2.diskOptions == [20, 32, 64, 128, 256, 512] && big2.diskFloorGB == 20 && big2.diskOptions.contains(big2.effectiveDiskGB))
        big2.diskGB = 8
        check("a smaller choice rises to the floor", big2.effectiveDiskGB == 20)
        var r = model()
        r.cpus = 2; r.memoryText = "2"; r.diskGB = 64; r.touch = false; r.screen = .quadHD
        r.useRecommended()
        check("Use Recommended Settings", r.cpus == 4 && r.memoryMB == 4096 && r.effectiveDiskGB == 16 && r.touch && r.screen == .device)
        var cpuBound = NewMachineModel(defaultCPUs: 99)
        check("cpu default is clamped", cpuBound.defaultCPUs == 6)
        cpuBound.cpus = 1
        check("cpu range", NewMachineModel.cpuRange == 1...6)
    }

    // MARK: Storage

    static func storage() {
        let m = model()
        let live = desktop.spaceNeeded()
        check("live file: the image's own figure", live == 352_426_547 + 1_506_312 + 893_421_344 + gib)
        let queue = InstallQueue().spaceIfAdding(InstallImage.of(desktop), received: 0)
        // the queue counts the decoded file and the disk together: 2 x unpacked + 1 GiB + download
        check("queue figure for the desktop", queue == 352_426_547 + 1_506_312 + 2 * 893_421_344 + gib)
        let fits = m.storage(needed: queue, free: 21_300_000_000, savedFile: false)
        check("fits", fits.verdict == .fits && !fits.isShort)
        check("text", fits.text(device: "iPhone") == "Needs 3.2 GB to install, 1.2 GB afterwards. This iPhone has 21.3 GB free.")
        let saved = m.storage(needed: 2_900_000_000, free: 21_300_000_000, savedFile: true)
        check("saved file text", saved.text(device: "iPhone") == "Needs 2.9 GB to install, using the saved system file. This iPhone has 21.3 GB free.")
        let short = m.storage(needed: queue, free: 2 * gb, savedFile: false)
        check("too little space", short.isShort && short.verdict == .short(by: queue - 2 * gb))
        check("short text", short.text(device: "iPad") == "Needs 3.2 GB to install. This iPad has 2 GB free.")
        check("Create is blocked", !m.canCreate(storage: short))
        let exact = m.storage(needed: 5 * gb, free: 5 * gb, savedFile: false)
        check("exactly enough fits", exact.verdict == .fits)
        let unknown = m.storage(needed: queue, free: 0, savedFile: false)
        check("an unknown free figure goes on", unknown.verdict == .unknown && !unknown.isShort)
        check("unknown free: no free sentence", !unknown.text(device: "iPhone").contains("has"))
        // a desktop that installs at first start adds its size to the need, and the line says how much
        var pl = model()
        pl.choose(.plasma)
        let plan1 = pl.storage(needed: 2_432_255_026, free: 21_300_000_000, savedFile: false)
        check("Plasma adds its 455 MB", plan1.needed == 2_432_255_026 + 455_000_000 && plan1.desktopMB == 455)
        check("and the line shows it", plan1.text(device: "iPhone") == "Needs 2.9 GB to install, 1.3 GB afterwards, including 455 MB for the desktop. This iPhone has 21.3 GB free.")
        check("a desktop that fits only without the extra is short", pl.storage(needed: 2_432_255_026, free: 2_700_000_000, savedFile: false).isShort)
        check("the Tuxedo desktop adds nothing", m.storage(needed: queue, free: 21_300_000_000, savedFile: false).desktopMB == nil)
        check("a size just under 1 GB rounds into GB", NewMachineModel.sizeText(999_999_999) == "1 GB" && NewMachineModel.sizeText(999_499_999) == "999 MB"
              && NewMachineModel.sizeText(1_000_000_000) == "1 GB" && NewMachineModel.sizeText(1_049_000_000) == "1 GB" && NewMachineModel.sizeText(1_050_000_000) == "1.1 GB")
        var drop = m
        drop.keepDownload = false
        check("afterwards without the download", drop.storage(needed: queue, free: 50 * gb, savedFile: false).afterwards == 893_421_344)
    }

    // MARK: Create

    static func create() {
        var m = model(names: ["Other"])
        let ok = m.storage(needed: 3 * gb, free: 50 * gb, savedFile: false)
        check("blocked until a password", m.createBlocker(storage: ok) == "Enter a password.")
        m.password = "secret1"
        check("ready", m.canCreate(storage: ok) && m.createBlocker(storage: ok) == nil)
        m.memoryText = "x"
        check("a bad memory blocks", !m.canCreate(storage: ok))
        m.memoryText = "4"
        m.userName = "root"
        check("a reserved user blocks", !m.canCreate(storage: ok))
        m.userName = "tux"
        let missing = model([console])
        check("a missing system blocks", missing.createBlocker(storage: ok) == "Choose a system.")

        m.cpus = 3; m.screen = .fullHD; m.touch = false
        m.folders = [SharedFolder(name: "Projects", bookmark: Data([1]))]
        m.rename("  Work  ")
        var machine = VirtualMachine(name: m.machineName, ramMB: m.memoryMB!, diskBytes: m.diskBytes())
        m.configure(&machine, now: Date(timeIntervalSince1970: 1000))
        check("name trimmed", m.machineName == "Work" && machine.name == "Work")
        check("record gets the choices", machine.cpus == 3 && machine.touchInput == false && machine.screenWidth == 1920 && machine.screenHeight == 1080
              && machine.folders?.count == 1 && machine.ramMB == 4096)
        check("record gets the plan", machine.firstStart?.userName == "tux" && machine.firstStart?.hostName == "work" && machine.firstStart?.desktop == FirstStartPlan.Desktop.none)
        var auto = model()
        auto.password = "abcd"
        var plain = VirtualMachine(name: "A", ramMB: 1024, diskBytes: 1 << 30)
        auto.configure(&plain)
        check("screen follows the device: no size saved, no folders", plain.screenWidth == nil && plain.screenHeight == nil && plain.folders == nil)
        let blob = (try? JSONEncoder().encode(machine)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("the password is nowhere in the record", !blob.contains("secret1") && !blob.contains("password"))
        check("no SSH unless allowed", machine.forwards == nil && machine.firstStart?.steps.contains { $0.id == "ssh.configure" } == false)
        var ssh = model()
        ssh.allowSSH = true
        var open = VirtualMachine(name: "S", ramMB: 1024, diskBytes: 1 << 30)
        ssh.configure(&open)
        check("Allow SSH: a plan step and one forward", open.firstStart?.steps.map(\.id) == ["user.setup", "hostname.set", "ssh.configure"]
              && open.forwards?.map { [$0.phonePort, $0.guestPort] } == [[2222, 22]] && open.forwards?.first?.enabled == true && open.forwards?.first?.name == "SSH")
        check("the Hardware row", model().hardwareSummary == "4 processors, 4 GB")
        var plasma = model()
        plasma.choose(.plasma)
        check("Plasma plan has a desktop step", plasma.plan().steps.map(\.id) == ["user.setup", "hostname.set", "desktop.install"])
        check("Terminal plan has no desktop step", { var t = model(); t.choose(.terminal); return t.plan().steps.map(\.id) == ["user.setup", "hostname.set"] }())
    }

    // MARK: FirstStartPlan

    static func plan() throws {
        let p = FirstStartPlan(userName: "tux", hostName: "debian", desktop: .xfce, created: Date(timeIntervalSince1970: 5))
        let back = try JSONDecoder().decode(FirstStartPlan.self, from: JSONEncoder().encode(p))
        check("the plan round trips", back == p && p.isOpen)
        var done = p
        for i in done.steps.indices { done.steps[i].status = .done }
        check("a plan with every step done is closed", !done.isOpen)
        let json = String(data: try JSONEncoder().encode(p), encoding: .utf8)!
        check("no password key", !json.lowercased().contains("password"))
        // a plan of the wrong type, or with no usable step, is no plan (on a record: nil, the machine still loads)
        for text in ["{}", "[]", "5", "\"x\"", "{\"userName\":7,\"steps\":\"no\"}", "{\"userName\":\"tux\"}", "{\"userName\":\"tux\",\"steps\":[]}",
                     "{\"userName\":\"tux\",\"steps\":[{\"id\":1}]}", "{\"desktop\":\"plasma\",\"steps\":[{\"id\":\"user.setup\",\"status\":\"done\",\"attempts\":1}]}"] {
            check("unusable plan \(text) does not decode", (try? JSONDecoder().decode(FirstStartPlan.self, from: Data(text.utf8))) == nil)
            let record = "[{\"id\":\"6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F\",\"name\":\"M\",\"ramMB\":2048,\"diskBytes\":1,\"added\":785000000.25,\"firstStart\":\(text)}]"
            let read = MachineList.read(Data(record.utf8))
            check("a record with plan \(text) loads with no plan", read?.machines.count == 1 && read?.unreadable.isEmpty == true && read?.machines[0].firstStart == nil)
        }
        let odd = try JSONDecoder().decode(FirstStartPlan.self, from: Data("{\"userName\":\"tux\",\"desktop\":\"gnome\",\"steps\":[{\"id\":1},{\"id\":\"user.setup\",\"status\":\"done\",\"attempts\":1}]}".utf8))
        check("an unknown desktop is none, a bad step is left out", odd.desktop == FirstStartPlan.Desktop.none && odd.steps.count == 1 && odd.steps[0].status == .done && odd.userName == "tux")
    }

    // MARK: Old records

    // The real record a phone has today (no firstStart key), and a record of an install in progress.
    static let oldRecord = """
    [{"id":"6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F","name":"Work Debian","ramMB":6144,"diskBytes":17179869184,
      "added":785000000.25,"lastUsed":785123456.5,"osName":"Debian 13","cpus":4,"guestUser":"tux","touchInput":true}]
    """

    static func oldRecords() throws {
        let read = MachineList.read(Data(oldRecord.utf8))!
        check("an old record loads", read.machines.count == 1 && read.unreadable.isEmpty)
        check("with no plan", read.machines[0].firstStart == nil && read.machines[0].name == "Work Debian")
        let again = MachineList.read(try JSONEncoder().encode(read.machines))!
        check("and writes back the same", again.machines == read.machines)
        let key = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(read.machines)) as? [[String: Any]])?[0]["firstStart"]
        check("no firstStart key is written for a machine without a plan", key == nil)

        // a record with a plan, and a record whose plan is wrong in type
        var planned = read.machines[0]
        planned.firstStart = FirstStartPlan(userName: "sam", hostName: "work", desktop: .plasma)
        let listed = MachineList.read(try JSONEncoder().encode([planned]))!
        check("a plan round trips on the record", listed.machines == [planned])
        let bad = oldRecord.replacingOccurrences(of: "\"touchInput\":true", with: "\"touchInput\":true,\"firstStart\":42")
        let damaged = MachineList.read(Data(bad.utf8))!
        check("a plan of the wrong type is no plan and the machine is readable", damaged.machines.count == 1 && damaged.unreadable.isEmpty && damaged.machines[0].firstStart == nil)

        // format 2 machine.json: no field for the plan, and an export does not carry one
        let file = """
        {"format":2,"name":"Work","ramMB":4096,"guestUser":"tux","cpus":2,"touchInput":true}
        """
        guard case .success(let f) = MachineFile.read(Data(file.utf8)) else { check("format 2 reads", false); return }
        let m = f.machine(diskBytes: 1 << 30, fallbackName: "x", fallbackRAMMB: 1024)
        check("a format 2 file gives a machine with no plan", f.format == 2 && m.firstStart == nil && m.name == "Work")
        check("an export has no plan and no password", !String(data: MachineFolder.infoData(planned), encoding: .utf8)!.contains("firstStart"))
    }

    // MARK: Installing page

    static func lines(_ row: InstallRow?, phase: InstallPhase? = nil, checking: Bool = false, received: Int64 = 212_000_000, total: Int64 = 353_000_000,
                      fraction: Double = 0.4, other: [UUID: String] = [:]) -> InstallingLines {
        var f = InstallingModel.Facts()
        f.row = row; f.phase = phase; f.checking = checking; f.received = received; f.total = total; f.fraction = fraction
        f.name = "Work"; f.otherName = { other[$0] }; f.device = "iPhone"
        return InstallingModel.lines(f)
    }

    static func installing() {
        let id = UUID()
        check("no row yet", lines(nil).stage == "Waiting" && lines(nil).action == .none)
        check("Wi-Fi", lines(.waitingWiFi).reason == "Waiting for Wi-Fi." && lines(.waitingWiFi).action == .none)
        check("internet", lines(.waitingInternet).reason == "Waiting for the internet.")
        check("storage", lines(.waitingStorage(shortBy: 5)).reason == "Waiting for storage space.")
        check("another machine, by name", lines(.waitingOther(id), other: [id: "Debian Desktop"]).reason == "Waiting for “Debian Desktop”.")
        check("another machine that is gone", lines(.waitingOther(id)).reason == "Waiting for “another machine”.")
        check("disk queue", lines(.waitingDisk).reason == "Waiting to prepare the disk.")
        let d = lines(.downloading(percent: 60))
        check("downloading: bytes, pause", d.stage == "Downloading Debian" && d.detail == "212 of 353 MB" && d.action == .pause && d.fraction == 0.4)
        check("checking the file has no pause", lines(.downloading(percent: 10), checking: true).stage == "Checking the file" && lines(.downloading(percent: 10), phase: .checking).action == .none)
        let h = lines(.onHold(done: 100_000_000, total: 353_000_000))
        check("on hold: resume", h.stage == "On hold" && h.detail == "100 of 353 MB" && h.action == .resume)
        check("open the app", lines(.openApp).reason == "Open Tuxedo to continue.")
        check("preparing", lines(.preparing(percent: 45)).stage == "Preparing the disk" && lines(.preparing(percent: 45)).detail == "Making the disk.")
        check("finishing", lines(.finishing).stage == "Finishing" && lines(.finishing).action == .none)
        check("ready", lines(.ready).ready && lines(.ready).fraction == 1)
        check("cancelling", lines(.cancelling).stopping)
        let kinds: [(InstallFailure.Kind, String, Bool)] = [(.serverStopped, "Resume", false), (.notFound, "Try Again", false), (.damaged, "Download Again", false),
                                                           (.prepareFailed, "Download Again", false), (.wrongSize, "Download Again", false),
                                                           (.lowStorage, "Resume", true), (.other, "Resume", false)]
        for (kind, label, free) in kinds {
            let l = lines(.failed(InstallFailure(kind, bytes: 1_400_000_000)))
            check("failure \(kind): button \(label)", l.action == .retry(label: label) && l.failure != nil && l.freeUpSpace == free)
        }
        check("server stopped names the megabytes", lines(.failed(InstallFailure(.serverStopped, bytes: 212_000_000))).failure == "The server stopped at 212 of 353 MB. Try again later.")
        check("low storage names the space", lines(.failed(InstallFailure(.lowStorage, bytes: 1_400_000_000))).failure == "Free 1.4 GB in Settings, General, iPhone Storage, then tap Resume.")
        let newer = lines(.failed(InstallFailure(.needsNewerApp)))
        check("a newer app is needed: no retry", newer.action == .none && newer.failure == "“Work” needs a newer Tuxedo. Update Tuxedo in the App Store.")
        var rate = TransferRate()
        rate.add(100_000_000, at: 0)
        rate.add(104_000_000, at: 2)
        check("too soon to measure", rate.secondsLeft(total: 200_000_000) == nil)
        rate.add(108_000_000, at: 4)
        check("2 MB/s leaves 46 s", rate.secondsLeft(total: 200_000_000) == 46)
        for t in 5...20 { rate.add(108_000_000, at: Double(t)) }
        check("a stall gives no figure", rate.secondsLeft(total: 200_000_000) == nil)
        rate.add(1_000_000, at: 21)
        check("a restart of the file starts over", rate.secondsLeft(total: 200_000_000) == nil)
        check("time texts", TransferRate.text(20) == "About 20 s left" && TransferRate.text(61) == "About 2 min left" && TransferRate.text(3700) == "About 1 h 1 min left")
    }

    // MARK: Sweep

    static func sweep() {
        let a = UUID(), b = UUID(), c = UUID()
        let items = [FirstBootRules.Item(machine: a), FirstBootRules.Item(machine: b), FirstBootRules.Item(machine: c)]
        check("the sweep deletes only the item with no machine", FirstBootRules.sweep(items, machines: [a, b]) == [c])
        check("a listed machine keeps its item however old it is: no age rule", FirstBootRules.sweep(items, machines: [a, b, c]).isEmpty)
        check("nothing to sweep", FirstBootRules.sweep([], machines: [a]).isEmpty)
        check("an empty machine list sweeps every item", Set(FirstBootRules.sweep(items, machines: [])) == [a, b, c])
        check("the item name is the lower case id", FirstBootRules.account(a) == a.uuidString.lowercased() && FirstBootRules.machine(account: FirstBootRules.account(a)) == a
              && FirstBootRules.machine(account: "nope") == nil)
    }
}

extension InstallImage {
    static func of(_ i: LinuxImage) -> InstallImage {
        InstallImage(id: i.id, name: i.name, version: i.version, kind: i.kind, diskURL: i.diskURL, diskBytes: i.diskBytes, diskSHA256: i.diskSHA256,
                     unpackedBytes: i.unpackedBytes, logicalBytes: i.logicalBytes, firmwareURL: i.firmwareURL, firmwareBytes: i.firmwareBytes,
                     firmwareSHA256: i.firmwareSHA256, kernel: i.kernel, minBuild: i.minBuild, touch: i.touch, guestUser: i.guestUser)
    }
}
