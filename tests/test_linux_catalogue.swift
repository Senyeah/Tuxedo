// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

@main
struct LinuxCatalogueTests {
    // The shape tools/linux/package-image.sh writes (G7), with one entry that needs a newer Tuxedo.
    static let sample = """
    {"images":[
     {"id":"debian-console","name":"Debian 13 (console)","version":"20261112","kind":"console",
      "diskURL":"debian-console-20261112.hvsparse.lzfse","diskBytes":192528501,
      "diskSHA256":"64d4689dc5bb6891713553686c2786d7a056ec926e10585089a0c31878c64693",
      "unpackedBytes":473957360,"logicalBytes":3221225472,
      "firmwareURL":"u-boot-860450f43d3b.bin","firmwareBytes":1507200,
      "firmwareSHA256":"860450f43d3b32ba5f24554b8cf128ad6ad23a3eab84c3b28e5feab52e00889e",
      "kernel":"6.12.107+deb13-arm64-16k","minBuild":102},
     {"id":"future","name":"Future","version":"1","kind":"console","diskURL":"https://cdn.example.com/f.lzfse","diskBytes":10,
      "diskSHA256":"00","unpackedBytes":20,"logicalBytes":30,"firmwareURL":"https://cdn.example.com/u.bin","firmwareBytes":5,
      "firmwareSHA256":"00","minBuild":9999,"touch":true,"guestUser":"tux"}]}
    """

