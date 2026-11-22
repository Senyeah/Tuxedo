// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The settings key list against the sources, and the two resets against a throwaway UserDefaults.
@main
struct SettingsResetTests {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
        checks += 1
        if !ok() { failures += 1; fputs("FAIL line \(line): \(what)\n", stderr) }
    }

    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// Swift source of the Tuxedo target: no comments (a // outside a string ends the line), no SettingsReset.swift itself.
    static func sources() -> [(file: String, text: String)] {
        var out: [(String, String)] = []
        for dir in ["Tuxedo", "Link", "Pad", "Shared"] {
            let base = root.appendingPathComponent("ios/\(dir)")
            guard let e = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in e where url.pathExtension == "swift" && url.lastPathComponent != "SettingsReset.swift" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                out.append((url.path.replacingOccurrences(of: root.path + "/", with: ""), text.split(separator: "\n", omittingEmptySubsequences: false).map { stripComment(String($0)) }.joined(separator: "\n")))
            }
        }
        return out
    }

    static func stripComment(_ line: String) -> String {
        var inString = false, escaped = false, prevSlash = false
        var out = ""
        for ch in line {
            if inString {
                out.append(ch)
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            if ch == "/" {
                if prevSlash { out.removeLast(); return out }
                prevSlash = true
            } else { prevSlash = false }
            if ch == "\"" { inString = true }
            out.append(ch)
        }
        return out
    }

    static func matches(_ pattern: String, in text: String, group: Int) -> [String] {
        let re = try! NSRegularExpression(pattern: pattern)
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            Range(m.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    /// Everything in the sources that could be a defaults key.
    static func candidates(_ text: String) -> Set<String> {
        var found = Set<String>()
        // a literal that looks like one of ours
        found.formUnion(matches("\"((?:tux|link|screen)\\.[A-Za-z0-9_.\\-]+)\"", in: text, group: 1))
        // a literal given as a key
        found.formUnion(matches("(?<![:\\w])forKey: *\"([^\"]+)\"", in: text, group: 1))
        found.formUnion(matches("AppStorage\\(\"([^\"]+)\"", in: text, group: 1))
        found.formUnion(matches("ghostKey: *\"([^\"]+)\"", in: text, group: 1))
        // a constant named ...Key
        found.formUnion(matches("static +(?:let|var) +(?:\\w*Key|key)\\b *(?::[^=\\n]+)?= *\"([^\"]+)\"", in: text, group: 1))
        return found
    }

    static func main() {
        let listed = Set(SettingsReset.keys.map(\.key))
        let allowedNames = listed.union(SettingsReset.notKeys.keys)
        check(listed.count == SettingsReset.keys.count, "no key is listed twice")
        check(listed.isDisjoint(with: SettingsReset.notKeys.keys), "a name is a key or not a key, not both")

        // The scan: every candidate in the code is listed or named as not a key; every entry is still in the code.
        let files = sources()
        check(files.count > 50, "the scan reads the sources (\(files.count) files)")
        var inCode = Set<String>(), where_: [String: String] = [:]
        for f in files { for c in candidates(f.text) { inCode.insert(c); where_[c] = where_[c] ?? f.file } }
        for c in inCode.sorted() where !allowedNames.contains(c) {
            check(false, "key in the code but not in SettingsReset: \"\(c)\" (\(where_[c] ?? "?"))")
        }
        for k in listed.sorted() { check(inCode.contains(k), "listed key not in the code any more: \"\(k)\"") }
        for k in SettingsReset.notKeys.keys.sorted() { check(inCode.contains(k), "not-a-key entry not in the code any more: \"\(k)\"") }

        // The scan itself can see: it finds a key given three ways, and ignores one in a comment.
        let sample = """
        @AppStorage("a.b") var x = 1
        d.set(1, forKey: "c.d")
        static let thingKey = "e.f"
        // forKey: "g.h"
        let y = "tux.z" // "tux.q"
        """.split(separator: "\n").map { stripComment(String($0)) }.joined(separator: "\n")
        check(candidates(sample) == ["a.b", "c.d", "e.f", "tux.z"], "scanner finds \(candidates(sample).sorted())")

        // Reset sets: the design's lists, spelled out.
        check(Set(SettingsReset.warningKeys) == ["tux.controls.hintsShown", "tux.trackpad.ghostShown"], "Reset Warnings clears the two hint counters")
        let design: Set<String> = ["appearance", "tux.matchScreenColors", "tux.display.brightness",
                                   "tux.trackpad.haptics", "tux.trackpad.motionFeel", "tux.trackpad.inputMode", "tux.trackpad.volumeMode", "tux.trackpad.swapButtons",
                                   "tux.mouse.speed", "tux.mouse.reverse", "tux.mouse.scrollSpeed", "tux.mouse.swapRightAndMiddle", "tux.mouse.swapScrollAxes", "tux.mouse.phoneLockOff",
                                   "tux.linux.keyboardFollows", "tux.linux.pasteKeys"]
        check(Set(SettingsReset.settingKeys) == design, "Reset Settings clears exactly the design's list")
        check(SettingsReset.keys.filter { $0.key.hasPrefix("tux.mouse.") }.allSatisfy { $0.reset == .settings }, "every tux.mouse key is in Reset Settings")
        check(Set(SettingsReset.warningKeys).isDisjoint(with: SettingsReset.settingKeys), "the two sets do not overlap")

        // Never reset: permission state, Advanced, machine defaults, downloads, hidden keys.
        let kept: Set<SettingsGroup> = [.speed, .allowingLinux, .permissionState, .machineDefaults, .downloads, .hidden]
        for k in SettingsReset.keys where kept.contains(k.group) { check(k.reset == .neither, "\(k.key) is never reset") }
        for k in ["tux.jit.checked", "tux.jitPairingSource", "tux.jitMethod", "tux.jit.autoEnable", "tux.keepDebuggerAttached", "tux.jit.trollStoreAuto",
                  "tux.cpus", "tux.perf.codeCacheMB", "tux.install.wifiOnly", "tux.linux.catalogueURL", "link.transport", "link.aware.stopListener"] {
            check(!SettingsReset.settingKeys.contains(k) && !SettingsReset.warningKeys.contains(k), "\(k) survives both resets")
        }
        check(SettingsReset.keys.filter { $0.reset != .neither }.allSatisfy { [.look, .runningMachine, .mouse, .trackpad, .keyboard, .hints].contains($0.group) }, "only Look, Mouse, Trackpad, Keyboard and hints are reset")
        check(Set(SettingsReset.keys.map(\.group)) == Set(SettingsGroup.allCases), "every group has a key")

        // Against a real defaults domain: set all, reset, see what is left. Keys of other apps and unknown keys stay.
        let name = "tux-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        func fill() {
            for k in SettingsReset.keys { d.set("v", forKey: k.key) }
            d.set("v", forKey: "other.app.key")
        }
        func left() -> Set<String> { Set(d.dictionaryRepresentation().keys).intersection(SettingsReset.keys.map(\.key) + ["other.app.key"]) }
        fill()
        SettingsReset.resetWarnings(d)
        check(left() == listed.union(["other.app.key"]).subtracting(SettingsReset.warningKeys), "Reset Warnings leaves everything else")
        fill()
        SettingsReset.resetSettings(d)
        check(left() == listed.union(["other.app.key"]).subtracting(design), "Reset Settings leaves hints, Advanced, permission state and the rest")
        for k in design { check(d.object(forKey: k) == nil, "\(k) is back to its default") }
        SettingsReset.resetSettings(d)
        SettingsReset.resetWarnings(d)
        check(left() == listed.union(["other.app.key"]).subtracting(design).subtracting(SettingsReset.warningKeys), "a second reset changes nothing more")

        // This file reaches nothing but UserDefaults.
        let own = try! String(contentsOf: root.appendingPathComponent("ios/Tuxedo/SettingsReset.swift"), encoding: .utf8)
        let code = own.split(separator: "\n", omittingEmptySubsequences: false).map { stripComment(String($0)) }.joined(separator: "\n")
        for banned in ["FileManager", "Keychain", "SecItem", "MachinePaths", "Security", "Machines", "LinkKeyStore", "ScreenPeers", "removePersistentDomain", "resetStandardUserDefaults"] {
            check(!code.contains(banned), "SettingsReset.swift must not mention \(banned)")
        }
        check(code.contains("import Foundation") && !code.contains("import UIKit") && !code.contains("import SwiftUI"), "Foundation only")

        if failures > 0 { fputs("test_settings_reset: \(failures) of \(checks) checks failed\n", stderr); exit(1) }
        print("test_settings_reset: ok (\(checks) checks)")
    }
}
