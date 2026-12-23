// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where the one session is. Pure rules: SessionOwner feeds it the engine's and the person's events.
enum SessionPhase: Equatable, CaseIterable {
    case off
    case starting          // before the engine boots: Face ID, memory, screen size. Nothing ran yet.
    case booting           // the boot call ran; the guest has not run user code
    case running
    case firstStartSetup   // the Tuxedo Additions account setup is open
    case updatingAdditions // a Tuxedo Additions job runs on a set-up guest
    case shuttingDown      // the power key was pressed
    case forceStopped      // tux_vm_stop was called; the engine is not at state 2 yet
    case stopped           // the engine stopped and the person did not ask: a card waits
    case failed            // the boot did not happen: a card waits

    /// The engine holds a guest.
    var engineLive: Bool {
        switch self {
        case .booting, .running, .firstStartSetup, .updatingAdditions, .shuttingDown, .forceStopped: return true
        case .off, .starting, .stopped, .failed: return false
        }
    }

    /// The guest can be asked to shut down.
    var canAskShutdown: Bool {
        switch self {
        case .booting, .running, .firstStartSetup, .updatingAdditions: return true
        default: return false
        }
    }
}

/// How the engine ended (tux_vm_exit_outcome).
enum StopOutcome: Equatable {
    case shutdown, restart, hostStop, error
}

enum SessionEvent: Equatable {
    // The person
    case start(UUID)
    case cancelStart
    case askShutdown(now: TimeInterval)
    case keepWaiting(now: TimeInterval)
    case forceStop
    case dismiss // the stopped or failed card is closed
    case leaveScreen
    case returnToScreen
    // The engine and the owner
    case booting
    case bootFailed
    case guestRan
    case setupBegan, setupEnded
    case updateBegan, updateEnded
    /// canStart: the engine can boot again (tux_vm_can_start). A restart that can start goes straight to starting, with no card.
    case engineExited(StopOutcome, canStart: Bool = false)
}

enum SessionRefusal: Equatable {
    case otherMachineNotOff(UUID) // one machine at most is not off
    case alreadyActive            // the same machine, already on its way
    case wrongPhase
}

enum SessionResult: Equatable {
    case accepted
    case ignored // legal and harmless: nothing changes
    case refused(SessionRefusal)
}

/// What a screen for machine `id` finds when it appears.
enum Arrival: Equatable {
    case start                  // no session: this screen starts one
    case returnToScreen         // the session is this machine's
    case waitForExit            // the engine is being force stopped: start when it is off
    case blocked(running: UUID) // another machine is not off: this screen may show no guest and take no input
}

/// What the engine reports, as the details and the cards read it.
struct EngineReadout: Equatable {
    var state: Int32 = 0
    var userCode = false
    var cpusOn: Int32 = 0
    var blocksPerSecond: Double = 0
    var framesOut: UInt64 = 0
    var framesIn: UInt64 = 0
}

/// What leaving the screen does in a phase.
enum LeaveEffect: Equatable {
    case nothing
    case cancelStart // nothing ran: the session ends
    case keepRunning // the owner goes on; the screen can come back
    case closeCard   // a stopped or failed card: the session ends
}

/// The machine row's state (SHARED 3.1), for the states the owner knows.
enum MachineRowState: Equatable {
    case off
    case starting
    case running
    case shuttingDown(overdue: Bool)
    case settingUp
    case updatingAdditions
    case locked
    case stoppedUnexpectedly
}

struct SessionMachine: Equatable {
    /// How long the guest has to answer the power key before the person gets a choice.
    static let shutdownWait: TimeInterval = 30

    private(set) var machine: UUID?
    private(set) var phase = SessionPhase.off
    private(set) var outcome: StopOutcome?
    private(set) var screenAway = false
    /// Counts every start and restart: a late answer from an earlier one is dropped (isCurrent).
    private(set) var generation = 0
    /// The last machine that stopped on its own while the screen was away: no card waits, the list says so.
    private(set) var endedAway: (machine: UUID, outcome: StopOutcome)?
    private var waitingSince: TimeInterval?
    /// Linux restarts: this start is not the person's, so leaving does not cancel it.
    private var restarting = false

    static func == (a: SessionMachine, b: SessionMachine) -> Bool {
        a.machine == b.machine && a.generation == b.generation && a.phase == b.phase && a.outcome == b.outcome && a.screenAway == b.screenAway
            && a.waitingSince == b.waitingSince && a.endedAway?.machine == b.endedAway?.machine && a.endedAway?.outcome == b.endedAway?.outcome
    }

    var leaveEffect: LeaveEffect { restarting && phase == .starting ? .keepRunning : Self.leave(from: phase) }

    static func leave(from phase: SessionPhase) -> LeaveEffect {
        switch phase {
        case .off: return .nothing
        case .starting: return .cancelStart
        case .booting, .running, .firstStartSetup, .updatingAdditions, .shuttingDown, .forceStopped: return .keepRunning
        case .stopped, .failed: return .closeCard
        }
    }

    func isCurrent(_ generation: Int) -> Bool { generation == self.generation && phase != .off }

    func arrival(of id: UUID) -> Arrival {
        guard let machine else { return .start }
        if phase == .forceStopped { return .waitForExit }
        return machine == id ? .returnToScreen : .blocked(running: machine)
    }

