// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import Foundation

/// Screenshots of the machine page, with the made-up rows of MachinesDebug:
///   TUX_UI_PAGE=hardware|folders|network|screen|protection|additions   push that row's page
///   TUX_UI_SHEET=1   the page as a sheet, as over the picture
///   TUX_UI_PENDING=1   a running machine that started with other memory
enum MachinePageDebug {
    private static var env: [String: String] { ProcessInfo.processInfo.environment }
    private static var routed = false

    static func takeRoute() -> MachineRoute? {
        guard !routed, let route = env["TUX_UI_PAGE"].flatMap(MachineRoute.init(rawValue:)) else { return nil }
        routed = true
        return route
    }

    static var sheet: Bool { env["TUX_UI_SHEET"] != nil }

    private static var fixtures: Bool { env["TUX_UI_ROWS"] != nil }

    static var vitals: Vitals? {
        fixtures ? Vitals(cpuPercent: 96, cores: [0.46, 0.38, 0.12, 0.09], usedMB: 5018, freeMB: 3174,
                          packetsInPerSecond: 120, packetsOutPerSecond: 40, heat: 1) : nil
    }

    static var started: Date? { fixtures ? Date(timeIntervalSinceNow: -(2 * 3600 + 14 * 60)) : nil }

    static func started(of id: UUID) -> VirtualMachine? {
        guard env["TUX_UI_PENDING"] != nil, var m = MachinesDebug.entries()?.first(where: { $0.id == id })?.machine else { return nil }
        m.ramMB -= 4096
        return m
    }
}
#endif
