// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// MachineGuard: Remove, Export and Duplicate refuse a machine with a pending first-start setup, a live install or a
// session that is not off, by one rule. ConfigPolicy: which settings lock while the machine is not off.
@main
struct MachineGuardTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static func whole() -> VirtualMachine { VirtualMachine(name: "Work", ramMB: 2048, diskBytes: 1) }

    static func unconfigured(legacy: Bool = false) -> AdditionsReport {
        var caps = AdditionsCaps()
        caps.legacy = legacy
        caps.account = AdditionsAccount(name: "tux", exists: true, configured: false)
        return AdditionsReport(n: 1, agent: "1.11.0", protocolVersion: 1, caps: caps)
    }

    static func main() {
        pending()
        refusals()
        jobs()
        config()
        if failures > 0 { exit(1) }
        print("machine guard: ok")
    }

    static func pending() {
        var m = whole()
        check("a machine with no report is not pending", !m.firstStartPending)
        m.additionsReport = unconfigured()
        check("an account that is not set up is pending", m.firstStartPending)
        m.additionsPromptDismissed = true
        check("Not now ends the wait", !m.firstStartPending)
        m.additionsPromptDismissed = nil
        m.additionsReport = unconfigured(legacy: true)
        check("a legacy guest has no first-start setup", !m.firstStartPending)
        var configured = AdditionsReport(caps: AdditionsCaps())
        configured.caps.account = AdditionsAccount(name: "tux", exists: true, configured: true)
        m.additionsReport = configured
        check("a configured account is not pending", !m.firstStartPending)
        configured.caps.account = nil
        m.additionsReport = configured
        check("a guest that cannot say is not pending", !m.firstStartPending)
        m.additionsReport = nil
        for reason in [MachineIssue.Reason.setupStopped, .setupNeedsAttention, .setupNeedsPassword, .noInternet] {
            m.issue = MachineIssue(reason)
            check("a setup issue is pending: \(reason)", m.firstStartPending)
        }
        m.issue?.dismissed = true
        check("a dismissed setup issue is not", !m.firstStartPending)
        m.issue = MachineIssue(.lowStorage)
        check("another issue is not", !m.firstStartPending)
        var installing = whole()
        installing.install = InstallState(image: InstallImage(id: "d", name: "D", version: "1", kind: "linux", diskURL: URL(string: "https://x/d")!, diskBytes: 1,
            diskSHA256: "", unpackedBytes: 1, logicalBytes: 1, firmwareURL: URL(string: "https://x/f")!, firmwareBytes: 1, firmwareSHA256: ""))
        installing.additionsReport = unconfigured()
        check("an install is not pending setup (it is installing)", !installing.firstStartPending)
    }

    static func refusals() {
        typealias G = MachineGuard
        for op in [G.Operation.remove, .export, .duplicate] {
            check("a whole machine, session off: allowed (\(op))", G.refusal(for: whole(), session: .off, operation: op) == nil)
            for phase in SessionPhase.allCases where phase != .off {
                check("session \(phase): refused (\(op))", G.refusal(for: whole(), session: phase, operation: op) == .sessionNotOff)
            }
            var pendingSetup = whole()
            pendingSetup.additionsReport = unconfigured()
            // Remove must work for a machine whose setup cannot finish; a copy of it must not be made.
            check("pending setup: \(op == .remove ? "allowed" : "refused") (\(op))",
                  G.refusal(for: pendingSetup, session: .off, operation: op) == (op == .remove ? nil : .firstStartPending))
            check("a job on the machine: refused (\(op))", G.refusal(for: whole(), session: .off, jobRunning: true, operation: op) == .busy)
        }
        var installing = whole()
        installing.install = InstallState(image: InstallImage(id: "d", name: "D", version: "1", kind: "linux", diskURL: URL(string: "https://x/d")!, diskBytes: 1,
            diskSHA256: "", unpackedBytes: 1, logicalBytes: 1, firmwareURL: URL(string: "https://x/f")!, firmwareBytes: 1, firmwareSHA256: ""))
        for phase in SessionPhase.allCases {
            check("an install is refused first, in any phase: \(phase)", G.refusal(for: installing, session: phase, jobRunning: true, operation: .remove) == .installing)
        }
        // order when several hold: install, session, job, setup
        var setup = whole()
        setup.additionsReport = unconfigured()
        check("session before job", G.refusal(for: setup, session: .running, jobRunning: true, operation: .export) == .sessionNotOff)
        check("job before setup", G.refusal(for: setup, session: .off, jobRunning: true, operation: .export) == .busy)
        // may it start
        check("a whole machine may start", G.mayStart(whole(), job: nil) == nil)
        check("not while a job reads its disk", G.mayStart(whole(), job: .exporting) == .busy && G.mayStart(whole(), job: .duplicating) == .busy)
        check("not while it installs", G.mayStart(installing, job: nil) == .installing)
        var pendingStart = whole()
        pendingStart.additionsReport = unconfigured()
        check("a machine with a pending setup may start (that is how it ends)", G.mayStart(pendingStart, job: nil) == nil)
        // the session of THIS machine
        var core = SessionMachine()
        let me = UUID(), other = UUID()
        core.send(.start(other))
        check("another machine's session is not this machine's", ConfigPolicy.phase(of: me, in: core) == .off && ConfigPolicy.phase(of: other, in: core) == .starting)
    }

    static func jobs() {
        var board = JobBoard()
        let a = UUID(), b = UUID(), c = UUID()
        let export = board.begin([a], .exporting)
        check("an export holds its machine", board.jobs[a] == .exporting && board.isLive(export))
        let dup = board.begin([b, c], .duplicating)
        check("a duplicate holds both ids", board.jobs[b] == .duplicating && board.jobs[c] == .duplicating)
        check("a cancel clears the hold at once", board.end(export) && board.jobs[a] == nil && !board.isLive(export))
        check("the other job is untouched", board.jobs[b] == .duplicating)
        check("a late finish of the cancelled export is told so", !board.end(export))
        // a new job on the same machine after a cancel is not cleared by the old job's late finish
        let again = board.begin([a], .exporting)
        check("the old token does not clear the new job", !board.end(export) && board.jobs[a] == .exporting && board.isLive(again))
        check("a normal finish counts", board.end(dup) && board.jobs[b] == nil && board.jobs[c] == nil)
        check("and the new job ends", board.end(again) && board.jobs.isEmpty)
        check("it may start once the job is gone", MachineGuard.mayStart(whole(), job: board.jobs[a]) == nil)
    }

    static func config() {
        typealias C = ConfigPolicy
        let locked: Set<C.Item> = [.disk]
        let free: Set<C.Item> = [.name, .memory, .processors, .graphicsAcceleration, .videoDecode, .videoEncode, .sharedFolders,
                                 .portForwards, .controlLinuxWith, .onClose, .requireFaceID]
        check("every item is sorted", locked.union(free).union([.screenChoice]) == Set(C.Item.allCases))
        for phase in SessionPhase.allCases {
            for pad in [false, true] {
                let ctx = C.Context(session: phase, isPad: pad)
                for item in C.Item.allCases {
                    var expected = C.Availability.editable
                    if phase != .off && (locked.contains(item) || (item == .screenChoice && pad)) { expected = .locked }
                    check("\(item), \(phase), pad \(pad)", C.availability(item, ctx) == expected)
                }
                check("anyLocked, \(phase)", C.anyLocked(ctx) == (phase != .off))
            }
        }
        // the phone's screen choices apply at once; the iPad's lock
        check("screen choice: phone editable while running", C.availability(.screenChoice, .init(session: .running, isPad: false)) == .editable)
        check("screen choice: iPad locked while running", C.availability(.screenChoice, .init(session: .running, isPad: true)) == .locked)
        // installing: the screen is not reachable; disk missing: only Name
        for item in C.Item.allCases {
            check("installing: \(item) unreachable", C.availability(item, .init(installing: true)) == .unreachable)
            check("disk missing: \(item)", C.availability(item, .init(diskMissing: true)) == (item == .name ? .editable : .unreachable))
        }
        check("nothing to lock for an install or a missing disk", !C.anyLocked(.init(session: .running, installing: true)) && !C.anyLocked(.init(session: .running, diskMissing: true)))
    }
}
