// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// machine.json format 2 (2-control-centre 3.23) and the machine record's new optional fields: an old file loads, a file
// from a newer format is refused, a wrong-typed value reads as missing, and Keep Files, Export and recover share one file.
@main
struct MachineFileTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    // The present real record: the keys a phone writes today.
    static let realRecord = """
    [{"id":"6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F","name":"Work Debian","ramMB":6144,"diskBytes":17179869184,
      "added":785000000.25,"lastUsed":785123456.5,"osName":"Debian 13","cpus":4,"guestUser":"tux",
      "lastExternalScreen":{"width":2560,"height":1440},"accel":true,"video":true,"encode":false,"touchInput":true,
      "additionsReport":{"n":7,"agent":"1.11.0","protocol":1,"caps":{"legacy":false,"account":{"name":"tux","uid":1000,"exists":true,"password_set":true,"configured":true,"sudo":true,"autologin":"user"},
        "desktop":"plasma","desktops":["plasma"],"hostname":"debian","image":"desktop","kernel":"6.12"}},
      "folders":[{"id":"AAAAAAAA-0000-4000-8000-000000000001","name":"Projects","bookmark":"AQID","mode":"copyOnWrite","displayPath":"iCloud Drive › Projects"}],
      "forwards":[{"id":"BBBBBBBB-0000-4000-8000-000000000002","name":"SSH","phonePort":2222,"guestPort":22,"enabled":true}]}]
    """

    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("machine-file-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        try roundTrips()
        try files()
        try recovery(tmp)
        try newFields()
        if failures > 0 { exit(1) }
        print("machine file: ok")
    }

    static func roundTrips() throws {
        let read = MachineList.read(Data(realRecord.utf8))!
        check("the real record loads", read.machines.count == 1 && read.unreadable.isEmpty)
        let m = read.machines[0]
        check("its fields", m.name == "Work Debian" && m.ramMB == 6144 && m.cpus == 4 && m.guestUser == "tux" && m.accel == true
              && m.touchInput == true && m.lastExternalScreen == PixelSize(width: 2560, height: 1440) && m.osName == "Debian 13")
        check("it has none of the new fields", m.onClose == nil && m.requireFaceID == nil && m.issue == nil)
        let again = MachineList.read(try JSONEncoder().encode(read.machines))!
        check("it round trips", again.machines == read.machines)
        let text = String(decoding: try JSONEncoder().encode(read.machines), as: UTF8.self)
        check("a record with no new field writes none", !text.contains("onClose") && !text.contains("requireFaceID") && !text.contains("issue"))

        var set = m
        set.onClose = .keepRunning
        set.requireFaceID = .everyReturn
        set.issue = MachineIssue(.folderUnreadable, date: Date(timeIntervalSinceReferenceDate: 700_000_000), detail: "lines")
        let back = MachineList.read(try JSONEncoder().encode([set]))!.machines
        check("the new fields round trip", back == [set] && back[0].issue?.fix == .fixFolders)
    }

    static func files() throws {
        // format 1: the file a present build wrote
        guard case .success(let one) = MachineFile.read(Data(#"{"name":"D","ramMB":1024}"#.utf8)) else { return check("format 1 loads", false) }
        check("format 1 has no format and no new field", one.format == nil && one.name == "D" && one.ramMB == 1024 && one.forwards == nil && one.folders == nil)
        guard case .success(let tux) = MachineFile.read(Data(#"{"name":"T","ramMB":2048,"guestUser":"tux","kind":"linux","ecid":7}"#.utf8)) else { return check("old keys", false) }
        check("other keys are ignored", tux.guestUser == "tux")

        // a newer format is refused with its number
        check("format 3 is refused", MachineFile.read(Data(#"{"format":3,"name":"X"}"#.utf8)) == .failure(.newerFormat(3)))
        check("format 99 is refused", MachineFile.read(Data(#"{"format":99}"#.utf8)) == .failure(.newerFormat(99)))
        check("format 2 loads", (try? MachineFile.read(Data(#"{"format":2,"name":"X"}"#.utf8)).get())?.format == 2)
        check("a wrong-typed format is not a newer one", (try? MachineFile.read(Data(#"{"format":"9","name":"X"}"#.utf8)).get())?.name == "X")
        for bad in ["", "not json", "[]", "7", "null"] {
            check("unreadable: \(bad)", MachineFile.read(Data(bad.utf8)) == .failure(.unreadable))
        }

        // a wrong type counts as missing, for one field and not for the file
        guard case .success(let odd) = MachineFile.read(Data(#"{"name":"A","ramMB":"lots","cpus":2.5,"accel":"yes","folders":"none","forwards":[{"phonePort":1},{"phonePort":8080,"guestPort":80,"enabled":true}]}"#.utf8))
        else { return check("lenient", false) }
        check("wrong types read as missing", odd.name == "A" && odd.ramMB == nil && odd.accel == nil && odd.folders == nil)
        check("a bad forward is left out, a good one stays", odd.forwards?.count == 1 && odd.forwards?[0].phonePort == 8080)

        // a name from a file never becomes a path part: ".." and "" fall back, a slash is swapped
        for (json, expected) in [(#"{"name":".."}"#, "Fallback"), (#"{"name":""}"#, "Fallback"), (#"{"name":"a/b"}"#, "a-b"), (#"{"name":"Fine"}"#, "Fine")] {
            guard case .success(let f) = MachineFile.read(Data(json.utf8)) else { return check("read \(json)", false) }
            check("name in \(json)", f.machine(diskBytes: 0, fallbackName: "Fallback", fallbackRAMMB: 1).name == expected)
        }

        // what an export of the real record carries (3.23)
        let m = MachineList.read(Data(realRecord.utf8))!.machines[0]
        var machine = m
        machine.onClose = .shutDown
        machine.textScale = 2.5
        machine.fullScreen = true
        machine.requireFaceID = .eachLaunch
        machine.sharesVault = true
        machine.unlocks1Password = true
        machine.screenWidth = 1920
        machine.screenHeight = 1080
        machine.screenFollowsExternal = false
        machine.wholeScreen = true
        let info = MachineFolder.exportInfo(machine)
        check("format 2", info["format"] as? Int == 2)
        for kept in ["name", "ramMB", "guestUser", "osName", "cpus", "screenWidth", "screenHeight", "screenFollowsExternal", "lastExternalScreen",
                     "wholeScreen", "accel", "video", "encode", "touchInput", "onClose", "requireFaceID", "sharesVault", "unlocks1Password", "textScale", "fullScreen", "forwards", "folders"] {
            check("exports \(kept)", info[kept] != nil)
        }
        for left in ["id", "added", "lastUsed", "diskBytes", "additionsReport", "additionsPromptDismissed", "issue", "install", "bookmark"] {
            check("does not export \(left)", info[left] == nil)
        }
        let data = try JSONSerialization.data(withJSONObject: info)
        check("no bookmark bytes in the file", !String(decoding: data, as: UTF8.self).contains("AQID") && !String(decoding: data, as: UTF8.self).contains("bookmark"))
        guard case .success(let file) = MachineFile.read(data) else { return check("export reads back", false) }
        let returned = file.machine(diskBytes: 123, fallbackName: "x", fallbackRAMMB: 1)
        check("it comes back with its settings", returned.name == "Work Debian" && returned.ramMB == 6144 && returned.cpus == 4 && returned.touchInput == true
              && returned.accel == true && returned.video == true && returned.encode == false && returned.osName == "Debian 13" && returned.guestUser == "tux"
              && returned.textScale == 2.5 && returned.fullScreen == true && returned.onClose == .shutDown && returned.requireFaceID == .eachLaunch && returned.wholeScreen == true
              && returned.screenWidth == 1920 && returned.lastExternalScreen == m.lastExternalScreen && returned.diskBytes == 123)
        // the vault: a machine from a folder waits for the person, whatever its file says
        check("the switch comes back with a file of our own (a recovery, a copy)", returned.sharesVault == true && returned.unlocks1Password == true)
        check("an added machine does not see the vault", file.added(diskBytes: 1, fallbackName: "x", fallbackRAMMB: 1).sharesVault == false)
        check("nor approves 1Password", file.added(diskBytes: 1, fallbackName: "x", fallbackRAMMB: 1).unlocks1Password == false)
        check("nor one with an old file", MachineFile().added(diskBytes: 1, fallbackName: "x", fallbackRAMMB: 1).sharesVault == false)
        check("its other settings are the same", file.added(diskBytes: 123, fallbackName: "x", fallbackRAMMB: 1).requireFaceID == .eachLaunch)
        check("new id, no dates, no report", returned.id != m.id && returned.lastUsed == nil && returned.additionsReport == nil && returned.issue == nil)
        check("forwards come back with new ids", returned.forwards?.count == 1 && returned.forwards?[0].phonePort == 2222 && returned.forwards?[0].guestPort == 22
              && returned.forwards?[0].name == "SSH" && returned.forwards?[0].id != m.forwards?[0].id)
        let folder = returned.folders?.first
        check("a folder comes back marked to choose again", returned.folders?.count == 1 && folder?.name == "Projects" && folder?.mode == .copyOnWrite
              && folder?.displayPath == "iCloud Drive › Projects" && folder?.lost == true && folder?.bookmark.isEmpty == true)

        // a machine with nothing set exports only what it has
        let plain = MachineFolder.exportInfo(VirtualMachine(name: "P", ramMB: 1024, diskBytes: 0))
        check("a plain machine exports a few keys", Set(plain.keys) == ["format", "name", "ramMB"])
    }

    static func recovery(_ tmp: URL) throws {
        let fm = FileManager.default
        func folder(_ name: String, json: String, os: String = "Debian 13\n") throws -> URL {
            let dir = tmp.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try json.write(to: dir.appendingPathComponent("machine.json"), atomically: true, encoding: .utf8)
            try os.write(to: dir.appendingPathComponent("installed"), atomically: true, encoding: .utf8)
            try "disk".write(to: dir.appendingPathComponent("disk.img"), atomically: true, encoding: .utf8)
            try "fw".write(to: dir.appendingPathComponent("u-boot.bin"), atomically: true, encoding: .utf8)
            return dir
        }
        let id = UUID()
        let v2 = try folder("v2", json: #"{"format":2,"name":"Kept","ramMB":3072,"cpus":2,"touchInput":true,"onClose":"keepRunning","osName":"From file","forwards":[{"phonePort":2222,"guestPort":22,"enabled":false}]}"#)
        let rec = MachineList.recover(id: id, folder: v2, defaultRAMMB: 1024)!
        check("recover reads the new fields", rec.name == "Kept" && rec.ramMB == 3072 && rec.cpus == 2 && rec.touchInput == true && rec.onClose == .keepRunning
              && rec.forwards?.first?.enabled == false && rec.diskBytes == 4 && rec.id == id)
        check("the marker's name wins over the file's", rec.osName == "Debian 13")
        let blank = try folder("blank", json: #"{"format":2,"name":"B","osName":"From file"}"#, os: "")
        check("an empty marker leaves the file's osName", MachineList.recover(id: id, folder: blank, defaultRAMMB: 1024)?.osName == "From file")
        let old = try folder("old", json: #"{"name":"Old","ramMB":2048}"#)
        let oldRec = MachineList.recover(id: id, folder: old, defaultRAMMB: 1024)!
        check("an old file recovers as before", oldRec.name == "Old" && oldRec.ramMB == 2048 && oldRec.cpus == nil && oldRec.onClose == nil)
        let newer = try folder("newer", json: #"{"format":5,"name":"Future"}"#)
        check("a newer file does not recover", MachineList.recover(id: id, folder: newer, defaultRAMMB: 1024) == nil)
        switch MachineList.leftover(id: id, folder: newer, defaultRAMMB: 1024) {
        case .keep: break
        default: check("a newer folder is kept, never removed", false)
        }
        check("MachineFolder.info is nil for a newer file", MachineFolder.info(newer) == nil && MachineFolder.read(newer) == .failure(.newerFormat(5)))

        // writeIdentity: machine.json and the marker, and an existing marker stays
        let dir = tmp.appendingPathComponent("identity")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var m = VirtualMachine(name: "Id", ramMB: 2048, diskBytes: 0)
        m.osName = "Debian 13"
        try MachineFolder.writeIdentity(of: m, in: dir)
        check("identity: both files", MachineFolder.info(dir)?.name == "Id" && (try? String(contentsOf: dir.appendingPathComponent("installed"), encoding: .utf8)) == "Debian 13")
        m.name = "Renamed"
        m.osName = "Other"
        try MachineFolder.writeIdentity(of: m, in: dir)
        check("identity: machine.json follows, the marker stays", MachineFolder.info(dir)?.name == "Renamed" && (try? String(contentsOf: dir.appendingPathComponent("installed"), encoding: .utf8)) == "Debian 13")
    }

    static func newFields() throws {
        // an unknown value from a newer Tuxedo reads as the default and does not drop the record
        let json = """
        [{"id":"6E2B1C1D-3F4A-4B5C-8D9E-0A1B2C3D4E5F","name":"M","ramMB":2048,"diskBytes":1,"added":1.5,"onClose":"hibernate","requireFaceID":"never",
          "issue":{"reason":"somethingNew","date":5,"dismissed":false}}]
        """
        let read = MachineList.read(Data(json.utf8))!
        check("unknown enum values keep the record", read.machines.count == 1 && read.unreadable.isEmpty)
        let m = read.machines[0]
        check("they read as the safe values (keep running, and the stricter Face ID)", m.onClose == .keepRunning && m.requireFaceID == .everyReturn && m.issue?.reason == .other)

        // an issue: a fix for each reason, and what can be dismissed
        let fixes: [MachineIssue.Reason: MachineIssue.Fix?] = [.noInternet: .tryAgain, .stoppedAtStart: .details, .folderUnreadable: .fixFolders,
            .lowStorage: .freeUpSpace, .needsNewerTuxedo: nil, .restartForSetup: .restartNow, .restartForAdditions: .restartNow,
            .setupStopped: .start, .setupNeedsAttention: .show, .setupNeedsPassword: .changeAccountDetails, .stoppedByItself: .start, .other: nil]
        for reason in MachineIssue.Reason.allCases {
            check("fix for \(reason)", MachineIssue(reason).fix == fixes[reason]!)
        }
        check("only a newer-Tuxedo issue cannot be dismissed", MachineIssue.Reason.allCases.allSatisfy { MachineIssue($0).dismissable == ($0 != .needsNewerTuxedo) })
        var issue = MachineIssue(.stoppedAtStart)
        check("a fresh issue shows", issue.showing)
        issue.dismissed = true
        check("a dismissed issue does not", !issue.showing)
    }
}
