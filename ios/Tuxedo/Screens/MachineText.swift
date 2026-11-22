// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Every string of the Machines screens, in the owner's copy rule (concise, no leaning sentences).
enum MachineText {
    static var device: String { Device.name }

    // Row line 3
    static func lastUsed(_ date: Date?) -> String {
        guard let date else { return "Never started" }
        return "Last used " + date.formatted(date: .numeric, time: .omitted)
    }

    static func summary(_ m: VirtualMachine) -> String {
        "\(m.osName ?? "Linux") · \(MemoryAmount.text(m.ramMB))\u{00A0}GB memory"
    }

    static func reason(_ reason: MachineIssue.Reason, detail: String?) -> String {
        switch reason {
        case .noInternet: return "Linux could not reach the internet. Connect to Wi-Fi, then try again."
        case .stoppedAtStart: return "The machine stopped when it started."
        case .folderUnreadable: return "A shared folder cannot be opened."
        case .lowStorage: return "Not enough storage to start."
        case .needsNewerTuxedo: return "This machine needs a newer Tuxedo. Update Tuxedo in the App Store."
        case .restartForSetup, .restartForAdditions: return "Restart needed."
        case .setupStopped: return "Setup stopped."
        case .setupNeedsAttention: return "Setup needs attention."
        case .setupNeedsPassword: return "Setup needs a password again."
        case .other: return detail ?? "This machine needs attention."
        }
    }

    static func fixLabel(_ fix: MachineIssue.Fix) -> String {
        switch fix {
        case .tryAgain: return "Try Again"
        case .details: return "Details"
        case .fixFolders: return "Fix Folders"
        case .freeUpSpace: return "Free Up Space"
        case .restartNow: return "Restart Now"
        case .start: return "Start"
        case .show: return "Show"
        case .changeAccountDetails: return "Change Account Details"
        }
    }

    // Banners
    static var setupBanner: String { "Machines cannot start until you set up Linux on this \(device)." }
    static let setupButton = "Set Up"
    static func lowStorage(free: Int64) -> String {
        "This \(device) has \(ByteText.string(free)) free. Machines need 3 GB free to start."
    }
    static let freeUp = "Free Up Space"

    // Empty
    static let emptyTitle = "No Machines"
    static var emptyBody: String { "Create a Linux machine to run Linux on this \(device)." }

    // Alerts
    static func otherRunningTitle(_ running: String) -> String { "“\(running)” is running" }
    static func otherRunningMessage(next: String) -> String { "Tuxedo runs one machine at a time. Shut it down to start “\(next)”." }
    static func forceStopTitle(_ name: String) -> String { "Force Stop “\(name)”?" }
    static let forceStopMessage = "Linux stops at once. Unsaved work is lost and files can be damaged."
    static func shutDownTitle(_ name: String) -> String { "Shut Down “\(name)”?" }
    static let shutDownMessage = "Linux closes its programs and turns off. Unsaved work can be lost."
    static let lowSpaceTitle = "Not enough free space to start"
    static func lowSpaceMessage(free: Int64) -> String { "Linux needs 3 GB free. This \(device) has \(ByteText.string(free)) free." }
    static func waiting(for name: String) -> String { "Waiting for “\(name)” to shut down" }

    // Cancel installation (area 1's, SHARED 3.2)
    static let cancelInstallTitle = "Cancel the Installation?"
    static func cancelInstallMessage(_ name: String, half: Bool) -> String {
        half ? "Tuxedo removes “\(name)” and its half-made disk. You can keep the downloaded system file."
             : "Tuxedo removes “\(name)”. You can keep the downloaded system file."
    }
    static let keepFile = "Keep Downloaded File"
    static let deleteFile = "Delete Downloaded File"
    static let keepInstalling = "Keep Installing"
    static let fileNeeded = "Another machine needs this file."

    // Rename, duplicate, export, remove
    static let renameTitle = "Rename Machine"
    static let sameName = "Another machine has this name."
    static let duplicateTitle = "Duplicate Machine"
    static let duplicateLines = [
        "The copy shares disk space with the original and grows as they differ.",
        "Passwords saved in Linux apps are not copied.",
        "Both machines keep the same Linux host name.",
    ]
    static func duplicateLow(free: Int64) -> String { "This \(device) has \(ByteText.string(free)) free. A copy needs at least 1 GB." }
    static func exportBody(_ name: String, bytes: Int64) -> String {
        "Export makes a folder in Files, in Tuxedo, Exports. “\(name)” uses about \(ByteText.string(bytes))."
    }
    static let exportKept = "The folder keeps the disk, the name, memory, processors, screen size, graphics choices, touch mode, port forwards, and the names and modes of shared folders."
    static let exportNotKept = "Not kept: links to shared folders, passwords saved in Linux apps, the last picture."
    static let exportAdd = "Add Existing Machine reads this folder."
    static func removeTitle(_ name: String) -> String { "Remove “\(name)”?" }
    static func removeMessage(bytes: Int64) -> String {
        "Keep Files moves the disk and settings to Files, where anyone with this \(device) can read them. Links to shared folders and passwords saved in Linux apps are not kept. Delete Files erases the \(ByteText.string(bytes)) disk and cannot be undone."
    }
    static func removeNeverStarted(_ name: String) -> String { "Delete Files erases “\(name)”. You can make it again from the saved system file." }
    static func keptToast(_ name: String) -> String { "“\(name)” is in Files, in Removed Machines." }
    static func deletedToast(_ name: String) -> String { "“\(name)” was deleted." }
    static let noneFound = "No new machines found."

    // Notices
    static func notice(_ n: MachineNotice) -> String {
        let name = n.machine ?? "machine"
        let pct = n.progress.map { ", \(Int(($0 * 100).rounded(.down)))%" } ?? ""
        let more = n.detail.map { " " + $0 } ?? ""
        switch n.kind {
        case .adding: return "Adding “\(name)”\(pct). Keep Tuxedo open."
        case .addFailed:
            if let b = n.bytes { return "Could not add “\(name)”. Free up \(ByteText.string(b))." }
            return "Could not add “\(name)”." + more
        case .duplicating: return "Duplicating “\(name)”. Keep Tuxedo open."
        case .duplicateFailed:
            if let b = n.bytes { return "Could not duplicate “\(name)”. Only \(ByteText.string(b)) free." }
            return "Could not duplicate “\(name)”." + more
        case .exporting: return "Exporting “\(name)”\(pct). Keep Tuxedo open."
        case .exportFinished: return "“\(name)” is in Files, in Tuxedo, Exports."
        case .exportFailed: return "Could not export “\(name)”." + more
        case .exportStopped: return "The export of “\(name)” stopped when Tuxedo closed."
        case .listUnreadable: return "Tuxedo could not read its list of machines."
        case .listRestored: return "Tuxedo restored its list of machines from a copy."
        case .recordUnreadable: return "Tuxedo could not read \(n.count ?? 1) machine\((n.count ?? 1) == 1 ? "" : "s"). The others are shown."
        case .machinesFound: return "Added \(n.count ?? 0) machine\((n.count ?? 0) == 1 ? "" : "s") to the list."
        case .saveFailed: return "Tuxedo could not save the list of machines."
        case .folderKept: return "“\(name)” is in Files, in Removed Machines."
        }
    }
}
