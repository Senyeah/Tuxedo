// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Binary units for machine sizes, so a 16 GB disk reads 16 GB and 4 GB of memory reads 4 GB.
enum MachineSize {
    static func string(_ bytes: Int64) -> String {
        let gb = Double(max(bytes, 0)) / Double(1 << 30)
        if gb >= 1 { return number(gb) + " GB" }
        return "\(Int((Double(max(bytes, 0)) / Double(1 << 20)).rounded())) MB"
    }

    /// "212 of 352 MB", or in GB when the total is that big
    static func pair(_ done: Int64, of total: Int64) -> String {
        if total >= 1 << 30 { return used(done, of: total) }
        return "\(Int((Double(max(done, 0)) / Double(1 << 20)).rounded())) of \(Int((Double(max(total, 0)) / Double(1 << 20)).rounded())) MB"
    }

    /// "4.2 of 16 GB"
    static func used(_ used: Int64, of total: Int64) -> String {
        let u = Double(max(used, 0)) / Double(1 << 30), t = Double(max(total, 0)) / Double(1 << 30)
        return "\(number(u)) of \(number(t)) GB"
    }

    private static func number(_ v: Double) -> String {
        let s = String(format: "%.1f", v)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }
}

/// Every string of the Machines screens, in the owner's copy rule (concise, no leaning sentences, no full stop on a row).
enum MachineText {
    static var device: String { Device.name }

    // Row
    static func shortSystem(_ name: String?) -> String {
        guard let name else { return "Linux" }
        var words = name.split(separator: " ").map(String.init)
        if words.count > 1, ["desktop", "console", "server"].contains(words.last!.lowercased()) { words.removeLast() }
        return words.joined(separator: " ")
    }

    static func offLine(_ m: VirtualMachine) -> String {
        let system = shortSystem(m.osName)
        guard let date = m.lastUsed else { return "\(system) · never started" }
        return "\(system) · last used " + date.formatted(date: .numeric, time: .omitted)
    }

    static func reason(_ reason: MachineIssue.Reason, detail: String?) -> String {
        switch reason {
        case .noInternet: return "Linux could not reach the internet"
        case .stoppedAtStart: return "The machine stopped when it started"
        case .folderUnreadable: return "A shared folder cannot be opened"
        case .lowStorage: return "Not enough storage to start"
        case .needsNewerTuxedo: return "Update Tuxedo in the App Store to start this machine"
        case .restartForSetup, .restartForAdditions: return "Restart needed"
        case .setupStopped: return "Setup stopped"
        case .stoppedByItself: return "Stopped by itself"
        case .setupNeedsAttention: return "Setup needs attention"
        case .setupNeedsPassword: return "Setup needs a password again"
        case .other: return detail ?? "This machine needs attention"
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
    static var setupBanner: String { "Set up Linux on this \(device) to start machines." }
    static let setupButton = "Set Up"
    static func lowStorage(free: Int64) -> String { "Machines need 3 GB free to start; this \(device) has \(MachineSize.string(free))." }
    static let freeUp = "Free Up Space"
    static let connectFailed = "Set up Linux in Settings to start machines"

    // Empty
    static let emptyTitle = "No Machines"
    static var emptyBody: String { "Create a machine to run Linux on this \(device)." }

    // Alerts
    static func otherRunningTitle(_ running: String) -> String { "“\(running)” is running" }
    static func otherRunningMessage(next: String) -> String { "Shut it down to start “\(next)”." }
    static func leaveTitle(_ name: String) -> String { "Leave “\(name)”?" }
    static func forceStopTitle(_ name: String) -> String { "Force Stop “\(name)”?" }
    static let forceStopMessage = "Unsaved work is lost and files can be damaged."
    static func shutDownTitle(_ name: String) -> String { "Shut Down “\(name)”?" }
    static let shutDownMessage = "Unsaved work can be lost."
    static let lowSpaceTitle = "Not enough free space to start"
    static func lowSpaceMessage(free: Int64) -> String { lowStorage(free: free) }
    static func starts(after name: String) -> String { "Starts after “\(name)”" }
    static func startingFirst(_ name: String) -> String { "“\(name)” is starting first" }
    static func stillStarting(_ name: String) -> String { "“\(name)” is still starting" }
    static let faceIDNeeded = "Face ID is needed"
    static let lockedSetting = "Shut down the machine to change this."

    // Cancel installation
    static let cancelInstallTitle = "Cancel the Installation?"
    static func cancelInstallMessage(_ name: String, half: Bool) -> String {
        half ? "“\(name)” and its half-made disk are removed." : "“\(name)” is removed."
    }
    static let keepFile = "Keep Downloaded File"
    static let deleteFile = "Delete Downloaded File"
    static let keepInstalling = "Keep Installing"
    static let fileNeeded = "Another machine needs the downloaded file, so it stays."

    // Rename, duplicate, export, remove
    static let renameTitle = "Rename Machine"
    static let sameName = "Another machine has this name"
    static let duplicateTitle = "Duplicate Machine"
    static let duplicateLines = [
        "The copy starts small and grows as the machines differ.",
        "Passwords saved in Linux apps are not copied.",
    ]
    static func duplicateLow(free: Int64) -> String { "A copy needs 1 GB free; this \(device) has \(MachineSize.string(free))." }
    static func exportBody(bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "Saves a folder to Tuxedo in Files, with the disk and settings." }
        return "Saves a folder of about \(MachineSize.string(bytes)) to Tuxedo in Files, with the disk and settings."
    }
    static let exportLeft = "Shared folder links, saved passwords and the last picture are left out."
    static func removeTitle(_ name: String) -> String { "Remove “\(name)”?" }
    static func removeMessage(_ name: String, bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "Keep Files moves “\(name)” to Files. Delete Files erases its disk for good." }
        return "Keep Files moves “\(name)” to Files. Delete Files erases its \(MachineSize.string(bytes)) disk for good."
    }
    static let removeNote = "Shared folder links and saved passwords are not kept. Anyone who opens Files on this device can read a kept disk."
    static func removeNeverStarted(_ name: String) -> String { "“\(name)” is erased. The saved system file stays." }
    static func keptToast(_ name: String) -> String { "“\(name)” is in Removed Machines in Files" }
    static func deletedToast(_ name: String) -> String { "“\(name)” was deleted" }
    static func removeFailed(_ name: String) -> String { "Could not remove “\(name)”" }
    static let noneFound = "No new machines found"

