// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The one state a machine row shows (SHARED 3.1, line 3 and the trailing control).
enum ListRowState: Equatable {
    // The session holds the machine (SessionMachine.rowState)
    case starting, running, settingUp, updatingAdditions, locked, stoppedUnexpectedly
    case shuttingDown(overdue: Bool)
    // Install (InstallQueue.row)
    case waitingWiFi, waitingInternet
    case waitingStorage(shortBy: Int64)
    case waitingOther(UUID)
    case waitingDisk
    case downloading(percent: Int)
    case onHold(done: Int64, total: Int64)
    case openApp
    case preparing(percent: Int)
    case finishing   // no row text in SHARED: the screen shows it as the last step of Preparing
    case cancelling  // an install being cancelled: no row text in SHARED
    case downloadStopped(InstallFailure)
    case readyToStart
    // Files, a queued start, the saved issue
    case busy(MachineJob) // an export or a duplicate reads its disk
    case diskMissing
    case waitingToStart
    case setupStopped, setupNeedsAttention, setupNeedsPassword
    case restartNeeded(MachineIssue.Reason)
    case needsAttention(MachineIssue.Reason)
    case off(lastUsed: Date?) // lastUsed nil: "Never started."

    enum Control: Equatable {
        case start, show, unlock, cancel, forceStop
        case cancelInstallation // the circle x
        case resume, remove
        case fix(MachineIssue.Fix)
        case none
    }

    var control: Control {
        switch self {
        case .off, .stoppedUnexpectedly, .readyToStart, .setupStopped: return .start
        case .starting, .running, .settingUp, .updatingAdditions, .setupNeedsAttention: return .show
        case .locked: return .unlock
        case .shuttingDown(let overdue): return overdue ? .forceStop : .none
        case .waitingToStart: return .cancel
        case .waitingWiFi, .waitingInternet, .waitingStorage, .waitingOther, .waitingDisk, .downloading, .preparing: return .cancelInstallation
        case .onHold, .downloadStopped: return .resume
        case .openApp, .finishing, .cancelling: return .none
        case .busy: return .none
        case .diskMissing: return .remove
        case .setupNeedsPassword: return .fix(.changeAccountDetails)
        case .restartNeeded: return .fix(.restartNow)
        case .needsAttention(let reason): return MachineIssue(reason).fix.map { .fix($0) } ?? .none
        }
    }
}

/// What is on disk for a row.
struct RowFiles: Equatable {
    var diskPresent = true
    /// The plan still needs the account, and its saved password is gone.
    var setupPasswordMissing = false
}

enum ListRow {
    /// ONE rule from the session, the install queue, the files, a queued start and the saved issue to one row state.
    /// The session part comes from SessionMachine.rowState and the install part from InstallQueue.row; this adds no rule
    /// of theirs. Precedence, strongest first:
    ///  1. the session holds this machine and is not off (live, locked, stopped unexpectedly, or ended while away)
    ///  2. an install runs for it (a queue row that is not `ready`, or an unfinished install record with no row yet)
    ///  3. a job (export, duplicate) holds the disk
    ///  4. the disk is missing
    ///  5. a start waits for the running machine to shut down
    ///  6. a saved issue that is not dismissed, else a failed first-start step, else a lost first-start password
    ///  7. the install is finished and not yet forgotten (`ready`)
    ///  8. off
    static func state(machine: VirtualMachine, core: SessionMachine, gateCovered: Bool, now: TimeInterval,
                      install: InstallRow?, files: RowFiles, startQueued: Bool, job: MachineJob? = nil) -> ListRowState {
        let held = core.machine == machine.id
        let session = core.rowState(for: machine.id, locked: held && gateCovered, now: now)
        // Once the session is over the saved issue says how it ended, and a dismiss clears it.
        if held || session != .stoppedUnexpectedly, let state = sessionState(session) { return state }

        if machine.install != nil || (install != nil && install != .ready) {
            return installState(install ?? .openApp) // a record with no queue row yet: the app has to be open
        }
        if let job { return .busy(job) }
        if !files.diskPresent { return .diskMissing }
        if startQueued { return .waitingToStart }
        if let issue = machine.issue, issue.showing { return issueState(issue.reason) }
        if machine.issue == nil, let plan = machine.firstStart, plan.isOpen { // the ledger shows what the saved issue lost
            if plan.steps.contains(where: { $0.status == .failed }) { return .setupNeedsAttention }
            if files.setupPasswordMissing { return .setupNeedsPassword }
        }
        if install == .ready { return .readyToStart }
        return .off(lastUsed: machine.lastUsed)
    }

    private static func sessionState(_ state: MachineRowState) -> ListRowState? {
        switch state {
        case .off: return nil
        case .starting: return .starting
        case .running: return .running
        case .shuttingDown(let overdue): return .shuttingDown(overdue: overdue)
        case .settingUp: return .settingUp
        case .updatingAdditions: return .updatingAdditions
        case .locked: return .locked
        case .stoppedUnexpectedly: return .stoppedUnexpectedly
        }
    }

    static func installState(_ row: InstallRow) -> ListRowState {
        switch row {
        case .waitingWiFi: return .waitingWiFi
        case .waitingInternet: return .waitingInternet
        case .waitingStorage(let n): return .waitingStorage(shortBy: n)
        case .waitingOther(let id): return .waitingOther(id)
        case .waitingDisk: return .waitingDisk
        case .downloading(let p): return .downloading(percent: p)
        case .onHold(let done, let total): return .onHold(done: done, total: total)
        case .openApp: return .openApp
        case .preparing(let p): return .preparing(percent: p)
        case .finishing: return .finishing
        case .failed(let failure): return failure.kind == .needsNewerApp ? .needsAttention(.needsNewerTuxedo) : .downloadStopped(failure)
        case .ready: return .readyToStart
        case .cancelling: return .cancelling
        }
    }

    static func issueState(_ reason: MachineIssue.Reason) -> ListRowState {
        switch reason {
        case .setupStopped: return .setupStopped
        case .setupNeedsAttention: return .setupNeedsAttention
        case .setupNeedsPassword: return .setupNeedsPassword
        case .restartForSetup, .restartForAdditions: return .restartNeeded(reason)
        case .stoppedByItself: return .stoppedUnexpectedly
        case .noInternet, .stoppedAtStart, .folderUnreadable, .lowStorage, .needsNewerTuxedo, .other: return .needsAttention(reason)
        }
    }
}
