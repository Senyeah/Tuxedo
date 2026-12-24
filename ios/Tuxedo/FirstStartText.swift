// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Every text of first-start setup. Pure. None takes the password.
enum FirstStartText {
    static let startingLinux = "Start Linux"
    static let preparingTools = "Prepare Tuxedo Additions"
    static let updatingTools = "Update Tuxedo Additions"
    static let restartStepID = "restart"
    static let toolsStepID = "additions.install"

    static func desktopTitle(_ desktop: FirstStartPlan.Desktop) -> String {
        switch desktop {
        case .plasma: return "KDE Plasma"
        case .xfce: return "Xfce"
        case .none: return "the desktop"
        }
    }

    static func desktopShort(_ desktop: FirstStartPlan.Desktop) -> String {
        desktop == .plasma ? "Plasma" : desktopTitle(desktop)
    }

    static func stepTitle(_ id: String, desktop: FirstStartPlan.Desktop) -> String {
        switch id {
        case toolsStepID: return updatingTools
        case FirstStartPlan.accountStep: return "Create the account"
        case FirstStartPlan.hostNameStep: return "Name the machine"
        case FirstStartPlan.sshStep: return "Set up SSH"
        case FirstStartPlan.desktopStep: return "Install \(desktopTitle(desktop))"
        default: return "Set up"
        }
    }

    static func restartStep(_ desktop: FirstStartPlan.Desktop) -> String { "Restart into \(desktopShort(desktop))" }

    static func counter(_ n: Int, of total: Int) -> String { "Step \(n) of \(total)" }

    static func title(_ machine: String) -> String { "Setting up \(machine)" }
    static let longTotal = "15 minutes or more in total."

    static func subtitle(_ counter: String, _ desktop: FirstStartPlan.Desktop) -> String {
        desktop == .none ? "\(counter)." : "\(counter). \(longTotal)"
    }

    /// "3 s", "6:10".
    static func took(_ seconds: Int) -> String {
        seconds < 60 ? "\(max(seconds, 0)) s" : clock(seconds)
    }
    static func clock(_ seconds: Int) -> String { "\(max(seconds, 0) / 60):" + String(format: "%02d", max(seconds, 0) % 60) }

    // MARK: Second lines

    static func waitingForInternet(seconds: Int) -> String { "Waiting for the internet, \(seconds) seconds." }
    static func installing(percent: Int) -> String { "Installing, \(percent) percent." }
    static let stepSlow = "No progress event for 10 minutes. The step still runs."
    static let desktopRestartsOnce = "The desktop restarts once."

    static let keepOpen = "Keep Tuxedo open."

    // MARK: Waits that run long

    static let linuxSlow = "Linux is still starting."
    static let linuxInstallingTools = "Installing Tuxedo Additions in Linux."
    static let linuxNoAnswer = "No answer from Linux. The guest may lack Tuxedo Additions."
    static let toolsSlow = "This takes longer than usual."
    static let noAnswerAfterJob = "Linux did not answer."
    static let toolsNotReady = "Tuxedo Additions did not start."
    static let jobNotSent = "The job did not reach Linux."
    static let passwordGone = "The Keychain has no saved password."
    static func needs(_ title: String) -> String { "Needs \u{201C}\(title)\u{201D} first." }
    static let unlockLine = "Unlock the saved password to continue."

    // MARK: Failure reasons. A missing or unknown code gets the last text.

    static func reason(code: String?) -> String {
        switch code {
        case "no_network": return "Linux cannot reach the internet."
        case "no_space": return "The guest disk has too little free space."
        case "apt": return "apt could not install a package."
        case "apt_update": return "apt could not update its package lists."
        case "account_refused": return "Linux refused this account."
        case "password_refused": return "Linux refused this password."
        case "cancelled": return "Setup was cancelled."
        default: return "This step did not finish."
        }
    }

    /// The codes the app knows; any other code from the guest is dropped.
    static let knownCodes: Set<String> = ["no_network", "no_space", "apt", "apt_update", "account_refused", "password_refused", "cancelled"]

    /// Codes where a second try with the same answers cannot work.
    static let finalCodes: Set<String> = ["account_refused", "password_refused", "cancelled"]

    // MARK: The sheet

    static let sheetTitle = "Setup Is Not Finished"
    static func notInstalled(_ desktop: String) -> String { "\(desktop) is not installed" }
    static let onlyDesktopMissing = "Linux and the account work. The desktop is missing."
    static let sshNotSet = "SSH is not set up"
    static let onlySSHMissing = "Linux and the account work. SSH is missing."
    static let notFinished = "Setup is not finished"
    static let stopped = "Setup stopped"
    static let notStarted = "Setup has not started"
    static let startsAtFirstStart = "Setup runs at the first start."
    static let accountWorks = "Linux and the account work."
    static let linuxWorks = "Linux works."
    static let linuxStarted = "Linux started."
    static let startedNoAnswer = "Linux started and no longer answers."
    static let terminalOnly = "Use the Terminal Only"
    static let terminalOnlyTitle = "Use the Terminal Only?"
    static let terminalOnlyMessage = "Skips the desktop and deletes the saved password from the Keychain."
    static let skipDoneMessage = "Skips these steps and deletes the saved password from the Keychain."
    static let showLog = "Show Log"
    static let hideLog = "Hide Log"
    static let accountDoneLine = "The machine works. Try Again runs the unfinished steps."
    static func accountOpenLine(device: String) -> String {
        "Until the account has a password, anyone who opens Tuxedo on this \(device) can use this machine."
    }
    static let goodConnection = "Try again on a stable connection."
    static let tryAgain = "Try Again"
    static let changeAccount = "Change Account Details"
    static let skipSteps = "Skip These Steps"
    static let copy = "Copy"
    static let skipTitle = "Skip the Unfinished Steps?"
    static let skipMessage = "Deletes the saved password from the Keychain. The first account stays without a password."
    static let skipConfirm = "Skip Steps"

    static let stopTitle = "Stop Setting Up?"
    static let stopMessage = "The current step stops. Setup resumes at the next start."
    static let stopConfirm = "Stop Setup"
    static let keepGoing = "Keep Going"
    static let showConsole = "Show Console"
    static let close = "Close"
    static let hide = "Hide"
    static let unlock = "Unlock"
    static let start = "Start"
    static let restartRefused = "Linux cannot restart yet. Try again in a moment."
    static let forceStop = "Force Stop"

    // MARK: Finish

    static func ready(_ machine: String) -> String { "\u{201C}\(machine)\u{201D} is ready." }
    static func restartTitle(_ machine: String, desktop: FirstStartPlan.Desktop) -> String {
        desktop == .none ? "Restart \u{201C}\(machine)\u{201D} to finish setup?"
                         : "Restart \u{201C}\(machine)\u{201D} to use \(desktopTitle(desktop))?"
    }
    static let restartBody = "Linux shows the console until it restarts."
    static let restartNow = "Restart Now"
    static let later = "Later"

    // MARK: Change Account Details

    static let changeTitle = "Change Account Details"
    static let saveAndTryAgain = "Save and Try Again"
    static func unlockReason(_ machine: String) -> String { "Unlock the saved password for \(machine)." }
}
