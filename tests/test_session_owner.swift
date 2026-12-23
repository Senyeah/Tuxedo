// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

nonisolated(unsafe) var failures = 0

func check(_ ok: Bool, _ message: String) {
    if !ok {
        failures += 1
        print("FAIL: \(message)")
    }
}

typealias P = SessionPhase
let a = UUID(), b = UUID()

/// The shortest event path from off to each phase, written by hand.
func path(to phase: P) -> [SessionEvent] {
    switch phase {
    case .off: return []
    case .starting: return [.start(a)]
    case .booting: return [.start(a), .booting]
    case .running: return [.start(a), .booting, .guestRan]
    case .firstStartSetup: return [.start(a), .booting, .guestRan, .setupBegan]
    case .updatingAdditions: return [.start(a), .booting, .guestRan, .updateBegan]
    case .shuttingDown: return [.start(a), .booting, .guestRan, .askShutdown(now: 100)]
    case .forceStopped: return [.start(a), .booting, .guestRan, .forceStop]
    case .stopped: return [.start(a), .booting, .guestRan, .engineExited(.error)]
    case .failed: return [.start(a), .bootFailed]
    }
}

func machine(in phase: P) -> SessionMachine {
    var m = SessionMachine()
    for e in path(to: phase) { m.send(e) }
    check(m.phase == phase, "path to \(phase) ends in \(m.phase)")
    return m
}

/// A machine whose screen is away, in a phase that keeps running.
func away(in phase: P) -> SessionMachine {
    var m = machine(in: phase)
    check(m.send(.leaveScreen) == .accepted && m.screenAway, "leave in \(phase)")
    return m
}

/// Every event kind with a sample value, for the sweep.
let events: [(String, SessionEvent)] = [
    ("start same", .start(a)), ("start other", .start(b)), ("cancelStart", .cancelStart),
    ("askShutdown", .askShutdown(now: 200)), ("keepWaiting", .keepWaiting(now: 200)), ("forceStop", .forceStop),
    ("dismiss", .dismiss), ("leave", .leaveScreen), ("return", .returnToScreen),
    ("booting", .booting), ("bootFailed", .bootFailed), ("guestRan", .guestRan),
    ("setupBegan", .setupBegan), ("setupEnded", .setupEnded), ("updateBegan", .updateBegan), ("updateEnded", .updateEnded),
    ("exit shutdown", .engineExited(.shutdown)), ("exit error", .engineExited(.error)),
    ("exit restart", .engineExited(.restart, canStart: true)),
]

enum R { case ok, ignored, refused }

/// The legal table: for each phase, the events that are accepted or ignored. Every other pair is refused.
/// Written by hand from the design, not from the code under test.
func expected(_ phase: P, _ name: String) -> R {
    let live: [P] = [.booting, .running, .firstStartSetup, .updatingAdditions]
    switch name {
    case "start same": return phase == .off || phase == .stopped || phase == .failed ? .ok : .refused
    case "start other": return phase == .off ? .ok : .refused
    case "cancelStart": return phase == .starting ? .ok : .refused
    case "askShutdown": return live.contains(phase) ? .ok : phase == .shuttingDown ? .ignored : .refused
    case "keepWaiting": return phase == .shuttingDown ? .ok : .refused
    case "forceStop": return live.contains(phase) || phase == .shuttingDown ? .ok : phase == .forceStopped ? .ignored : .refused
    case "dismiss": return phase == .stopped || phase == .failed ? .ok : .refused
    case "leave": return phase == .off ? .ignored : .ok
    case "return": return phase == .off ? .refused : .ignored // the sweep starts with the screen present
    case "booting": return phase == .starting ? .ok : .refused
    case "bootFailed": return phase == .starting || phase == .booting ? .ok : .refused
    case "guestRan": return phase == .booting ? .ok : [.running, .firstStartSetup, .updatingAdditions, .shuttingDown].contains(phase) ? .ignored : .refused
    case "setupBegan": return phase == .booting || phase == .running ? .ok : phase == .firstStartSetup ? .ignored : .refused
    case "setupEnded": return phase == .firstStartSetup ? .ok : phase == .running ? .ignored : .refused
    case "updateBegan": return phase == .running ? .ok : phase == .updatingAdditions ? .ignored : .refused
    case "updateEnded": return phase == .updatingAdditions ? .ok : phase == .running ? .ignored : .refused
    case "exit shutdown", "exit error", "exit restart": return live.contains(phase) || phase == .shuttingDown || phase == .forceStopped ? .ok : .refused
    default: fatalError(name)
    }
}

