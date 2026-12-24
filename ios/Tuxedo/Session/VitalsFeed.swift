// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import Combine

/// The last 10 seconds of the machine's processors and memory, for the indicators beside the camera.
/// It reads only while an indicator can be seen, and only the indicators watch it: no sample lays out the session.
@MainActor
final class VitalsFeed: ObservableObject {
    static let shared = VitalsFeed()

    struct Reading {
        var now: TimeInterval = 0
        var processors = LoadHistory()
        var memory = LoadHistory()
        /// nil until the guest's kernel has said.
        var use: GuestMemoryUse?
        /// ProcessInfo.ThermalState.
        var heat = 0
        var cpus = 0
    }

    /// What the text says. It changes less often than the graphs, and only a change makes SwiftUI work.
    struct Figures: Equatable {
        var percent: Int?
        var used: String?
        var total: String?
        var heat = 0
        var cpus = 0

        init() {}
        init(_ r: Reading) {
            percent = r.processors.last.map { Int(($0 * 100).rounded()) }
            used = r.use.map { GuestMemoryUse.gigabytes($0.usedMB) }
            total = r.use.map { GuestMemoryUse.gigabytes($0.totalMB) }
            (heat, cpus) = (r.heat, r.cpus)
        }
    }

    @Published private(set) var figures = Figures()
    /// Every reading, for the graphs' layers.
    let readings = CurrentValueSubject<Reading, Never>(Reading())
    private var reading: Reading {
        get { readings.value }
        set {
            readings.send(newValue)
            let now = Figures(newValue)
            if now != figures { figures = now }
        }
    }
    private var last: (guestMS: [UInt64], at: TimeInterval)?
    private var ticks = 0

    /// Until its task is cancelled.
    func run() async {
        last = nil // the share over the time away is not the load now
        while !Task.isCancelled {
            #if DEBUG
            let before = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            #endif
            sample()
            #if DEBUG
            VitalsDebug.count(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - before)
            #endif
            try? await Task.sleep(for: .seconds(LoadHistory.interval), tolerance: .milliseconds(50))
        }
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        var next = reading
        next.now = now
        next.heat = ProcessInfo.processInfo.thermalState.rawValue
        next.cpus = SessionOwner.shared.grantedCPUs ?? SessionOwner.shared.cpus
        #if DEBUG
        if VitalsDebug.demo {
            VitalsDebug.fill(&next)
            reading = next
            return
        }
        #endif
        guard tux_vm_state() == 1 else {
            last = nil
            if reading.processors.last != nil { reading = Reading() }
            return
        }
        var host = [UInt64](repeating: 0, count: Int(TUX_VM_HOST_N))
        tux_vm_host(&host)
        let guest = Array(host[6..<(6 + min(Int(host[5]), host.count - 6))])
        if let last, let share = GuestLoad.share(from: last.guestMS, to: guest, ms: (now - last.at) * 1000, cpus: next.cpus) {
            next.processors.add(share, at: now)
        }
        last = (guest, now)
        // Once a second: each look asks the guest for its next report.
        if ticks % 2 == 0 {
            var total: UInt64 = 0, available: UInt64 = 0
            next.use = tux_vm_guest_memory(&total, &available) != 0 ? GuestMemoryUse(totalMB: Int(total), availableMB: Int(available)) : nil
        }
        ticks &+= 1
        if let use = next.use { next.memory.add(use.share, at: now) }
        reading = next
    }
}

#if DEBUG
/// Debug builds only: launch environment for screenshots and measurements.
///   TUX_UI_VITALS=1        made-up figures
///   TUX_UI_EAR=POINTS      the room beside the camera is this wide
///   TUX_UI_EAR_DROP=POINTS the indicators are this much lower, over the picture
///   TUX_VITALS_COST=1      the processor time of the samples, into the log each 30 seconds
enum VitalsDebug {
    private static let env = ProcessInfo.processInfo.environment
    static let demo = env["TUX_UI_VITALS"] != nil
    static let ear = env["TUX_UI_EAR"].flatMap(Double.init).map { CGFloat($0) }
    static let drop = CGFloat(env["TUX_UI_EAR_DROP"].flatMap(Double.init) ?? 0)
    private static let cost = env["TUX_VITALS_COST"] != nil
    private static var spent: UInt64 = 0, samples: UInt64 = 0
    @MainActor static var draws = 0

    @MainActor static func count(_ ns: UInt64) {
        guard cost else { return }
        spent += ns
        samples += 1
        guard samples == 60 else { return }
        TuxLog.log("vitals", "\(samples) samples, \(spent / samples / 1000) us each; \(draws) graphs drawn")
        (spent, samples, draws) = (0, 0, 0)
    }

    static func fill(_ r: inout VitalsFeed.Reading) {
        func load(_ t: TimeInterval) -> Double { 0.42 + 0.26 * sin(t * 1.1) + 0.16 * sin(t * 2.7 + 1) }
        if r.processors.points.isEmpty {
            for k in stride(from: 10.5, to: 0, by: -0.5) { r.processors.add(load(r.now - k), at: r.now - k); r.memory.add(0.44 + 0.02 * sin((r.now - k) / 2), at: r.now - k) }
        }
        r.processors.add(load(r.now), at: r.now)
        r.use = GuestMemoryUse(totalMB: 4096, availableMB: Int(4096 * (0.56 - 0.02 * sin(r.now / 2))))
        r.memory.add(r.use!.share, at: r.now)
        r.cpus = 4
    }
}
#endif
