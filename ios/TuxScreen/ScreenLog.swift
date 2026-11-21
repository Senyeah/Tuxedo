// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import os

/// The iPad's own log: Documents/screen.log, new at each launch (the run before is screen-prev.log). The Files app can copy it.
enum ScreenLog {
    private static let osLog = Logger(subsystem: "nz.jackgreenhill.tuxedo.screen", category: "screen")
    /// The file is written on this queue, so no caller waits for the disk (the stats come from the main thread).
    private static let queue = DispatchQueue(label: "tuxedo.screen.log", qos: .utility)
    private static let startTime = Date()
    private static let fd: Int32 = openFile()

    private static func openFile() -> Int32 {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("screen.log")
        let prev = dir.appendingPathComponent("screen-prev.log")
        try? FileManager.default.removeItem(at: prev)
        try? FileManager.default.moveItem(at: url, to: prev)
        return open(url.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
    }

    /// Call at launch. The first `log` opens the file as well.
    static func start() {
        log("boot", "Tuxedo Screen started pid=\(getpid()) log=Documents/screen.log")
    }

    static func log(_ category: String, _ message: @autoclosure () -> String) {
        let text = String(format: "[%9.2fms][%@] %@", Date().timeIntervalSince(startTime) * 1000, category, message())
        osLog.log("\(text, privacy: .public)")
        queue.async {
            guard fd >= 0, let data = (text + "\n").data(using: .utf8) else { return }
            data.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
        }
    }
}
