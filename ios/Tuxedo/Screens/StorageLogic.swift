// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// One scan at a time. A request that comes while a scan runs is remembered, so the scan runs once more when it ends.
struct ReloadGate: Equatable {
    private(set) var running = false
    private(set) var pending = false

    /// True: start a scan now.
    mutating func request() -> Bool {
        if running { pending = true; return false }
        running = true
        return true
    }

    /// A scan ended. True: another was asked for meanwhile, so run again.
    mutating func finished() -> Bool {
        if pending { pending = false; return true }
        running = false
        return false
    }
}

/// Sizes as the screens write them: decimal units, one decimal at most, and a word for a figure that is not a size.
enum SizeText {
    /// nil: not known. 0: a real zero.
    static func string(_ bytes: Int64?) -> String {
        guard let bytes else { return "Unknown" }
        if bytes <= 0 { return "None" }
        if bytes < 1_000_000 { return "Under 1 MB" }
        if bytes < 1_000_000_000 { return number(Double(bytes) / 1e6) + " MB" }
        return number(Double(bytes) / 1e9) + " GB"
    }

    /// 0 for a read that gave nothing (memory figures in the simulator): unknown, not a size.
    static func reading(_ bytes: UInt64) -> String { bytes == 0 ? "Unknown" : string(Int64(clamping: bytes)) }

    private static func number(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? String(Int(r)) : String(format: "%.1f", r)
    }
}
