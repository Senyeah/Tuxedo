// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where a catalogue entry's firmware and disk sit in one folder (LinuxTransfer fetches them and checks each against the catalogue's SHA-256).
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

    /// `others` are the other entries: firmware another one still uses stays.
    static func delete(_ image: LinuxImage, in dir: URL, others: [LinuxImage] = []) {
        let f = files(image, in: dir)
        let shared = others.contains { $0.id != image.id && files($0, in: dir).firmware == f.firmware }
        for u in shared ? [f.disk] : [f.disk, f.firmware] {
            try? FileManager.default.removeItem(at: u)
            try? FileManager.default.removeItem(at: u.appendingPathExtension("part"))
        }
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
}
