// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Launch arguments that put the settings screens in a known state for screenshots. Everything real is DEBUG only;
/// a Release build gets the no-op forms below.
///   TUX_UI_FIRST=new|allowed    the first page of a new install, over the app
///   --tux-open settings|input|click|vibration|appearance|ipad-screens|storage|engine|about|licences|source   open Settings there
///   --tux-layout split          an iPad: Settings as the detail column of a split view
///   --tux-state a,b             free-up, free-up-selected, free-up-skipped, reset-settings, reset-warnings
///   --tux-seed all|machine|kept|unfinished|saved|exports|none   made-up files and one made-up machine, written before the first scan
///   --tux-drive settings|freeup  runs the real reset and free-up code and writes Documents/drive-NAME.txt
///   --tux-scan-delay SECONDS    holds the Storage scan, to see the scanning state
///   --tux-unreadable            the report says some files could not be counted
///   --tux-free BYTES            the free figure the report shows (the volume cannot be made low)
enum ScreensDebug {
    #if DEBUG
    private static let args = ProcessInfo.processInfo.arguments

    private static func value(_ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    static func wants(_ state: String) -> Bool { (value("--tux-state") ?? "").split(separator: ",").contains { $0 == state } }

    static var route: [SettingsScreen.Route] {
        switch value("--tux-open") {
        case "storage": return [.storage]
        case "input": return [.input]
        case "click": return [.input, .clickWith]
        case "vibration": return [.input, .vibration]
        case "appearance": return [.appearance]
        case "engine", "advanced": return [.engine]
        case "about": return [.about]
        case "licences": return [.licences]
        case "source": return [.source]
        case "ipad-screens": return [.ipadScreens]
        default: return []
        }
    }

    static var unreadable: Bool { args.contains("--tux-unreadable") }

    static var scanDelay: UInt64 { value("--tux-scan-delay").flatMap { UInt64($0) } ?? 0 }

    static var freeBytes: Int64? { value("--tux-free").flatMap { Int64($0) } }

    /// Seeds files, then opens the screen. Called from `TuxApp.init`, before `collectImports` adopts the seeded machine.
    static func start() {
        SetUpLinuxDebug.start()
        if let state = ProcessInfo.processInfo.environment["TUX_UI_FIRST"] { present(FirstRunPage(forced: state == "allowed")) }
        if let seed = value("--tux-seed") { Seed.write(seed) }
        if let drive = value("--tux-drive") { Task { @MainActor in await Drive.run(drive) } }
        if value("--tux-open") != nil { present(Presenter(split: value("--tux-layout") == "split")) }
    }

    private static func present<V: View>(_ view: V) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
                  let root = window.rootViewController else { return }
            let host = UIHostingController(rootView: view)
            host.view.backgroundColor = .clear
            host.modalPresentationStyle = .overFullScreen
            var top = root
            while let next = top.presentedViewController { top = next }
            top.present(host, animated: false)
        }
    }

    private struct Presenter: View {
        var split: Bool
        @State private var show = true

        var body: some View {
            if split {
                NavigationSplitView {
                    List { Text("Machines"); Text("Storage"); Text("Settings") }.navigationTitle("Tuxedo")
                } detail: {
                    SettingsScreen(presentation: .page)
                }
            } else {
                Color.clear.sheet(isPresented: $show) { SettingsScreen() }
            }
        }
    }

    /// A run of the real code over made-up state; the report is a text file in Documents.
    private enum Drive {
        static var out = ""
        static func say(_ line: String) { out += line + "\n"; TuxLog.log("drive", line) }

        static func snapshot() -> [String: String] {
            Dictionary(uniqueKeysWithValues: SettingsReset.keys.map { k in
                (k.key, UserDefaults.standard.object(forKey: k.key).map { "\($0)" } ?? "nil")
            })
        }

        static func diff(_ a: [String: String], _ b: [String: String]) -> String {
            a.keys.sorted().filter { a[$0] != b[$0] }.map { "  \($0): \(a[$0] ?? "nil") -> \(b[$0] ?? "nil")" }.joined(separator: "\n")
        }

        static func tree(_ roots: [URL]) -> [String] {
            var lines: [String] = []
            for root in roots {
                let base = root.deletingLastPathComponent().path
                for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .totalFileAllocatedSizeKey]) ?? NSEnumerator() {
                    let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .totalFileAllocatedSizeKey])
                    if v?.isDirectory == true { continue }
                    lines.append("\(url.path.replacingOccurrences(of: base + "/", with: "")) \(v?.totalFileAllocatedSize ?? 0)")
                }
            }
            return lines.sorted()
        }

        @MainActor static func run(_ what: String) async {
            if what == "settings" {
                let d = UserDefaults.standard
                let before = snapshot()
                say("three settings changed through the keys the controls bind:")
                d.set(true, forKey: MouseScroll.swapKey)
                d.set(Sharing.PasteKeys.controlShift.rawValue, forKey: Sharing.PasteKeys.storageKey)
                d.set(false, forKey: KeyboardFollow.storageKey)
                d.set(false, forKey: EngineTuning.fastFlushKey) // Advanced: Reset Settings must leave it
                d.set(3, forKey: "tux.trackpad.ghostShown") // a warning counter: Reset Settings must leave it
                let changed = snapshot()
                say(diff(before, changed))
                SettingsReset.resetSettings()
                let afterSettings = snapshot()
                say("Reset Settings removed exactly:\n" + diff(changed, afterSettings))
                SettingsReset.resetWarnings()
                say("Reset Warnings removed exactly:\n" + diff(afterSettings, snapshot()))
            } else {
                try? await Task.sleep(nanoseconds: 4_000_000_000) // the seeded machine is adopted first
                let roots = [MachinePaths.root, Machines.inbox.appendingPathComponent("Removed Machines"), Machines.inbox.appendingPathComponent("Exports")]
                say("before:\n" + tree(roots).joined(separator: "\n"))
                let model = StorageModel()
                model.load()
                while model.report == nil { try? await Task.sleep(nanoseconds: 200_000_000) }
                let plan = model.plan ?? FreeUpPlan(items: [], shortBy: nil)
                say("plan: " + plan.items.map(\.id).joined(separator: ", ") + "; initial selection: \(plan.initialSelection)")
                let pick: Set<String> = ["unfinished:debian-desktop-20261115.hvsparse.lzfse", "kept:Work Debian"]
                say("confirmation: \(String(describing: plan.confirmation(pick)))")
                let result = await model.freeUp(plan.chosen(pick))
                say("freed \(result.freed) bytes, skipped \(result.skipped)")
                say("after:\n" + tree(roots).joined(separator: "\n"))
            }
            try? out.write(to: Machines.inbox.appendingPathComponent("drive-\(what).txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Made-up files in the places the report reads. Sizes are real bytes, so the figures are real, only smaller than a device's.
    private enum Seed {
        static let mb = 1 << 20
        static let catalogue = """
        {"images":[
         {"id":"debian-console","name":"Debian 13 (console)","version":"20261115","kind":"console","diskURL":"debian-console-20261115.hvsparse.lzfse","diskBytes":8388608,"diskSHA256":"fc84098af0b2b56f7a709e9f2fb1a7fe0906a26057b373a40dcad4d210a79cbc","unpackedBytes":16777216,"logicalBytes":3221225472,"firmwareURL":"u-boot-7b9486aed668.bin","firmwareBytes":1506312,"firmwareSHA256":"7b9486aed668717b8fa0b1d9d3d62516f96588993f0eccb3e8d8d7d5e4fe283e","kernel":"6.12","minBuild":1,"guestUser":"tux"},
         {"id":"debian-desktop","name":"Debian 13 (desktop)","version":"20261115","kind":"desktop","diskURL":"debian-desktop-20261115.hvsparse.lzfse","diskBytes":12582912,"diskSHA256":"04db3d909c6e28c6d9ba3702eac149ec4b06c0b209f5a07270312c4dc2843445","unpackedBytes":25165824,"logicalBytes":3221225472,"firmwareURL":"u-boot-7b9486aed668.bin","firmwareBytes":1506312,"firmwareSHA256":"7b9486aed668717b8fa0b1d9d3d62516f96588993f0eccb3e8d8d7d5e4fe283e","kernel":"6.12","minBuild":1,"guestUser":"tux"}]}
        """

        static func put(_ url: URL, _ bytes: Int) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(count: bytes).write(to: url)
        }

        static func write(_ scenario: String) {
            let all = scenario == "all"
            let docs = Machines.inbox
            guard scenario != "none" else { return }
            CatalogueStore.write(CatalogueCache(source: CatalogueSource.builtIn.absoluteString, savedAt: Date(), json: Data(catalogue.utf8)))
            let images = MachinePaths.root.appendingPathComponent(LinuxDownload.folderName, isDirectory: true)
            if all || scenario == "saved" {
                put(images.appendingPathComponent("debian-console-20261115.hvsparse.lzfse"), 8 * mb)
                put(images.appendingPathComponent("u-boot-7b9486aed668.bin"), 1 * mb)
            }
            if all || scenario == "unfinished" {
                put(images.appendingPathComponent("debian-desktop-20261115.hvsparse.lzfse.part"), 6 * mb)
            }
            if all || scenario == "kept" {
                for (name, size) in [("Work Debian", 20), ("Old Test", 4)] {
                    let f = docs.appendingPathComponent("Removed Machines/\(name)", isDirectory: true)
                    put(f.appendingPathComponent("disk.img.hvsparse"), size * mb)
                    put(f.appendingPathComponent("u-boot.bin"), 1 * mb)
                    try? Data("{\"name\":\"\(name)\",\"ramMB\":2048}".utf8).write(to: f.appendingPathComponent("machine.json"))
                }
            }
            if all || scenario == "exports" {
                put(docs.appendingPathComponent("Exports/Debian Backup/disk.img.hvsparse"), 9 * mb)
            }
            if all || scenario == "machine" {
                let f = docs.appendingPathComponent("Seed Machine", isDirectory: true)
                put(f.appendingPathComponent("disk.img"), 30 * mb)
                put(f.appendingPathComponent("u-boot.bin"), 1 * mb)
                try? Data("{\"name\":\"Seed Machine\",\"ramMB\":2048}".utf8).write(to: f.appendingPathComponent("machine.json"))
            }
        }
    }
    #else
    static func wants(_ state: String) -> Bool { false }
    static var route: [SettingsScreen.Route] { [] }
    static var scanDelay: UInt64 { 0 }
    static var unreadable: Bool { false }
    static func start() {}
    #endif
}
