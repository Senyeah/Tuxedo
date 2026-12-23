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

    /// Swift source of some app folders: no comments (a // outside a string ends the line), no SettingsReset.swift itself.
    static func sources(_ dirs: [String]) -> [(file: String, text: String)] {
        var out: [(String, String)] = []
        for dir in dirs {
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

    /// Names given a text value on a let or var line: `static let a = "x", b = "y"` gives a and b.
    static func constants(_ text: String) -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for line in text.split(separator: "\n") where line.contains("let ") || line.contains("var ") {
            for pair in pairs("(\\w+) *(?::\\s*String)? *= *\"([^\"]+)\"", in: String(line)) { map[pair.0, default: []].insert(pair.1) }
        }
        return map
    }

    static func pairs(_ pattern: String, in text: String) -> [(String, String)] {
        let re = try! NSRegularExpression(pattern: pattern)
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let a = Range(m.range(at: 1), in: text), let b = Range(m.range(at: 2), in: text) else { return nil }
            return (String(text[a]), String(text[b]))
        }
    }

    /// The argument of every UserDefaults call that names a key: a literal, or an identifier (resolved by `constants`).
    static func keyArguments(_ text: String) -> [String] {
        var args: [String] = []
        args += matches("(?:object|bool|string|integer|double|float|array|data|url|stringArray|dictionary|removeObject)\\(forKey: *([^),\\s]+)", in: text, group: 1)
        args += matches("\\.set\\([^\\n]*forKey: *([^),\\s]+)\\)", in: text, group: 1)
        args += matches("AppStorage\\(([^),\\s]+)", in: text, group: 1)
        args += matches("ghostKey: *(\"[^\"]+\")", in: text, group: 1)
        return args
    }

    /// Argument names that are parameters, not constants: the literal is given where the function is called.
    static let parameters: Set<String> = ["ghostKey"]

    /// Everything in the sources that could be a defaults key, and the key arguments that could not be resolved.
    static func scan(_ files: [(file: String, text: String)]) -> (found: [String: String], unresolved: [String]) {
        var consts: [String: Set<String>] = [:]
        for f in files { for (k, v) in constants(f.text) { consts[k, default: []].formUnion(v) } }
        var found: [String: String] = [:]
        var unresolved: [String] = []
        for f in files {
            var here = Set<String>()
            // a literal that looks like one of ours
            here.formUnion(matches("\"((?:tux|link|screen)\\.[A-Za-z0-9_.\\-]+)\"", in: f.text, group: 1))
            // a constant named ...Key
            here.formUnion(matches("static +(?:let|var) +(?:\\w*Key|key)\\b *(?::[^=\\n]+)?= *\"([^\"]+)\"", in: f.text, group: 1))
            for arg in keyArguments(f.text) {
                if arg.hasPrefix("\"") { here.insert(String(arg.dropFirst().dropLast())); continue }
                let name = String(arg.split(separator: ".").last ?? Substring(arg))
                if let values = consts[name] { here.formUnion(values) } else if !parameters.contains(name) { unresolved.append("\(arg) (\(f.file))") }
            }
            for k in here where found[k] == nil { found[k] = f.file }
        }
        return (found, unresolved)
    }

    static func main() {
        let listed = Set(SettingsReset.keys.map(\.key))
        let allowedNames = listed.union(SettingsReset.notKeys.keys)
        check(listed.count == SettingsReset.keys.count, "no key is listed twice")
        check(listed.isDisjoint(with: SettingsReset.notKeys.keys), "a name is a key or not a key, not both")

        // The scan: every candidate in the code is listed or named as not a key; every entry is still in the code.
        let files = sources(["Tuxedo", "Link", "Pad", "Shared"])
        check(files.count > 50, "the scan reads the sources (\(files.count) files)")
        let scanned = scan(files)
        check(scanned.unresolved.isEmpty, "a defaults key argument the scan cannot resolve: \(scanned.unresolved)")
        let inCode = Set(scanned.found.keys)
        for c in inCode.sorted() where !allowedNames.contains(c) {
            check(false, "key in the code but not in SettingsReset: \"\(c)\" (\(scanned.found[c] ?? "?"))")
        }
        for k in listed.sorted() { check(inCode.contains(k), "listed key not in the code any more: \"\(k)\"") }
        for k in SettingsReset.notKeys.keys.sorted() { check(inCode.contains(k), "not-a-key entry not in the code any more: \"\(k)\"") }

        // The two other apps keep their own defaults; Tuxedo cannot reset them. They are listed apart.
        let others = Set(SettingsReset.otherAppKeys.keys)
        check(others.isDisjoint(with: listed) && others.isDisjoint(with: SettingsReset.notKeys.keys), "other apps' keys are not in the Tuxedo list")
        let otherScan = scan(sources(["TuxScreen", "TuxJITHelper"]))
        check(otherScan.unresolved.isEmpty, "other apps: a key argument the scan cannot resolve: \(otherScan.unresolved)")
        for c in otherScan.found.keys.sorted() where !others.contains(c) && !listed.contains(c) && !SettingsReset.notKeys.keys.contains(c) && SettingsReset.otherAppNotKeys[c] == nil {
            check(false, "key in TuxScreen or TuxJITHelper but not in SettingsReset.otherAppKeys: \"\(c)\" (\(otherScan.found[c] ?? "?"))")
        }
        for k in SettingsReset.otherAppNotKeys.keys.sorted() { check(otherScan.found[k] != nil, "other-app not-a-key entry not in the code any more: \"\(k)\"") }
        for k in others.sorted() { check(otherScan.found[k] != nil, "other-app key not in the code any more: \"\(k)\"") }

        // The scan itself can see: a key given four ways, a constant behind an identifier, one in a comment, and one it cannot resolve.
        let sample = """
        @AppStorage("a.b") var x = 1
        d.set(1, forKey: "c.d")
        static let thingKey = "e.f"
        // forKey: "g.h"
        let y = "tux.z" // "tux.q"
        enum K { static let sendIt = "m.n", other = "o.p" }
        d.bool(forKey: K.sendIt)
        d.set(2, forKey: K.other)
        d.object(forKey: mystery)
        dict.removeValue(forKey: notDefaults)
        """.split(separator: "\n").map { stripComment(String($0)) }.joined(separator: "\n")
        let probe = scan([("sample.swift", sample)])
        check(Set(probe.found.keys) == ["a.b", "c.d", "e.f", "tux.z", "m.n", "o.p"], "scanner finds \(probe.found.keys.sorted())")
        check(probe.unresolved.count == 1 && probe.unresolved[0].hasPrefix("mystery"), "scanner reports an argument it cannot resolve: \(probe.unresolved)")

        // Reset sets: the design's lists, spelled out.
        check(Set(SettingsReset.warningKeys) == ["tux.trackpad.ghostShown"], "Reset Warnings clears the two hint counters")
        // Each place names a screen that exists.
        let places = ["Settings > Appearance", "Settings > Input", "Settings > Engine", "Settings > Connect When Tuxedo Opens", "Settings > Ask for Face ID", "Settings > Reset Settings", "Running machine", "none"]
        for k in SettingsReset.keys { check(places.contains { k.place.hasPrefix($0) }, "\(k.key) is shown at \(k.place)") }
        let design: Set<String> = ["appearance", "tux.matchScreenColors", "tux.display.brightness",
                                   "tux.trackpad.haptics", "tux.trackpad.motionFeel", "tux.trackpad.inputMode", "tux.trackpad.volumeMode", "tux.trackpad.swapButtons",
                                   "tux.mouse.speed", "tux.mouse.reverse", "tux.mouse.scrollSpeed", "tux.mouse.swapRightAndMiddle", "tux.mouse.swapScrollAxes", "tux.mouse.phoneLockOff",
                                   "tux.linux.keyboardFollows", "tux.linux.pasteKeys"]
        check(Set(SettingsReset.settingKeys) == design, "Reset Settings clears exactly the design's list")
        check(SettingsReset.keys.filter { $0.key.hasPrefix("tux.mouse.") }.allSatisfy { $0.reset == .settings }, "every tux.mouse key is in Reset Settings")
        check(Set(SettingsReset.warningKeys).isDisjoint(with: SettingsReset.settingKeys), "the two sets do not overlap")

        // Never reset: permission state, Engine, machine defaults, downloads, hidden keys.
        let kept: Set<SettingsGroup> = [.speed, .allowingLinux, .permissionState, .protection, .machineDefaults, .downloads, .hidden]
        for k in SettingsReset.keys where kept.contains(k.group) { check(k.reset == .neither, "\(k.key) is never reset") }
        for k in ["tux.lock.graceSeconds", "tux.jit.checked", "tux.jitPairingSource", "tux.jitMethod", "tux.jit.autoEnable", "tux.keepDebuggerAttached", "tux.jit.trollStoreAuto",
                  "tux.cpus", "tux.perf.codeCacheMB", "tux.install.mobileData", "tux.linux.catalogueURL", "link.transport", "link.aware.stopListener"] {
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
        check(left() == listed.union(["other.app.key"]).subtracting(design), "Reset Settings leaves hints, Engine, permission state and the rest")
        for k in design { check(d.object(forKey: k) == nil, "\(k) is back to its default") }
        SettingsReset.resetSettings(d)
        SettingsReset.resetWarnings(d)
        check(left() == listed.union(["other.app.key"]).subtracting(design).subtracting(SettingsReset.warningKeys), "a second reset changes nothing more")

        // This file reaches nothing but UserDefaults.
        let own = try! String(contentsOf: root.appendingPathComponent("ios/Tuxedo/SettingsReset.swift"), encoding: .utf8)
        let code = own.split(separator: "\n", omittingEmptySubsequences: false).map { stripComment(String($0)) }.joined(separator: "\n")
        for banned in ["FileManager", "Keychain", "SecItem", "MachinePaths", "Security", "Machines", "LinkKeyStore", "ScreenPeers", "Vault", "removePersistentDomain", "resetStandardUserDefaults"] {
            check(!code.contains(banned), "SettingsReset.swift must not mention \(banned)")
        }
        check(code.contains("import Foundation") && !code.contains("import UIKit") && !code.contains("import SwiftUI"), "Foundation only")

        if failures > 0 { fputs("test_settings_reset: \(failures) of \(checks) checks failed\n", stderr); exit(1) }
        print("test_settings_reset: ok (\(checks) checks)")
    }
}
