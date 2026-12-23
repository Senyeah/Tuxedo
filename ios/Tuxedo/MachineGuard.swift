// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

extension VirtualMachine {
    /// The guest says its account is not set up and the person has not chosen Not now, or a setup issue is open.
    var firstStartPending: Bool {
        if install != nil { return false }
        if let issue, issue.showing, issue.setupOpen { return true }
        guard additionsPromptDismissed != true, let caps = additionsReport?.caps, !caps.legacy else { return false }
        return caps.account?.configured == false
    }
}

/// A job of this app that holds a machine's disk.
enum MachineJob: Equatable { case exporting, duplicating }

/// Remove, Export and Duplicate work on a machine that nothing else holds. One rule for the three; mayStart is the fourth.
enum MachineGuard {
    enum Operation: Equatable { case remove, export, duplicate }

    enum Refusal: Error, Equatable {
        case installing
        case sessionNotOff
        case firstStartPending
        /// An export, a duplicate or an import of this machine runs.
        case busy
    }

    /// May this machine start now? A job that reads its disk, or an unfinished install, says no.
    static func mayStart(_ machine: VirtualMachine, job: MachineJob?) -> Refusal? {
        if machine.install != nil { return .installing }
        return job == nil ? nil : .busy
    }

    /// `session`: the session phase of THIS machine (`.off` when the session holds another machine or none).
    static func refusal(for machine: VirtualMachine, session: SessionPhase, jobRunning: Bool = false, operation: Operation) -> Refusal? {
        if machine.install != nil { return .installing }
        if session != .off { return .sessionNotOff }
        if jobRunning { return .busy }
        // Remove is always possible for a machine that is off: a setup that cannot finish must not lock the machine in.
        if operation != .remove, machine.firstStartPending { return .firstStartPending }
        return nil
    }
}

/// Configuration: what a person can change (SHARED 3.8, 2-control-centre 3.16).
enum ConfigPolicy {
    enum Item: CaseIterable {
        case name, memory, processors, graphicsAcceleration, videoDecode, videoEncode, screenChoice, disk
        case sharedFolders, portForwards, controlLinuxWith, onClose, requireFaceID
    }

    enum Availability: Equatable {
        case editable
        case locked      // "Shut down this machine to change this."
        case unreachable // the screen is not offered
    }

    struct Context: Equatable {
        /// The session phase of this machine (`.off` when the session holds another machine or none).
        var session: SessionPhase = .off
        var installing = false
        var diskMissing = false
        var isPad = false
    }

    /// A disk cannot change under the guest. Memory, processors and graphics save at once and apply at the next start.
    static func lockedWhileNotOff(_ item: Item, isPad: Bool) -> Bool {
        switch item {
        case .disk: return true
        case .screenChoice: return isPad // a phone's choices apply at once
        case .name, .memory, .processors, .graphicsAcceleration, .videoDecode, .videoEncode, .sharedFolders, .portForwards,
             .controlLinuxWith, .onClose, .requireFaceID: return false
        }
    }

    static func availability(_ item: Item, _ context: Context) -> Availability {
        if context.installing { return .unreachable }
        if context.diskMissing { return item == .name ? .editable : .unreachable } // only Name is editable
        if context.session != .off, lockedWhileNotOff(item, isPad: context.isPad) { return .locked }
        return .editable
    }

    /// The footer under a locked section and the top "Shut Down…" row show when anything is locked.
    static func anyLocked(_ context: Context) -> Bool {
        !context.installing && !context.diskMissing && context.session != .off
    }

    /// This machine's phase: the session's, when the session holds it.
    static func phase(of id: UUID, in core: SessionMachine) -> SessionPhase { core.machine == id ? core.phase : .off }
}

/// The jobs that hold machines. A cancel clears the hold at once; a late finish of a cancelled job is told so.
struct JobBoard: Equatable {
    private(set) var jobs: [UUID: MachineJob] = [:]
    private var tokens: [UUID: [UUID]] = [:]

    /// Holds these machines; the token names the job.
    mutating func begin(_ machines: [UUID], _ job: MachineJob) -> UUID {
        let token = UUID()
        for id in machines { jobs[id] = job }
        tokens[token] = machines
        return token
    }

    func isLive(_ token: UUID) -> Bool { tokens[token] != nil }

    /// True when the job was still live (its result counts); false after a cancel.
    @discardableResult
    mutating func end(_ token: UUID) -> Bool {
        guard let machines = tokens.removeValue(forKey: token) else { return false }
        for id in machines { jobs[id] = nil }
        return true
    }
}