func sweep() {
    for phase in P.allCases {
        for (name, event) in events {
            var m = machine(in: phase)
            let before = m
            let result = m.send(event)
            let want = expected(phase, name)
            switch (result, want) {
            case (.accepted, .ok), (.ignored, .ignored), (.refused, .refused): break
            default: check(false, "\(phase) + \(name): got \(result), want \(want)")
            }
            if want == .refused || want == .ignored {
                // a refusal or a no-op changes nothing
                check(m == before, "\(phase) + \(name): state changed on \(result)")
            }
            check((m.machine == nil) == (m.phase == .off), "\(phase) + \(name): machine and off disagree")
        }
    }
}

func leaveAndReturn() {
    let table: [(P, LeaveEffect)] = [
        (.off, .nothing), (.starting, .cancelStart), (.booting, .keepRunning), (.running, .keepRunning),
        (.firstStartSetup, .keepRunning), (.updatingAdditions, .keepRunning), (.shuttingDown, .keepRunning),
        (.forceStopped, .keepRunning), (.stopped, .closeCard), (.failed, .closeCard),
    ]
    var again = machine(in: .running)
    again.send(.engineExited(.restart, canStart: true))
    check(again.phase == .starting && again.leaveEffect == .keepRunning, "leaving while Linux restarts keeps it")
    check(again.send(.leaveScreen) == .accepted && again.phase == .starting && again.screenAway, "the restart goes on with the screen away")
    var first = SessionMachine()
    first.send(.start(a))
    check(first.leaveEffect == .cancelStart, "leaving a first start cancels it")
    for (phase, effect) in table {
        check(SessionMachine.leave(from: phase) == effect, "leave effect in \(phase)")
        var m = machine(in: phase)
        let result = m.send(.leaveScreen)
        switch effect {
        case .nothing:
            check(result == .ignored && m.phase == .off, "leave in off")
        case .cancelStart, .closeCard:
            check(result == .accepted && m.phase == .off && m.machine == nil, "leave in \(phase) ends the session")
            check(m.send(.returnToScreen) == .refused(.wrongPhase), "nothing to return to after \(phase)")
        case .keepRunning:
            check(result == .accepted && m.phase == phase && m.machine == a && m.screenAway, "leave in \(phase) keeps the session")
            check(m.send(.start(b)) == .refused(.otherMachineNotOff(a)), "a second machine cannot start while \(phase) is away")
            check(m.send(.returnToScreen) == .accepted && !m.screenAway && m.phase == phase, "return in \(phase)")
            check(m.send(.returnToScreen) == .ignored, "return twice in \(phase)")
            check(m.send(.leaveScreen) == .accepted && m.screenAway, "leave again in \(phase)")
        }
    }
}

func cancelStart() {
    var m = machine(in: .starting)
    check(m.send(.cancelStart) == .accepted && m.phase == .off && m.machine == nil, "cancel start")
    check(m.send(.start(b)) == .accepted && m.machine == b, "another machine can start after a cancel")
    // once the engine booted, cancel is gone
    var booted = machine(in: .booting)
    check(booted.send(.cancelStart) == .refused(.wrongPhase) && booted.phase == .booting, "no cancel after boot")
    // a late boot event after a cancel is refused: the boot must not revive a cancelled start
    var late = machine(in: .starting)
    late.send(.cancelStart)
    check(late.send(.booting) == .refused(.wrongPhase) && late.phase == .off, "boot after cancel")
    check(late.send(.bootFailed) == .refused(.wrongPhase), "boot failure after cancel")
    // leaving during the start is a cancel
    var left = machine(in: .starting)
    left.send(.leaveScreen)
    check(left.phase == .off, "leave during start cancels")
}

func shutdownTimeout() {
    var m = machine(in: .shuttingDown) // asked at 100
    check(!m.shutdownOverdue(now: 100) && !m.shutdownOverdue(now: 129.9), "not overdue before 30 s")
    check(m.shutdownOverdue(now: 130) && m.shutdownOverdue(now: 500), "overdue at 30 s")
    check(m.rowState(for: a, locked: false, now: 120) == .shuttingDown(overdue: false), "row before 30 s")
    check(m.rowState(for: a, locked: false, now: 131) == .shuttingDown(overdue: true), "row after 30 s")
    // Keep Waiting starts the wait again
    check(m.send(.keepWaiting(now: 135)) == .accepted, "keep waiting")
    check(!m.shutdownOverdue(now: 164.9) && m.shutdownOverdue(now: 165), "a second 30 s after Keep Waiting")
    // the guest answers late: off, no card
    var late = m
    check(late.send(.engineExited(.shutdown)) == .accepted && late.phase == .off, "late answer ends the session")
    // Force Stop at the choice
    check(m.send(.forceStop) == .accepted && m.phase == .forceStopped, "force stop after the wait")
    check(!m.shutdownOverdue(now: 1000), "no overdue after a force stop")
    check(m.send(.engineExited(.hostStop)) == .accepted && m.phase == .off && m.outcome == nil, "force stop ends with no card")
    // the guest ends in an error while shutting down: a card, not a clean end
    var bad = machine(in: .shuttingDown)
    bad.send(.engineExited(.error))
    check(bad.phase == .stopped && bad.outcome == .error, "error while shutting down shows a card")
    // overdue never reads true outside a shutdown
    check(!machine(in: .running).shutdownOverdue(now: 1e9), "running is never overdue")
}

