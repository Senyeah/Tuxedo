// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import LocalAuthentication

extension TuxAdditions: FirstStartGuest {
    var agentReady: Bool { state.agentReady }
    var guestReport: AdditionsReport? { state.report }
    var guestVersions: AdditionsVersions? { versions }
    func insertMedia() -> Bool { insert() }
    func sendJob(_ job: AdditionsJob) -> Bool { start(job: job, armTimer: false) } // the runner has its own limit for the first answer
    func cancelJob() { cancel() }
    // Control-U first: a retry must not join text that is still on the line.
    func typeBootstrap() { Sharing.paste("\u{15}" + AdditionsPolicy.bootstrapCommand + "\r", console: true) }
}

struct KeychainSecrets: FirstStartSecrets {
    func read(_ machine: UUID, reason: String, context: AnyObject?, silent: Bool) -> String? {
        FirstBootSecret.read(machine: machine, reason: reason, context: context as? LAContext, silent: silent)
    }
    func exists(_ machine: UUID) -> Bool { FirstBootSecret.exists(machine) }
    func delete(_ machine: UUID) { FirstBootSecret.delete(machine) }
    func write(_ password: String, machine: UUID, protectedByFaceID: Bool) throws {
        try FirstBootSecret.write(password, machine: machine, protectedByFaceID: protectedByFaceID)
    }
}

extension FirstStartSession {
    static func live() -> FirstStartSession {
        var hooks = FirstStartHooks()
        hooks.saveLedger = { id, plan in Machines.shared.updateFirstStart(of: id, plan) }
        hooks.setIssue = { id, reason, detail in FirstStartSession.setSavedIssue(id, reason, detail) }
        hooks.dismissPrompt = { id in Machines.shared.updateAdditions(of: id) { $0.additionsPromptDismissed = true } }
        hooks.keepAwake = { on in if on { UIApplication.shared.isIdleTimerDisabled = true } }
        hooks.context = { SessionAuth.recentContext() }
        hooks.log = { TuxLog.log("firststart", $0) }
        return FirstStartSession(secrets: KeychainSecrets(), hooks: hooks, device: Device.name)
    }

    private static let setupReasons: Set<MachineIssue.Reason> = [.setupStopped, .setupNeedsAttention, .setupNeedsPassword, .restartForSetup]

    /// nil clears only an issue of setup; another problem of the machine stays.
    static func setSavedIssue(_ id: UUID, _ reason: MachineIssue.Reason?, _ detail: String?) {
        if let reason { Machines.shared.setIssue(reason, detail: detail, of: id); return }
        if let issue = Machines.shared.all.first(where: { $0.id == id })?.issue, setupReasons.contains(issue.reason) {
            Machines.shared.clearIssue(of: id)
        }
    }

    // MARK: With no session (the list)

    /// Skip These Steps from the list.
    static func skipSaved(_ id: UUID, secrets: FirstStartSecrets = KeychainSecrets()) {
        guard var plan = Machines.shared.all.first(where: { $0.id == id })?.firstStart else { return }
        plan.skipOpenSteps()
        Machines.shared.updateFirstStart(of: id, plan)
        secrets.delete(id)
        Machines.shared.updateAdditions(of: id) { $0.additionsPromptDismissed = true }
        setSavedIssue(id, nil, nil)
    }

    /// Change Account Details from the list: the plan and the Keychain item change, the next Start runs the steps.
    static func changeSaved(_ id: UUID, userName: String, password: String, secrets: FirstStartSecrets = KeychainSecrets()) -> Bool {
        guard var plan = Machines.shared.all.first(where: { $0.id == id })?.firstStart else { return false }
        do { try secrets.write(password, machine: id, protectedByFaceID: plan.protectedByFaceID) } catch { return false }
        plan.changeAccount(userName: userName)
        Machines.shared.updateFirstStart(of: id, plan)
        setSavedIssue(id, nil, nil)
        return true
    }
}

/// Face ID before a sheet that writes a password.
enum FirstStartAuth {
    static func unlock(_ machine: String) async -> Bool {
        if SessionGate.Check.for(environment: ProcessInfo.processInfo.environment) == .skippedForTest { return true }
        if case .passed = await SessionAuth.check(machine, reason: FirstStartText.unlockReason(machine)) { return true }
        return false
    }
}
