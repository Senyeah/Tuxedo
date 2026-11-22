// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Tries every temperature source the phone might give this app (Native/tux-thermal.c), logs what each gave or why
/// it failed, and passes the real degrees to the guest. Levels alone never become degrees.
final class ThermalProbe {
    static let shared = ThermalProbe()

    private let queue = DispatchQueue(label: "nz.jackgreenhill.tuxedo.thermal", qos: .utility)
    private var hold = TuxThermalHold()

    private init() { tux_thermal_hold_init(&hold) }

    /// Before boot: the guest's tree lists a sensor only if it has a value now. Blocks for the probe (well under a second).
    func sampleNow(reason: String) {
        queue.sync { sample(reason: reason) }
    }

    /// While the session runs, off the main thread.
    func sampleLater() {
        queue.async { [self] in sample(reason: "tick") }
    }

    private func sample(reason: String) {
        var report = TuxThermalReport()
        tux_thermal_probe(&report)
        var line = [CChar](repeating: 0, count: 8192)
        tux_thermal_format(&report, &line, line.count)
        var fresh = [Int32](repeating: Int32.min, count: 3)
        tux_thermal_pick(&report, &fresh)
        var held = [Int32](repeating: Int32.min, count: 3)
        tux_thermal_hold(&hold, fresh, &held)
        for i in 0..<3 { tux_vm_set_temperature(Int32(i), held[i]) }
        let sent = zip(["battery", "soc", "skin"], held).map { name, v in
            v == Int32.min ? "\(name) none" : "\(name) " + String(format: "%.2f C", Double(v) / 100)
        }
        TuxLog.log("thermal", "\(reason): ProcessInfo \(Self.name(ProcessInfo.processInfo.thermalState)) | \(String(cString: line)) | to the guest: \(sent.joined(separator: ", "))")
    }

    private static func name(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown(\(s.rawValue))"
        }
    }
}
