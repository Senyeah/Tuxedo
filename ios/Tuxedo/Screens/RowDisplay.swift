// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What one machine row shows for a state (SHARED 3.1). Pure: the state and a name lookup in, text and a control out.
struct RowDisplay: Equatable {
    enum Tone { case plain, good, warn }

    var text: String
    var symbol: String?
    var tone = Tone.plain
    var spinner = false
    var progress: Double?
    var control: ListRowState.Control
    var controlLabel: String?
    var voice: String
    /// A saved reason can be longer than one line.
    var twoLines = false

    /// `nameOf` gives the name of another machine for a waiting row.
    init(_ state: ListRowState, offLine: String = "Linux", issue: MachineIssue? = nil, nameOf: (UUID) -> String? = { _ in nil }, waitingFor: String? = nil) {
        control = state.control
        switch state {
        case .off: text = offLine
        case .starting: text = "Starting"; spinner = true
        case .running: text = "Running"; symbol = "circle.fill"; tone = .good
        case .shuttingDown(let overdue):
            text = overdue ? "Linux has not answered" : "Shutting down"
            spinner = !overdue
            if overdue { symbol = "exclamationmark.triangle.fill"; tone = .warn }
        case .settingUp: text = "Setting up"; spinner = true
        case .updatingAdditions: text = "Updating Tuxedo Additions"; spinner = true
        case .locked: text = "Locked"; symbol = "lock.fill"; tone = .warn
        case .stoppedUnexpectedly: text = "Stopped unexpectedly"; symbol = "exclamationmark.triangle.fill"; tone = .warn
        case .waitingWiFi: text = "Waiting for Wi-Fi"
        case .waitingInternet: text = "Waiting for the internet"
        case .waitingStorage: text = "Waiting for storage space"
        case .waitingOther(let id): text = nameOf(id).map { "Waiting for “\($0)”" } ?? "Waiting for another install"
        case .waitingDisk: text = "Waiting to prepare the disk"
        case .downloading(let p): text = "Downloading \(p)%"; progress = Double(p) / 100
        case .onHold(let done, let total): text = "On hold, \(MachineSize.pair(done, of: total))"
        case .openApp: text = "Open Tuxedo to continue"
        case .preparing(let p): text = "Preparing the disk \(p)%"; progress = Double(p) / 100
        case .finishing: text = "Finishing"; spinner = true
        case .cancelling: text = "Cancelling"; spinner = true
        case .downloadStopped: text = "Download stopped"; symbol = "exclamationmark.triangle.fill"; tone = .warn
        case .readyToStart: text = "Ready to start"
        case .busy(let job): text = job == .exporting ? "Exporting" : "Duplicating"; spinner = true
        case .diskMissing: text = "The disk file is missing"; symbol = "exclamationmark.triangle.fill"; tone = .warn
        case .waitingToStart: text = waitingFor.map(MachineText.starts(after:)) ?? "Waiting to start"
        case .setupStopped, .setupNeedsAttention, .setupNeedsPassword, .restartNeeded, .needsAttention:
            let reason: MachineIssue.Reason
            switch state {
            case .setupStopped: reason = .setupStopped
            case .setupNeedsAttention: reason = .setupNeedsAttention
            case .setupNeedsPassword: reason = .setupNeedsPassword
            case .restartNeeded(let r), .needsAttention(let r): reason = r
            default: reason = .other
            }
            text = MachineText.reason(reason, detail: issue?.detail)
            twoLines = true
            if case .restartNeeded = state {} else { symbol = "exclamationmark.triangle.fill"; tone = .warn }
        }
        switch control {
        case .start: controlLabel = "Start"
        case .show: controlLabel = "Show"
        case .unlock: controlLabel = "Unlock"
        case .cancel: controlLabel = "Cancel"
        case .forceStop: controlLabel = "Force Stop"
        case .cancelInstallation: controlLabel = "Cancel Installation"
        case .resume: controlLabel = "Resume"
        case .remove: controlLabel = "Remove"
        case .fix(let fix): controlLabel = MachineText.fixLabel(fix)
        case .none: controlLabel = nil
        }
        voice = text
    }

    /// The tint for the symbol: meaning only (green running, amber attention).
    var color: Color {
        switch tone {
        case .plain: return .secondary
        case .good: return .green
        case .warn: return .orange
        }
    }

    /// Status words stay primary or secondary: colour on green and amber text fails contrast.
    var textStyle: Color { tone == .warn ? .primary : .secondary }

    /// A control that needs its own line under the text (2-control-centre row layout).
    var longControl: Bool { !isCircleX && (controlLabel?.count ?? 0) > 8 }

    /// The circle x of an install row has no words.
    var isCircleX: Bool { control == .cancelInstallation }
}

extension ListRowState {
    /// A machine that runs, starts or stops holds the one session.
    var holdsSession: Bool {
        switch self {
        case .starting, .running, .shuttingDown, .settingUp, .updatingAdditions, .locked, .stoppedUnexpectedly: return true
        default: return false
        }
    }

    var isInstall: Bool {
        switch self {
        case .waitingWiFi, .waitingInternet, .waitingStorage, .waitingOther, .waitingDisk, .downloading, .onHold, .openApp,
             .preparing, .finishing, .cancelling, .downloadStopped: return true
        default: return false
        }
    }

    /// Power key and Force Stop make sense.
    var canShutDown: Bool { self == .running || self == .settingUp || self == .updatingAdditions }
}
