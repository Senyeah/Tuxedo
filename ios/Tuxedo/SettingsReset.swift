// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Every UserDefaults key of the Tuxedo app, grouped by what they are; tests/test_settings_reset.swift keeps it whole.
/// Only UserDefaults is touched here: no machines, files, Keychain or pairing.
enum SettingsGroup: String, CaseIterable {
    case look, runningMachine, mouse, trackpad, keyboard
    /// Counters for hints; Reset Warnings clears them.
    case hints
    /// Engine > Speed and Code Cache.
    case speed
    /// How Linux is allowed, and the hidden keys beside it.
    case allowingLinux
    /// What the JIT setup check and the pairing source remember.
    case permissionState
    /// When Face ID is asked.
    case protection
    case machineDefaults, downloads
    /// No screen: set by a test launcher.
    case hidden
}

enum ResetSet { case warnings, settings, neither }

struct SettingKey: Equatable {
    var key: String
    var group: SettingsGroup
    var reset: ResetSet
    /// Where Settings shows it.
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
        .init("appearance", .look, .settings, "Settings > Appearance"),
        .init("tux.matchScreenColors", .look, .settings, "Settings > Appearance"),
        .init("tux.display.brightness", .runningMachine, .settings, "Running machine"),
        .init("tux.trackpad.ghostShown", .hints, .warnings, "Settings > Reset Settings > Reset Warnings"),
        .init("tux.trackpad.haptics", .trackpad, .settings, "Settings > Input"),
        .init("tux.trackpad.motionFeel", .trackpad, .settings, "Settings > Input"),
        .init("tux.trackpad.inputMode", .trackpad, .settings, "Settings > Input"),
        .init("tux.trackpad.volumeMode", .trackpad, .settings, "Settings > Input"),
        .init("tux.trackpad.swapButtons", .trackpad, .settings, "Settings > Input"),
        .init("tux.mouse.speed", .mouse, .settings, "Settings > Input (iPad)"),
        .init("tux.mouse.reverse", .mouse, .settings, "Settings > Input (iPad)"),
        .init("tux.mouse.scrollSpeed", .mouse, .settings, "Settings > Input"),
        .init("tux.mouse.swapRightAndMiddle", .mouse, .settings, "Settings > Input (iPad)"),
        .init("tux.mouse.swapScrollAxes", .mouse, .settings, "Settings > Input"),
        .init("tux.mouse.phoneLockOff", .mouse, .settings, "Settings > Input (iPhone)"),
        .init("tux.linux.keyboardFollows", .keyboard, .settings, "Settings > Input"),
        .init("tux.linux.pasteKeys", .keyboard, .settings, "Settings > Input, and the running machine"),
        .init("tux.perf.fastFlush", .speed, .neither, "Settings > Engine"),
        .init("tux.perf.wfiSpin", .speed, .neither, "Settings > Engine"),
        .init("tux.perf.superblocks", .speed, .neither, "Settings > Engine"),
        .init("tux.perf.codeCacheMB", .speed, .neither, "Settings > Engine"),
        .init("tux.gfx.vulkan", .speed, .neither, "Settings > Engine"),
        .init("tux.jitMethod", .allowingLinux, .neither, "Settings > Engine"),
        .init("tux.jit.autoEnable", .allowingLinux, .neither, "Settings > Attach JIT at App Launch"),
        .init("tux.controls.tabPlace", .runningMachine, .neither, "Running machine: drag the tab of full screen"),
        .init("tux.controls.barHidden", .runningMachine, .neither, "Running machine: swipe the controls down or up"),
        .init("tux.jit.trollStoreAuto", .allowingLinux, .neither, "none (hidden)"),
        .init("tux.keepDebuggerAttached", .allowingLinux, .neither, "none (hidden)"),
        .init("tux.jitPairingSource", .permissionState, .neither, "none (a record)"),
        .init("tux.jit.checked", .permissionState, .neither, "none (a record)"),
        .init("tux.jit.distrusted", .permissionState, .neither, "none (a record)"),
        .init("tux.session.live", .permissionState, .neither, "none (a record: the machine that runs now)"),
        .init("tux.start.durations", .permissionState, .neither, "none (a record: how long the last starts took)"),
        .init("tux.lock.graceSeconds", .protection, .neither, "Settings > Ask for Face ID (a reset must not ask less often)"),
        .init("tux.cpus", .machineDefaults, .neither, "none (default for a machine with no saved count)"),
        .init("tux.install.mobileData", .downloads, .neither, "none (a record: the installs that may use mobile data, each cleared when its install ends)"),
        .init("tux.linux.catalogueURL", .hidden, .neither, "none (hidden override; the test launcher sets it)"),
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
        "tux.pointer.mouseTookOver": "notification name",
        "tux.session.debug-leave": "notification name (debug hook)",
        "tux.session.debug-return": "notification name (debug hook)",
        "_displayCornerRadius": "private UIKit property name",
        "_UIPointerLockStateSceneComponentKey": "private UIKit scene component name",
    ]

    /// Keys of TuxScreen and TuxJITHelper: other apps with their own defaults. Tuxedo cannot reset them and no reset here touches them.
    static let otherAppKeys: [String: String] = [
        "screen.bitrateMbit": "TuxScreen",
        "screen.chroma422": "TuxScreen",
        "screen.cornerHintDismissed": "TuxScreen",
        "screen.dimRestoreBrightness": "TuxScreen",
        "screen.directDecode": "TuxScreen",
        "screen.display.guestScale": "TuxScreen",
        "screen.display.resolutionPercent": "TuxScreen",
        "screen.edgeInset": "TuxScreen",
        "screen.guestScale": "TuxScreen",
        "screen.keyboardHideWithHardware": "TuxScreen",
        "screen.keyboardOn": "TuxScreen",
        "screen.lockOrientation": "TuxScreen",
        "screen.pinWindow": "TuxScreen",
        "screen.pointerSpeed": "TuxScreen",
        "screen.previewRelay": "TuxScreen",
        "screen.resolutionPercent": "TuxScreen",
        "screen.scrollDirection": "TuxScreen",
        "screen.scrollLearnedReverse": "TuxScreen",
        "screen.scrollSwapAxes": "TuxScreen",
        "screen.sendKeyboard": "TuxScreen",
        "screen.sendMouse": "TuxScreen",
        "screen.soundOn": "TuxScreen",
        "screen.volume": "TuxScreen",
        "tux.lastRSDPort": "TuxJITHelper",
    ]

    /// Names in those apps that look like keys and are not.
    static let otherAppNotKeys: [String: String] = [
        "screen.log": "file name",
        "tux.screen.changed": "notification name",
        "tux-jit-request": "pasteboard item name",
        "tux-jit-response": "pasteboard item name",
        "\\(name) \\(ok)": "a local dictionary key",
    ]

    /// The two counters for hints.
    static var warningKeys: [String] { keys.filter { $0.reset == .warnings }.map(\.key) }

    /// Appearance, color, keyboard, mouse and trackpad. Never Engine, Linux Permission, machines or downloads.
    static var settingKeys: [String] { keys.filter { $0.reset == .settings }.map(\.key) }

    static func resetWarnings(_ defaults: UserDefaults = .standard) {
        warningKeys.forEach { defaults.removeObject(forKey: $0) }
    }

    static func resetSettings(_ defaults: UserDefaults = .standard) {
        settingKeys.forEach { defaults.removeObject(forKey: $0) }
    }
}