    func shutdownOverdue(now: TimeInterval) -> Bool {
        guard phase == .shuttingDown, let waitingSince else { return false }
        return now - waitingSince >= Self.shutdownWait
    }

    /// locked: the Face ID gate covers the guest.
    func rowState(for id: UUID, locked: Bool, now: TimeInterval) -> MachineRowState {
        guard id == machine else {
            guard let ended = endedAway, ended.machine == id, ended.outcome != .shutdown else { return .off }
            return .stoppedUnexpectedly
        }
        switch phase {
        case .off: return .off
        case .starting, .booting: return locked ? .locked : .starting
        case .running: return locked ? .locked : .running
        case .firstStartSetup: return locked ? .locked : .settingUp
        case .updatingAdditions: return locked ? .locked : .updatingAdditions
        case .shuttingDown: return .shuttingDown(overdue: shutdownOverdue(now: now))
        case .forceStopped: return .shuttingDown(overdue: false)
        case .stopped: return outcome == .shutdown ? .off : .stoppedUnexpectedly
        case .failed: return .stoppedUnexpectedly
        }
    }

    @discardableResult
    mutating func send(_ event: SessionEvent) -> SessionResult {
        switch event {
        case .start(let id):
            switch phase {
            case .off:
                begin(id)
                return .accepted
            case .stopped, .failed:
                guard id == machine else { return .refused(.otherMachineNotOff(machine ?? id)) }
                begin(id) // a restart: the card is replaced
                return .accepted
            default:
                guard id == machine else { return .refused(.otherMachineNotOff(machine ?? id)) }
                return .refused(.alreadyActive)
            }
        case .cancelStart:
            guard phase == .starting else { return .refused(.wrongPhase) }
            clear()
            return .accepted
        case .askShutdown(let now):
            switch phase {
            case .booting, .running, .firstStartSetup, .updatingAdditions:
                phase = .shuttingDown
                waitingSince = now
                return .accepted
            case .shuttingDown: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .keepWaiting(let now):
            guard phase == .shuttingDown else { return .refused(.wrongPhase) }
            waitingSince = now
            return .accepted
        case .forceStop:
            switch phase {
            case .booting, .running, .firstStartSetup, .updatingAdditions, .shuttingDown:
                phase = .forceStopped
                waitingSince = nil
                return .accepted
            case .forceStopped: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .dismiss:
            guard phase == .stopped || phase == .failed else { return .refused(.wrongPhase) }
            clear()
            return .accepted
        case .leaveScreen:
            switch leaveEffect {
            case .nothing: return .ignored
            case .cancelStart, .closeCard:
                clear()
                return .accepted
            case .keepRunning:
                screenAway = true
                return .accepted
            }
        case .returnToScreen:
            guard phase != .off else { return .refused(.wrongPhase) }
            guard screenAway else { return .ignored }
            screenAway = false
            return .accepted
        case .booting:
            guard phase == .starting else { return .refused(.wrongPhase) }
            phase = .booting
            return .accepted
        case .bootFailed:
            guard phase == .starting || phase == .booting else { return .refused(.wrongPhase) }
            phase = .failed
            return .accepted
        case .guestRan:
            switch phase {
            case .booting:
                phase = .running
                return .accepted
            case .running, .firstStartSetup, .updatingAdditions, .shuttingDown: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .setupBegan:
            switch phase {
            case .booting, .running:
                phase = .firstStartSetup
                return .accepted
            case .firstStartSetup: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .setupEnded:
            switch phase {
            case .firstStartSetup:
                phase = .running
                return .accepted
            case .running: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .updateBegan:
            switch phase {
            case .running:
                phase = .updatingAdditions
                return .accepted
            case .updatingAdditions: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .updateEnded:
            switch phase {
            case .updatingAdditions:
                phase = .running
                return .accepted
            case .running: return .ignored
            default: return .refused(.wrongPhase)
            }
        case .engineExited(let result, let canStart):
            switch phase {
            case .booting, .running, .firstStartSetup, .updatingAdditions:
                if result == .restart && canStart { restartInPlace() } else { stopped(result) }
                return .accepted
            case .shuttingDown:
                if result == .restart && canStart { restartInPlace() }
                else if result == .shutdown { clear() } // asked, and it did: no card
                else { stopped(result) }
                return .accepted
            case .forceStopped:
                clear() // the person asked
                return .accepted
            default: return .refused(.wrongPhase)
            }
        }
    }

    private mutating func begin(_ id: UUID) {
        if endedAway?.machine == id { endedAway = nil }
        machine = id
        generation += 1
        phase = .starting
        restarting = false
        outcome = nil
        screenAway = false
        waitingSince = nil
    }

    private mutating func restartInPlace() {
        phase = .starting // the screen, if away, stays away
        restarting = true
        outcome = nil
        waitingSince = nil
    }

    private mutating func stopped(_ result: StopOutcome) {
        if screenAway, let machine { // nobody sees a card: the session ends and the list says it
            endedAway = (machine, result)
            clear()
            return
        }
        phase = .stopped
        outcome = result
        waitingSince = nil
    }

    private mutating func clear() {
        machine = nil
        phase = .off
        outcome = nil
        screenAway = false
        waitingSince = nil
    }
}
