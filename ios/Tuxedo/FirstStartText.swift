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
        case FirstStartPlan.accountStep: return "Create your account"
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
    static let stepSlow = "This step is slow but still running."
    static let desktopRestartsOnce = "The desktop restarts once."

    static let keepOpen = "Keep Tuxedo open."

    // MARK: Waits that run long

    static let linuxSlow = "Linux is still starting."
    static let linuxInstallingTools = "Installing Tuxedo Additions in Linux."
    static let linuxNoAnswer = "Linux has not answered and may have no Tuxedo Additions."
    static let toolsSlow = "This takes longer than usual."
    static let noAnswerAfterJob = "Linux did not answer."
    static let toolsNotReady = "Tuxedo Additions did not start."
    static let jobNotSent = "The steps did not reach Linux."
    static let passwordGone = "The saved password is gone."
    static func needs(_ title: String) -> String { "Needs \u{201C}\(title)\u{201D} first." }
    static let unlockLine = "Unlock the saved password to continue."

    // MARK: Failure reasons. A missing or unknown code gets the last text.

    static func reason(code: String?) -> String {
        switch code {
        case "no_network": return "Linux cannot reach the internet."
        case "no_space": return "There is not enough space in Linux."
        case "apt": return "A program could not be installed."
        case "apt_update": return "Linux could not get the list of programs."
        case "account_refused": return "Linux refused this account."
        case "password_refused": return "Linux refused this password."
        case "cancelled": return "You stopped setup."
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
    static let onlyDesktopMissing = "Linux and your account work. Only the desktop is missing."
    static let sshNotSet = "SSH is not set up"
    static let onlySSHMissing = "Linux and your account work. Only SSH is missing."
    static let notFinished = "Setup is not finished"
    static let stopped = "Setup stopped"
    static let notStarted = "Setup has not started"
    static let startsAtFirstStart = "Linux is set up when this machine first starts."
    static let accountWorks = "Linux and your account work."
    static let linuxWorks = "Linux works."
    static let linuxStarted = "Linux started."
    static let startedNoAnswer = "Linux started, but it does not answer now."
    static let terminalOnly = "Use the Terminal Only"
    static let terminalOnlyTitle = "Use the Terminal Only?"
    static let terminalOnlyMessage = "Tuxedo does not install the desktop, and it forgets the saved password."
    static let skipDoneMessage = "Tuxedo forgets these steps and the saved password."
    static let showLog = "Show Log"
    static let hideLog = "Hide Log"
    static let accountDoneLine = "The machine works, and Try Again runs the steps that are not done."
    static func accountOpenLine(device: String) -> String {
        "Until the account has a password, anyone who opens Tuxedo on this \(device) can use this machine."
    }
    static let goodConnection = "Try again when you have a good connection."
    static let tryAgain = "Try Again"
    static let changeAccount = "Change Account Details"
    static let skipSteps = "Skip These Steps"
    static let copy = "Copy"
    static let skipTitle = "Skip the Unfinished Steps?"
    static let skipMessage = "Tuxedo forgets these steps and the saved password, and the first account keeps no password."
    static let skipConfirm = "Skip Steps"

    static let stopTitle = "Stop Setting Up?"
    static let stopMessage = "The current step stops, and setup continues the next time you start this machine."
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
