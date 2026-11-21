// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The screen link's log lines go to tux.log under "link". Tests on the Mac print them when TUX_LINK_LOG is set.
enum LinkLog {
    #if canImport(UIKit)
    private static let queue = DispatchQueue(label: "tuxedo.link.log", qos: .utility)
    #endif

    /// async: the line is written on a utility queue, for lines made on a hot thread. Others keep the order of TuxLog's own writes.
    static func log(_ message: @autoclosure () -> String, async: Bool = false) {
        #if canImport(UIKit)
        if async {
            let text = message()
            queue.async { TuxLog.log("link", text) }
        } else {
            TuxLog.log("link", message())
        }
        #else
        if ProcessInfo.processInfo.environment["TUX_LINK_LOG"] != nil {
            FileHandle.standardError.write(Data(("link " + message() + "\n").utf8))
        }
        #endif
    }
}
