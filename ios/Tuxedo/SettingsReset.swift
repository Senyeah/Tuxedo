// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Every `UserDefaults` key the app uses, where the new Settings keeps it, and what each reset clears.
/// tests/test_settings_reset.swift scans the sources and fails when a key is in the code and not here.
/// This file only touches UserDefaults: no machines, files, Keychain or pairing.
enum SettingsGroup: String, CaseIterable {
    case look, runningMachine, mouse, trackpad, keyboard
    /// Counters for hints; Reset Warnings clears them.
    case hints
    /// Advanced > Speed.
    case speed
    /// Advanced > Allowing Linux, and the hidden keys beside it.
    case allowingLinux
    /// What the JIT setup check and the pairing source remember.
    case permissionState
    case machineDefaults, downloads
    /// No screen: set by a test launcher.
    case hidden
}

enum ResetSet { case warnings, settings, neither }

struct SettingKey: Equatable {
    var key: String
    var group: SettingsGroup
    var reset: ResetSet
    /// Where the new Settings shows it.
    var place: String

    init(_ key: String, _ group: SettingsGroup, _ reset: ResetSet, _ place: String) {
        self.key = key
        self.group = group
        self.reset = reset
        self.place = place
    }
}

enum SettingsReset {
    static let keys: [SettingKey] = [
        .init("appearance", .look, .settings, "Settings > Look"),
        .init("tux.matchScreenColors", .look, .settings, "Settings > Look, and the running machine"),
        .init("tux.display.brightness", .runningMachine, .settings, "Running machine"),
        .init("tux.controls.hintsShown", .hints, .warnings, "Reset Warnings"),
        .init("tux.trackpad.ghostShown", .hints, .warnings, "Reset Warnings"),
        .init("tux.trackpad.haptics", .trackpad, .settings, "Settings > Trackpad"),
        .init("tux.trackpad.motionFeel", .trackpad, .settings, "Settings > Trackpad"),
        .init("tux.trackpad.inputMode", .trackpad, .settings, "Settings > Trackpad"),
        .init("tux.trackpad.volumeMode", .trackpad, .settings, "Settings > Trackpad"),
        .init("tux.trackpad.swapButtons", .trackpad, .settings, "Settings > Trackpad"),
        .init("tux.mouse.speed", .mouse, .settings, "Settings > Mouse and Trackpad (iPad)"),
        .init("tux.mouse.reverse", .mouse, .settings, "Settings > Mouse and Trackpad (iPad)"),
        .init("tux.mouse.scrollSpeed", .mouse, .settings, "Settings > Mouse and Trackpad (iPad), and the running machine"),
        .init("tux.mouse.swapRightAndMiddle", .mouse, .settings, "Settings > Mouse and Trackpad (iPad)"),
        .init("tux.mouse.swapScrollAxes", .mouse, .settings, "Settings > Mouse, Mouse and Trackpad"),
        .init("tux.mouse.phoneLockOff", .mouse, .settings, "Settings > Mouse (iPhone)"),
        .init("tux.linux.keyboardFollows", .keyboard, .settings, "Settings > Keyboard"),
        .init("tux.linux.pasteKeys", .keyboard, .settings, "Settings > Keyboard, and the running machine"),
        .init("tux.perf.fastFlush", .speed, .neither, "Advanced > Speed"),
        .init("tux.perf.wfiSpin", .speed, .neither, "Advanced > Speed"),
        .init("tux.perf.superblocks", .speed, .neither, "Advanced > Speed"),
        .init("tux.perf.codeCacheMB", .speed, .neither, "Advanced > Speed"),
        .init("tux.jitMethod", .allowingLinux, .neither, "Advanced > Allowing Linux"),
        .init("tux.jit.autoEnable", .allowingLinux, .neither, "Advanced > Allowing Linux"),
        .init("tux.jit.trollStoreAuto", .allowingLinux, .neither, "none (hidden)"),
        .init("tux.keepDebuggerAttached", .allowingLinux, .neither, "none (hidden)"),
        .init("tux.jitPairingSource", .permissionState, .neither, "none (a record)"),
        .init("tux.jit.checked", .permissionState, .neither, "none (a record)"),
        .init("tux.cpus", .machineDefaults, .neither, "none (default for a machine with no saved count)"),
        .init("tux.install.wifiOnly", .downloads, .neither, "New Machine, Download Over"),
        .init("tux.linux.catalogueURL", .hidden, .neither, "none (Advanced may show it)"),
        .init("link.transport", .hidden, .neither, "none (test key)"),
        .init("link.aware.stopListener", .hidden, .neither, "none (test key)"),
    ]

    /// Names that look like keys in the code and are not: notification names, queue labels, thread names and file names.
    static let notKeys: [String: String] = [
        "tux.log": "file name",
        "tux.log.reader": "thread name",
        "tux.forwards": "queue label",
        "tux.volume.stream": "queue label",
        "tux.consoleReleasedKeys": "notification name",
        "tux.autopilot.details": "notification name",
        "tux.autopilot.additions-demo": "notification name",
        "tux.trackpad.revealTap": "notification name",
        "tux.session.debug-leave": "notification name (debug hook)",
        "tux.session.debug-return": "notification name (debug hook)",
        "_UIPointerLockStateSceneComponentKey": "private UIKit scene component name",
    ]

    /// The two counters for hints.
    static var warningKeys: [String] { keys.filter { $0.reset == .warnings }.map(\.key) }

    /// Appearance, color, keyboard, mouse and trackpad. Never Advanced, Linux Permission, machines or downloads.
    static var settingKeys: [String] { keys.filter { $0.reset == .settings }.map(\.key) }

    static func resetWarnings(_ defaults: UserDefaults = .standard) {
        warningKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    static func resetSettings(_ defaults: UserDefaults = .standard) {
        settingKeys.forEach { defaults.removeObject(forKey: $0) }
    }
}
