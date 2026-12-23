// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import SwiftUI

/// Feeds StartProgress from the controller (queue, connect) and the session (boot, picture).
@MainActor
final class StartModel: ObservableObject {
    static let shared = StartModel()

    @Published private(set) var progress: StartProgress?
    @Published private(set) var machine: VirtualMachine?
    /// The machine that must shut down first.
    private(set) var other: VirtualMachine?
    private(set) var durations = StartDurations.load()
    /// A Face ID refusal makes the boot time untrue.
    private var refused = false
    private var bag = Set<AnyCancellable>()

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private init() {
        let owner = SessionOwner.shared
        Publishers.Merge4(owner.$core.map { _ in }, owner.$guestDrew.map { _ in }, owner.$error.map { _ in }, owner.$gate.map { _ in })
            .receive(on: DispatchQueue.main) // @Published sends before it stores
            .sink { [weak self] in MainActor.assumeIsolated { self?.sessionChanged() } }
            .store(in: &bag)
    }

    private static func plan() -> (vpn: Bool, opens: StartProgress.OtherApp?) {
        let f = Readiness.shared.facts
        let vpn = f.method == .builtIn && !f.canGrantOwnJIT
        guard !f.launchReady else { return (vpn, nil) }
        switch f.method {
        case .builtIn: return (vpn, vpn && f.hasPairing && f.vpnInstalled && !f.vpnConnected ? .localDevVPN : nil)
        case .stikDebug: return (vpn, .stikDebug)
        case .trollStore: return (vpn, .trollStore)
        case .jailbreak: return (vpn, nil)
        }
    }

    /// A start of `m` from the tap, after `held` when one must stop first. A start that is under way goes on.
    func begin(_ m: VirtualMachine, after held: VirtualMachine? = nil) {
        if progress != nil, machine?.id == m.id, progress?.failure == nil, progress?.over == false {
            if held == nil { change { $0.otherStopped(now: Self.now) } }
            return
        }
        let plan = Self.plan()
        machine = m
        other = held
        refused = false
        progress = StartProgress(waitsForOther: held != nil, vpn: plan.vpn, opens: held == nil ? plan.opens : nil, now: Self.now)
    }

    /// The start is over with no picture: cancelled, or refused. `id` nil: whichever it is.
    func drop(_ id: UUID? = nil) {
        guard id == nil || id == machine?.id, progress != nil else { return }
        withAnimation(.easeOut(duration: 0.35)) { progress = nil }
    }

    func connect(_ phase: ConnectPhase, for id: UUID) {
        guard id == machine?.id else { return }
        change { $0.connect(phase, now: Self.now) }
    }

    func live(for id: UUID) {
        guard id == machine?.id else { return }
        change { $0.live(now: Self.now) }
        sessionChanged()
    }

    /// Reads the facts again and says which app Start will open. True: the note needs a moment on screen.
    func prepare(for id: UUID) async -> Bool {
        await Readiness.shared.refresh(includeVPN: true)
        guard id == machine?.id else { return false }
        let opens = Self.plan().opens
        change { $0.opens = opens }
        return opens != nil
    }

    private func sessionChanged() {
        let owner = SessionOwner.shared
        #if DEBUG
        if fixture { return }
        #endif
        guard let id = machine?.id, progress != nil else { return }
        if owner.gate.phase == .refused { refused = true }
        let mine = owner.core.machine == id
        change { $0.session(mine ? owner.phase : nil, drew: owner.guestDrew, error: owner.error, now: Self.now) }
    }

    private func change(_ body: (inout StartProgress) -> Void) {
        guard var next = progress else { return }
        body(&next)
        guard next != progress else { return }
        if next.finished {
            var times = next.durations
            if refused { times[.boot] = nil }
            durations.add(times)
            durations.save()
            TuxLog.log("start", "picture up; " + times.map { "\($0.key.rawValue) \(String(format: "%.1f", $0.value)) s" }.sorted().joined(separator: ", "))
        }
        if next.over { drop() } else { progress = next }
    }

    #if DEBUG
    /// Screenshot fixtures: a fixed state that no session feeds.
    private var fixture = false

    func debugShow(_ m: VirtualMachine, other: VirtualMachine? = nil, _ p: StartProgress, usual: [StartProgress.Stage: TimeInterval] = [:]) {
        fixture = true
        machine = m
        self.other = other
        durations = StartDurations()
        durations.add(usual)
        durations.add(usual)
        progress = p
    }
    #endif
}