func engineExitWhileAway() {
    for phase in [P.booting, .running, .firstStartSetup, .updatingAdditions] {
        var m = away(in: phase)
        check(m.send(.engineExited(.error)) == .accepted && m.phase == .off && m.machine == nil, "error exit while away in \(phase)")
        check(m.rowState(for: a, locked: false, now: 0) == .stoppedUnexpectedly, "row says stopped after an exit away in \(phase)")
        check(m.rowState(for: b, locked: false, now: 0) == .off, "another machine's row is off")
        check(m.send(.start(b)) == .accepted, "another machine can start after an exit away in \(phase)")
        check(m.rowState(for: a, locked: false, now: 0) == .stoppedUnexpectedly, "the note stays until a start of that machine")
        m.send(.cancelStart)
        check(m.send(.start(a)) == .accepted && m.rowState(for: a, locked: false, now: 0) == .starting, "starting clears the note")
    }
    var clean = away(in: .running)
    clean.send(.engineExited(.shutdown))
    check(clean.rowState(for: a, locked: false, now: 0) == .off, "a guest's own shutdown leaves the row off")
    var shut = away(in: .shuttingDown) // asked, then the screen left
    check(shut.send(.engineExited(.shutdown)) == .accepted && shut.phase == .off, "asked shutdown ends while away")
    check(shut.rowState(for: a, locked: false, now: 0) == .off, "an asked shutdown is no note")
    // screen present: a card waits
    var here = machine(in: .running)
    here.send(.engineExited(.error))
    check(here.phase == .stopped && here.machine == a, "exit with the screen present shows the card")
    check(here.rowState(for: a, locked: false, now: 0) == .stoppedUnexpectedly, "row with a card")
    // the stopped card restarts its own machine, not another
    check(here.send(.start(b)) == .refused(.otherMachineNotOff(a)), "card blocks another machine")
    check(here.send(.start(a)) == .accepted && here.phase == .starting, "restart from the card")
    // a restart that can start goes straight to starting, with the screen where it was
    var restart = machine(in: .running)
    restart.send(.engineExited(.restart, canStart: true))
    check(restart.phase == .starting && restart.machine == a && restart.outcome == nil, "restart goes to starting")
    var restartAway = away(in: .running)
    restartAway.send(.engineExited(.restart, canStart: true))
    check(restartAway.phase == .starting && restartAway.screenAway && restartAway.endedAway == nil, "restart while away stays away and is no note")
    check(restartAway.send(.cancelStart) == .accepted && restartAway.phase == .off, "a restart can be cancelled before it boots")
    var shutRestart = machine(in: .shuttingDown)
    shutRestart.send(.engineExited(.restart, canStart: true))
    check(shutRestart.phase == .starting, "restart while shutting down")
    // a restart that cannot start shows the card, or is a note when away
    var noStart = machine(in: .running)
    noStart.send(.engineExited(.restart, canStart: false))
    check(noStart.phase == .stopped && noStart.outcome == .restart, "restart that cannot start")
    var forced = machine(in: .forceStopped)
    forced.send(.engineExited(.restart, canStart: true))
    check(forced.phase == .off, "a force stop ends, whatever the outcome")
}

func oneMachine() {
    for phase in P.allCases where phase != .off {
        var m = machine(in: phase)
        let r = m.send(.start(b))
        check(r == .refused(.otherMachineNotOff(a)), "second start in \(phase): \(r)")
        check(m.machine == a && m.phase == phase, "second start changed \(phase)")
    }
    var m = machine(in: .running)
    check(m.send(.start(a)) == .refused(.alreadyActive), "the same machine again is already active")
    // the invariant over random event runs
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<5000 {
        var s = SessionMachine()
        for _ in 0..<40 {
            let e = events.randomElement(using: &rng)!.1
            s.send(e)
            if (s.machine == nil) != (s.phase == .off) { check(false, "invariant broke at \(s.phase)"); return }
            if s.phase == .off && s.screenAway { check(false, "off with the screen away"); return }
            if s.phase.engineLive == false && s.shutdownOverdue(now: 1e9) { check(false, "overdue off the shutdown"); return }
        }
    }
}

