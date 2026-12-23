// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import SwiftUI

/// Fixtures for the previews: made-up names, sizes and dates.
@MainActor enum StorageFixtures {
    static let day = Date(timeIntervalSince1970: 1_763_683_200) // 21/11/2026
    static let gb: Int64 = 1_000_000_000

    static func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }

    static let machines: [StorageReport.Machine] = [
        .init(id: UUID(), name: "Work Debian", bytes: 4_200_000_000, installing: false),
        .init(id: UUID(), name: "Test Plasma", bytes: 3_500_000_000, installing: false),
    ]

    static let kept: [StorageReport.KeptMachine] = [
        .init(name: "Old Test", bytes: 1_800_000_000, date: day, url: url("Old Test")),
        .init(name: "Work Debian Backup", bytes: 2_600_000_000, date: day, url: url("Work Debian Backup")),
    ]

    static let saved: [StorageReport.SavedSystem] = [
        .init(id: "debian-desktop-20261115.hvsparse.lzfse", name: "Debian 13 desktop", bytes: 352_000_000, date: day, inUse: false, urls: [url("a")], image: nil),
        .init(id: "debian-console-20261115.hvsparse.lzfse", name: "Debian 13 console", bytes: 239_000_000, date: day, inUse: false, urls: [url("b")], image: nil),
    ]

    static let unfinished: [StorageReport.Unfinished] = [
        .init(id: "debian-console-20261115.hvsparse.lzfse", name: "Debian 13 console", bytes: 120_000_000, date: day, urls: [url("c")], image: nil),
    ]

    static let exports: [StorageReport.Export] = [
        .init(name: "Debian Backup", bytes: 900_000_000, date: day, url: url("d"), isPartial: false),
    ]

    static var normal: StorageReport {
        var r = StorageReport()
        r.machines = machines
        r.freeBytes = 31 * gb
        r.otherBytes = 60_000_000
        return r
    }

    static var low: StorageReport {
        var r = normal
        r.freeBytes = 2_100_000_000
        return r
    }

    static var full: StorageReport {
        var r = normal
        r.kept = kept
        r.saved = saved
        r.unfinished = unfinished
        r.exports = exports
        return r
    }

    static func model(_ report: StorageReport) -> StorageModel {
        let m = StorageModel(loader: { report }, remover: { items, _ in (items.reduce(0) { $0 + $1.bytes }, []) })
        m.load()
        return m
    }

    static var scanning: StorageModel { StorageModel(loader: { try? await Task.sleep(nanoseconds: 3_600_000_000_000); return StorageReport() }) }
}

#Preview("Settings") { SettingsScreen() }
#Preview("Settings, dark") { SettingsScreen().preferredColorScheme(.dark) }
#Preview("Settings, largest text") { SettingsScreen().environment(\.dynamicTypeSize, .accessibility5) }
#Preview("Engine") { NavigationStack { EngineScreen() } }
#Preview("Input") { NavigationStack { InputSettingsScreen() } }
#Preview("iPad Screens") { NavigationStack { IPadScreensScreen() } }
#Preview("Licences") { NavigationStack { LicencesScreen() } }
#Preview("Source code") { NavigationStack { SourceCodeScreen() } }

#Preview("Storage, scanning") { NavigationStack { StorageScreen(model: StorageFixtures.scanning) } }
#Preview("Storage, normal") { NavigationStack { StorageScreen(model: StorageFixtures.model(StorageFixtures.normal)) } }
#Preview("Storage, low") { NavigationStack { StorageScreen(model: StorageFixtures.model(StorageFixtures.low)) } }
#Preview("Storage, unreadable") {
    var r = StorageFixtures.normal
    r.unreadable = true
    return NavigationStack { StorageScreen(model: StorageFixtures.model(r)) }
}
#Preview("Settings, as a page") { SettingsScreen(presentation: .page) }
#Preview("Storage, empty") { NavigationStack { StorageScreen(model: StorageFixtures.model(StorageReport())) } }
#Preview("Storage, kept machines") {
    var r = StorageFixtures.normal
    r.kept = StorageFixtures.kept
    return NavigationStack { StorageScreen(model: StorageFixtures.model(r)) }
}
#Preview("Storage, unfinished downloads") {
    var r = StorageFixtures.normal
    r.unfinished = StorageFixtures.unfinished
    return NavigationStack { StorageScreen(model: StorageFixtures.model(r)) }
}
#Preview("Storage, everything") { NavigationStack { StorageScreen(model: StorageFixtures.model(StorageFixtures.full)) } }
#Preview("Free up, nothing checked") { FreeUpSheet(model: StorageFixtures.model(StorageFixtures.full)) }
#Preview("Free up, with a selection") {
    FreeUpSheet(model: StorageFixtures.model(StorageFixtures.full), selection: ["unfinished:debian-console-20261115.hvsparse.lzfse", "kept:Old Test"])
}
#Preview("Free up, skipped") {
    FreeUpSheet(model: StorageFixtures.model(StorageFixtures.full), skipped: ["“Debian 13 desktop” is in use now."])
}
#Preview("Free up, nothing to free") { FreeUpSheet(model: StorageFixtures.model(StorageFixtures.normal)) }
#endif
