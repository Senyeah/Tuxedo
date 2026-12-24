// SPDX-License-Identifier: GPL-2.0-or-later

/// When the vault's screens are open. An opening asks for Face ID or the passcode, unless the app's one approval holds (AppLock).
struct VaultLock: Equatable {
    enum Phase: Equatable { case locked, checking, open, refused }

    private(set) var phase = Phase.locked
    private(set) var ticket = 0

    var isOpen: Bool { phase == .open }
    /// A refusal waits for the button: a prompt that comes again by itself cannot be left.
    var asksByItself: Bool { phase == .locked }

    /// The app switcher takes its picture while the scene is not active.
    func covers(active: Bool) -> Bool { !isOpen || !active }

    /// The ticket of the check to show; nil when one is on screen or none is needed.
    mutating func ask(approved: Bool = false) -> Int? {
        guard phase == .locked || phase == .refused else { return nil }
        if approved {
            phase = .open
            return nil
        }
        phase = .checking
        ticket += 1
        return ticket
    }

    /// The answer to an older check counts for nothing.
    mutating func checked(_ ticket: Int, passed: Bool) {
        guard phase == .checking, ticket == self.ticket else { return }
        phase = passed ? .open : .refused
    }

    /// The app left the foreground, the device locks, or the last screen of the vault closed.
    mutating func leave(closed: Bool = false) {
        if phase != .refused || closed { phase = .locked }
    }
}

/// When a machine's Linux may have the vault's entries.
enum VaultExposure {
    /// `checked`: the machine's session is open after a check, not a test that skipped it.
    /// `deviceProtected`: the device has Face ID or a passcode now. `shares`: the machine's switch, on when missing.
    static func allowed(checked: Bool, deviceProtected: Bool, shares: Bool?) -> Bool {
        checked && deviceProtected && shares != false
    }

    /// The guest may approve 1Password's system unlock (host/secrets.c). `unlocks`: the machine's switch, on when missing.
    static func approves1Password(exposed: Bool, unlocks: Bool?) -> Bool { exposed && unlocks != false }
}

/// The line under "Unlock 1Password".
enum OnePasswordText {
    static func subtitle(shares: Bool, install: OnePasswordInstall?) -> String {
        switch install {
        case .flatpak: return "No system unlock in the Flatpak. Use the tarball from 1password.com"
        case .unregistered: return "Install the policy with sudo /opt/1Password/after-install.sh in Linux"
        case .system, nil: return shares ? "Approves the polkit prompt while the vault is open" : "Needs “Share the Vault”"
        }
    }
}