    static func fails(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return error.localizedDescription }
    }

    static func main() async throws {
        let base = URL(string: "http://192.168.1.5:8000/linux-images.json")!
        let images = try LinuxCatalogue.decode(Data(sample.utf8), base: base)
        precondition(images.count == 2)
        let a = images[0]
        precondition(a.id == "debian-console" && a.version == "20261112" && a.diskBytes == 192528501 && a.minBuild == 102)
        precondition(a.diskURL.absoluteString == "http://192.168.1.5:8000/debian-console-20261112.hvsparse.lzfse")
        precondition(a.firmwareURL.absoluteString == "http://192.168.1.5:8000/u-boot-860450f43d3b.bin")
        precondition(images[1].diskURL.absoluteString == "https://cdn.example.com/f.lzfse") // absolute URLs stay
        precondition(a.touch == nil && images[1].touch == true) // TS7: "touch": true starts a new machine in touch mode
        precondition(a.guestUser == nil && images[1].guestUser == "tux") // an entry with no user is an image from before Tuxedo
        precondition(fails { _ = try LinuxCatalogue.decode(Data("{\"nope\":1}".utf8), base: base) } != nil)
        precondition(fails { _ = try LinuxCatalogue.decode(Data("{\"images\":[{\"id\":\"x\"}]}".utf8), base: base) } != nil)

        // id and version go into file names; sizes must not overflow or break the disk stepper.
        func entry(id: String = "x", version: String = "1", disk: String = "10", logical: String = "30") -> Data {
            Data("""
            {"images":[{"id":"\(id)","name":"N","version":"\(version)","kind":"console","diskURL":"d","diskBytes":\(disk),
             "diskSHA256":"00","unpackedBytes":20,"logicalBytes":\(logical),"firmwareURL":"f","firmwareBytes":5,"firmwareSHA256":"00"}]}
            """.utf8)
        }
        precondition(fails { _ = try LinuxCatalogue.decode(entry(), base: base) } == nil)
        for bad in ["../x", "a/b", "a\\\\b", "..", "a..b", ".hidden", "", "x y"] {
            precondition(fails { _ = try LinuxCatalogue.decode(entry(id: bad), base: base) } != nil, "id \(bad)")
            precondition(fails { _ = try LinuxCatalogue.decode(entry(version: bad), base: base) } != nil, "version \(bad)")
        }
        precondition(fails { _ = try LinuxCatalogue.decode(entry(disk: "9223372036854775807"), base: base) } != nil)
        precondition(fails { _ = try LinuxCatalogue.decode(entry(disk: "-1"), base: base) } != nil)
        precondition(fails { _ = try LinuxCatalogue.decode(entry(logical: "\(Int64(513) << 30)"), base: base) } != nil)
        precondition(fails { _ = try LinuxCatalogue.decode(entry(logical: "\(Int64(512) << 30)"), base: base) } == nil)

        // Space: what is left to download, plus the decoded file, plus 1 GB.
        let gb: Int64 = 1 << 30
        precondition(a.spaceNeeded() == 192528501 + 1507200 + 473957360 + gb)
        precondition(a.spaceNeeded(alreadyDownloaded: 100_000_000) == 192528501 + 1507200 - 100_000_000 + 473957360 + gb)
        precondition(a.spaceNeeded(alreadyDownloaded: 1 << 40) == 473957360 + gb)
        precondition(fails { try LinuxCatalogue.checkSpace(a, free: gb) }?.contains("free") == true)
        precondition(fails { try LinuxCatalogue.checkSpace(a, free: a.spaceNeeded()) } == nil)
        precondition(fails { try LinuxCatalogue.checkSpace(a, free: 0) } == nil) // unknown free space does not block

        // minBuild: an entry above the app's build is refused with a message that names both builds.
        precondition(fails { try LinuxCatalogue.checkBuild(a, appBuild: 102) } == nil)
        let tooNew = fails { try LinuxCatalogue.checkBuild(a, appBuild: 101) }
        precondition(tooNew?.contains("needs Tuxedo build 102 or later. This is build 101.") == true)
        precondition(fails { try LinuxCatalogue.checkBuild(images[1], appBuild: 102) } != nil)

        // guestUser: an entry without one is a Henge image and is refused; the message names Henge and the protocol.
        let refused = fails { try LinuxCatalogue.checkGuest(a) }
        precondition(refused?.contains("Henge image") == true && refused?.contains("protocol") == true)
        precondition(fails { try LinuxCatalogue.checkGuest(images[1]) } == nil)
        var blank = images[1]
        blank.guestUser = ""
        precondition(fails { try LinuxCatalogue.checkGuest(blank) } != nil)
        // Both gates on a Henge catalogue entry (minBuild 101, no guestUser) with this build: the build passes, the guest does not.
        precondition(fails { try LinuxCatalogue.checkBuild(a, appBuild: 103) } == nil && fails { try LinuxCatalogue.checkGuest(a) } != nil)

        // Hashes: right one passes, wrong one deletes the file and says it was damaged.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("linux-catalogue-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("blob")
        try Data("tux".utf8).write(to: file)
        let hello = try FileHash.sha256(of: file)
        precondition(hello == "ec2dc675422c8eeb1eef26e7c67c3d74713e947bda7378896d8e3cf4dc5f0161")
        precondition(fails { try FileHash.verify(file, expected: hello.uppercased(), what: "disk") } == nil && fm.fileExists(atPath: file.path))
        let bad = fails { try FileHash.verify(file, expected: String(repeating: "0", count: 64), what: "disk") }
        precondition(bad?.contains("SHA-256") == true && !fm.fileExists(atPath: file.path))

        // Cancel: asked before each 4 MB piece; the file stays (it is not known to be bad).
        let cancelBlob = tmp.appendingPathComponent("cancel-blob")
        try Data(repeating: 0x62, count: 9 << 20).write(to: cancelBlob)
        var pieces = 0
        var cancelled = false
        do { _ = try FileHash.sha256(of: cancelBlob, progress: { _ in pieces += 1 }, cancelled: { pieces >= 1 }) } catch is CancellationError { cancelled = true }
        precondition(cancelled && pieces == 1, "the hash stops after the first piece")
        cancelled = false
        do { try FileHash.verify(cancelBlob, expected: String(repeating: "0", count: 64), what: "disk", cancelled: { true }) } catch is CancellationError { cancelled = true }
        precondition(cancelled && fm.fileExists(atPath: cancelBlob.path), "a cancelled check keeps the file")
        let uncancelled = try FileHash.sha256(of: cancelBlob, cancelled: { false })
        precondition(uncancelled.count == 64)

        // A file bigger than the 4 MB read size hashes in several pieces.
        let big = tmp.appendingPathComponent("big")
        try Data(repeating: 0x61, count: (9 << 20) + 17).write(to: big)
        var last: Int64 = 0
        let bigHash = try FileHash.sha256(of: big) { last = $0 }
        precondition(bigHash.count == 64 && last == Int64((9 << 20) + 17))

        // Download bookkeeping: names, present bytes, whole-file check.
        let dir = LinuxDownload.folder(root: tmp)
        precondition(dir.lastPathComponent == "Linux images")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = LinuxDownload.files(a, in: dir)
        precondition(f.disk.lastPathComponent == "debian-console-20261112.hvsparse.lzfse" && f.firmware.lastPathComponent == "u-boot-860450f43d3b.bin")
        precondition(!LinuxDownload.haveAll(a, in: dir) && LinuxDownload.present(a, in: dir) == 0)
        try Data(count: 1000).write(to: f.disk.appendingPathExtension("part"))
        precondition(LinuxDownload.present(a, in: dir) == 1000)
        LinuxDownload.delete(a, in: dir)
        precondition(LinuxDownload.present(a, in: dir) == 0)

        // Shared firmware stays when another entry uses it; zero sizes never count as present.
        var b = a
        b.id = "other"
        try Data(count: 5).write(to: f.firmware)
        LinuxDownload.delete(a, in: dir, others: [a, b])
        precondition(fm.fileExists(atPath: f.firmware.path))
        LinuxDownload.delete(a, in: dir)
        precondition(!fm.fileExists(atPath: f.firmware.path))

        // With no catalogue loaded (others is empty) another disk download in the folder still keeps the shared firmware.
        let aDisk = LinuxDownload.files(a, in: dir), bDisk = LinuxDownload.files(b, in: dir)
        try Data(count: 5).write(to: aDisk.firmware)
        try Data(count: 7).write(to: bDisk.disk.appendingPathExtension("part"))
        try Data(count: 9).write(to: aDisk.disk.appendingPathExtension("part.validator"))
        try Data(count: 9).write(to: aDisk.disk.appendingPathExtension("part.next.0"))
        LinuxDownload.delete(a, in: dir)
        precondition(fm.fileExists(atPath: aDisk.firmware.path), "firmware stays while another disk download is there")
        precondition(!fm.fileExists(atPath: aDisk.disk.appendingPathExtension("part.validator").path)
                     && !fm.fileExists(atPath: aDisk.disk.appendingPathExtension("part.next.0").path), "the validator and a parked part go with the download")
        precondition(fm.fileExists(atPath: bDisk.disk.appendingPathExtension("part").path), "the other download is untouched")
        LinuxDownload.delete(b, in: dir)
        precondition(!fm.fileExists(atPath: aDisk.firmware.path), "the last one takes the firmware")

        // The fetch itself (ranges, resume, stop) is tests/test_linux_transfer.swift.
        print("test_linux_catalogue: ok")
    }
}