func screens() {
    // a screen for the running machine returns to it; one for another machine is blocked and gets no control
    for phase in P.allCases where phase != .off && phase != .forceStopped {
        let m = machine(in: phase)
        check(m.arrival(of: a) == .returnToScreen, "screen of the session's machine in \(phase)")
        check(m.arrival(of: b) == .blocked(running: a), "screen of another machine in \(phase)")
    }
    check(SessionMachine().arrival(of: a) == .start, "no session: start")
    let forced = machine(in: .forceStopped)
    check(forced.arrival(of: a) == .waitForExit && forced.arrival(of: b) == .waitForExit, "force stop: both wait for the exit")
    // a blocked screen leaves the session alone
    let m = away(in: .running)
    check(m.arrival(of: b) == .blocked(running: a) && m.phase == .running && m.screenAway, "arrival changes nothing")
}

func generations() {
    var m = SessionMachine()
    check(m.generation == 0 && !m.isCurrent(0), "no session: nothing is current")
    m.send(.start(a))
    let first = m.generation
    check(m.isCurrent(first), "first start is current")
    m.send(.cancelStart)
    check(!m.isCurrent(first), "a cancelled start is not current")
    m.send(.start(a))
    check(m.generation == first + 1 && !m.isCurrent(first) && m.isCurrent(first + 1), "a new session drops the old answer")
    m.send(.bootFailed)
    m.send(.start(a)) // retry from the card
    check(m.generation == first + 2 && !m.isCurrent(first + 1), "a restart drops the old answer")
}

func readout() {
    var r = EngineReadout()
    r.state = 2; r.userCode = true; r.cpusOn = 4; r.blocksPerSecond = 9; r.framesOut = 1; r.framesIn = 2
    check(r != EngineReadout() && EngineReadout().state == 0 && !EngineReadout().userCode && EngineReadout().cpusOn == 0, "readout starts clean")
    r = EngineReadout()
    check(r == EngineReadout(), "reset readout")
}

func rows() {
    func row(_ phase: P, locked: Bool = false) -> MachineRowState { machine(in: phase).rowState(for: a, locked: locked, now: 101) }
    check(row(.off) == .off, "row off")
    check(row(.starting) == .starting && row(.booting) == .starting, "row starting")
    check(row(.running) == .running, "row running")
    check(row(.firstStartSetup) == .settingUp, "row setting up")
    check(row(.updatingAdditions) == .updatingAdditions, "row updating")
    check(row(.shuttingDown) == .shuttingDown(overdue: false) && row(.forceStopped) == .shuttingDown(overdue: false), "row shutting down")
    check(row(.stopped) == .stoppedUnexpectedly && row(.failed) == .stoppedUnexpectedly, "row stopped")
    for phase in [P.starting, .booting, .running, .firstStartSetup, .updatingAdditions] {
        check(row(phase, locked: true) == .locked, "gate shows locked in \(phase)")
    }
    check(row(.shuttingDown, locked: true) == .shuttingDown(overdue: false), "a shutdown shows its own state under the gate")
    // only the session's machine has a row state
    check(machine(in: .running).rowState(for: b, locked: false, now: 0) == .off, "other machine's row is off while one runs")
}

func restartAndBoot() {
    var m = machine(in: .failed)
    check(m.send(.start(a)) == .accepted && m.phase == .starting, "retry after a failed start")
    check(m.send(.bootFailed) == .accepted && m.send(.dismiss) == .accepted && m.phase == .off, "dismiss a failed start")
    var s = machine(in: .firstStartSetup)
    check(s.send(.askShutdown(now: 5)) == .accepted && s.phase == .shuttingDown, "shutdown from setup")
    check(s.send(.setupEnded) == .refused(.wrongPhase), "setup end during shutdown")
    check(s.send(.setupBegan) == .refused(.wrongPhase), "setup begin during shutdown")
    var u = machine(in: .updatingAdditions)
    check(u.send(.setupBegan) == .refused(.wrongPhase), "setup while updating")
    check(u.send(.updateEnded) == .accepted && u.phase == .running, "update ends")
}

@main
struct SessionOwnerTests {
    static func main() {
        sweep()
        leaveAndReturn()
        cancelStart()
        shutdownTimeout()
        engineExitWhileAway()
        oneMachine()
        rows()
        screens()
        generations()
        readout()
        restartAndBoot()
        if failures > 0 {
            print("session owner: \(failures) failed")
            exit(1)
        }
        print("session owner: ok (\(P.allCases.count * events.count) phase and event pairs swept)")
    }
}
