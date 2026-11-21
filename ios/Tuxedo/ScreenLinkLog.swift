// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The screen link's log lines go to tux.log under "link". Tests on the Mac print them when TUX_LINK_LOG is set.
enum LinkLog {
    static func log(_ message: @autoclosure () -> String) {
        #if canImport(UIKit)
        TuxLog.log("link", message())
        #else
        if ProcessInfo.processInfo.environment["TUX_LINK_LOG"] != nil {
            FileHandle.standardError.write(Data(("link " + message() + "\n").utf8))
        }
        #endif
    }
}
