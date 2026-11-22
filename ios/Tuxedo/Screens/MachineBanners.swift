// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The rows above the machines: Linux setup, chip, storage, and the notices of jobs (2-control-centre 3.1 and 3.3).
struct MachineBanners: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var c = MachinesController.shared

    private var free: Int64 { c.freeBytes }
    private var showSetup: Bool {
        #if DEBUG
        if let forced = MachinesDebug.banner("setup") { return forced }
        #endif
        return readiness.silentCheck == .needsSetup
    }
    private var showLow: Bool {
        #if DEBUG
        if let forced = MachinesDebug.banner("low") { return forced }
        #endif
        return free > 0 && free < 3 << 30
    }
    private var shownFree: Int64 {
        #if DEBUG
        if MachinesDebug.banner("low") == true { return 2_200_000_000 } // a made-up figure for the screenshot
        #endif
        return free
    }
    private var notices: [MachineNotice] {
        #if DEBUG
        if let fixtures = MachinesDebug.notices() { return fixtures }
        #endif
        return machines.notices.items
    }

    var body: some View {
        if Device.chipTooOld {
            BannerRow(text: Device.chipTooOldText, symbol: "exclamationmark.triangle.fill", tone: .warn)
        }
        if showSetup {
            BannerRow(text: MachineText.setupBanner, symbol: "exclamationmark.triangle.fill", tone: .warn,
                      button: MachineText.setupButton, action: { JITCoordinator.shared.showSetup = true })
        }
        ForEach(notices) { notice in NoticeView(notice: notice) }
        if showLow {
            BannerRow(text: MachineText.lowStorage(free: shownFree), symbol: "internaldrive", tone: .warn,
                      button: MachineText.freeUp, action: { c.showSettings = true })
        }
        if let toast = c.toast {
            BannerRow(text: toast.text, symbol: "info.circle", tone: .plain,
                      button: toast.showFiles == nil ? nil : "Show in Files", action: { if let url = toast.showFiles { c.openInFiles(url) } },
                      dismiss: { c.toast = nil })
        }
    }
}

struct BannerRow: View {
    enum Tone { case plain, warn }
    let text: String
    let symbol: String
    var tone = Tone.plain
    var button: String?
    var progress: Double?
    var action: () -> Void = {}
    var dismiss: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tone == .warn ? Color.orange : Color.secondary).accessibilityHidden(true)
                Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            if let progress { ProgressView(value: progress) }
            let buttons = HStack(spacing: 12) {
                if let button { Button(button, action: action).buttonStyle(.bordered).controlSize(.small) }
                if let dismiss { Button("Dismiss", action: dismiss).buttonStyle(.borderless).controlSize(.small) }
            }
            if button != nil || dismiss != nil {
                if type.isAccessibilitySize { VStack(alignment: .leading) { buttons } } else { buttons }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

struct NoticeView: View {
    let notice: MachineNotice
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        BannerRow(text: MachineText.notice(notice), symbol: symbol, tone: failed ? .warn : .plain, button: buttonTitle,
                  progress: notice.running ? notice.progress : nil, action: act,
                  dismiss: notice.dismissable ? { machines.dismissNotice(notice.id) } : nil)
    }

    private var failed: Bool { [.addFailed, .duplicateFailed, .exportFailed, .exportStopped, .listUnreadable, .recordUnreadable, .saveFailed].contains(notice.kind) }

    private var symbol: String {
        switch notice.kind {
        case .adding, .duplicating, .exporting: return "arrow.triangle.2.circlepath"
        case .exportFinished, .folderKept, .machinesFound, .listRestored: return "checkmark.circle"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var buttonTitle: String? {
        switch notice.kind {
        case .addFailed, .duplicateFailed: return notice.bytes == nil ? nil : MachineText.freeUp
        case .exportFinished: return "Show in Files"
        case .exportStopped: return nil
        case .listUnreadable: return "Look for Machines"
        default: return nil
        }
    }

    private func act() {
        switch notice.kind {
        case .addFailed, .duplicateFailed: c.showSettings = true
        case .exportFinished: if let url = machines.lastExport { c.openInFiles(url) }
        case .listUnreadable: c.rescan()
        default: break
        }
    }
}
