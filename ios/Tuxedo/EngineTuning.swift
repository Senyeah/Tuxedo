// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Engine settings, without a rebuild. Defaults below, then the Performance settings,
/// then Documents/tux-env.txt (KEY=VALUE per line, # comments; {Documents} in a value is that folder) overrides them all.
/// Applied at launch and again before each machine starts, so changes need no relaunch.
enum EngineTuning {
    static let superblocksKey = "tux.perf.superblocks"
    static let wfiSpinKey = "tux.perf.wfiSpin"
    static let fastFlushKey = "tux.perf.fastFlush"
    static let vulkanKey = "tux.gfx.vulkan"

    static let defaults: [String: String] = [
        "HV_WFI_SPIN": "0",    // microseconds an idle CPU watches for work before sleeping
        "HV_FLUSH": "2",       // disk flush: F_BARRIERFSYNC, ordered but without a full fsync
        "HV_MEM_REPORT": "1",  // the guest says how much memory it has free, for the figure beside the camera
        "HV_STATS": "10",      // seconds between engine stats lines in the log; 0 = off
    ]

    static func apply() {
        var env = defaults
        let d = UserDefaults.standard
        if d.bool(forKey: superblocksKey) { env["HV_SUPERBLOCKS"] = "1" } else { unsetenv("HV_SUPERBLOCKS") }
        if d.bool(forKey: wfiSpinKey) { env["HV_WFI_SPIN"] = "50" }
        if d.object(forKey: fastFlushKey) as? Bool == false { env["HV_FLUSH"] = "0" }
        #if TUX_VULKAN
        for k in ["HV_GPU_VENUS", "VKR_VULKAN_LIBRARY"] { unsetenv(k) }
        if d.bool(forKey: vulkanKey), let driver = vulkanDriver {
            env["HV_GPU_VENUS"] = "1"
            env["VKR_VULKAN_LIBRARY"] = driver
        }
        #endif
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("tux-env.txt")
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
                // {Documents} stands for this folder: its absolute path changes when Tuxedo is reinstalled.
                env[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] = String(line[line.index(after: eq)...])
                    .trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "{Documents}", with: docs.path)
            }
        }
        for (k, v) in env.sorted(by: { $0.key < $1.key }) {
            setenv(k, v, 1)
            TuxLog.log("tuning", "\(k)=\(v)")
        }
    }

    /// The host's Vulkan driver inside the app, or nil: KosmicKrisp needs Metal 4.
    static var vulkanDriver: String? {
        guard #available(iOS 26, *), let dir = Bundle.main.privateFrameworksPath else { return nil }
        let path = "\(dir)/KosmicKrisp.framework/KosmicKrisp"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
}
