// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where an entry's firmware and disk sit in one folder.
enum LinuxDownload {
    struct Files { var disk: URL; var firmware: URL }

    static let folderName = "Linux images"
    static func folder(root: URL) -> URL { root.appendingPathComponent(folderName, isDirectory: true) }

    /// A file only gets its final name after its hash matched, so a final name means a good file.
    static func files(_ image: LinuxImage, in dir: URL) -> Files {
        Files(disk: dir.appendingPathComponent("\(image.id)-\(image.version).hvsparse.lzfse"),
              firmware: dir.appendingPathComponent("u-boot-\(image.firmwareSHA256.prefix(12)).bin"))
    }

    static func haveAll(_ image: LinuxImage, in dir: URL) -> Bool {
        let f = files(image, in: dir)
        return image.diskBytes > 0 && image.firmwareBytes > 0
            && size(f.disk) == image.diskBytes && size(f.firmware) == image.firmwareBytes
    }

    /// Bytes of this entry already on the device, whole files and parts.
    static func present(_ image: LinuxImage, in dir: URL) -> Int64 {
        let f = files(image, in: dir)
        func have(_ url: URL, _ whole: Int64) -> Int64 {
            let n = size(url)
            return n > 0 ? min(n, whole) : min(RangedDownload.size(of: url.appendingPathExtension("part")), whole)
        }
        return have(f.disk, image.diskBytes) + have(f.firmware, image.firmwareBytes)
    }

    /// Firmware stays while another entry uses it, or another disk download is in the folder (the catalogue may not be loaded).
    static func delete(_ image: LinuxImage, in dir: URL, others: [LinuxImage] = []) {
        let fm = FileManager.default
        let f = files(image, in: dir)
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let sharedKnown = others.contains { $0.key != image.key && files($0, in: dir).firmware == f.firmware }
        let otherDisk = names.contains { $0.contains(".hvsparse.lzfse") && !$0.hasPrefix(f.disk.lastPathComponent) }
        for u in sharedKnown || otherDisk ? [f.disk] : [f.disk, f.firmware] {
            try? fm.removeItem(at: u)
            for name in names where name.hasPrefix(u.lastPathComponent + ".part") { try? fm.removeItem(at: dir.appendingPathComponent(name)) } // part, validator, parked
        }
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
}