    // Notices
    static let keepOpen = "Keep Tuxedo open"
    static func notice(_ n: MachineNotice) -> String {
        let name = n.machine ?? "machine"
        let pct = n.progress.map { ", \(Int(($0 * 100).rounded(.down)))%" } ?? ""
        switch n.kind {
        case .adding: return "Adding “\(name)”\(pct)"
        case .addFailed:
            if let b = n.bytes { return "Could not add “\(name)”: \(MachineSize.string(b)) more space is needed" }
            return "Could not add “\(name)”"
        case .duplicating: return "Duplicating “\(name)”"
        case .duplicateFailed:
            if let b = n.bytes { return "Could not duplicate “\(name)”: only \(MachineSize.string(b)) is free" }
            return "Could not duplicate “\(name)”"
        case .exporting: return "Exporting “\(name)”\(pct)"
        case .exportFinished: return "“\(name)” exported to Tuxedo in Files"
        case .exportFailed:
            if n.detail?.localizedCaseInsensitiveContains("space") == true { return "Could not export “\(name)”: too little space there" }
            return "Could not export “\(name)”"
        case .exportStopped: return "The export of “\(name)” stopped when Tuxedo closed"
        case .listUnreadable: return "Tuxedo could not read its list of machines"
        case .listRestored: return "Tuxedo restored its list of machines from a copy"
        case .recordUnreadable:
            let c = n.count ?? 1
            return c == 1 ? "1 machine could not be read" : "\(c) machines could not be read"
        case .machinesFound: return (n.count ?? 0) == 1 ? "Added 1 machine" : "Added \(n.count ?? 0) machines"
        case .saveFailed: return "Tuxedo could not save the list of machines"
        case .folderKept: return "“\(name)” is in Removed Machines in Files"
        }
    }
}

extension MachineNotice {
    enum Rank: Int { case error = 0, job = 1, success = 2 }

    var rank: Rank {
        switch kind {
        case .adding, .duplicating, .exporting: return .job
        case .exportFinished, .folderKept, .machinesFound, .listRestored: return .success
        default: return .error
        }
    }
}
