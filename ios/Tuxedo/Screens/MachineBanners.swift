// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The lines above the machines: chip, Linux setup and storage, one line each. The notices of jobs go below the machines.
struct MachineBanners: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var c = MachinesController.shared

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
        return c.free > 0 && c.free < 3 << 30
    }
    private var shownFree: Int64 {
        #if DEBUG
        if MachinesDebug.banner("low") == true { return 2_200_000_000 } // a made-up figure for the screenshot
        #endif
        return c.free
    }
    /// The notices to show; a debug build can put made-up ones in their place.
    static func current(_ machines: Machines) -> [MachineNotice] {
        #if DEBUG
        if let fixtures = MachinesDebug.notices() { return fixtures }
        #endif
        return machines.notices.items
    }

    private var any: Bool { Device.chipTooOld || showSetup || showLow }

    var body: some View {
        if any {
            Section {
                if Device.chipTooOld { BannerRow(text: Device.chipTooOldText, symbol: "exclamationmark.triangle.fill", warn: true) }
                if showSetup {
                    CompactNotice(text: "Linux is not set up.", symbol: "exclamationmark.triangle.fill", button: MachineText.setupButton) {
                        JITCoordinator.shared.showSetup = true
                    }
                }
                if showLow {
                    CompactNotice(text: "Starting needs 3 GB free. \(MachineSize.string(shownFree)) is free.", symbol: "internaldrive", button: MachineText.freeUp) {
                        c.openStorage()
                    }
                }
            }
        }
    }
}

/// One line with its one action.
struct CompactNotice: View {
    let text: String
    let symbol: String
    let button: String
    var action: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Label {
                Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).foregroundStyle(.orange)
            }
            if !type.isAccessibilitySize { Spacer(minLength: 4) }
            Button(button, action: action).buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).frame(minHeight: 44)
        }
        .accessibilityElement(children: .contain)
    }
}

struct BannerRow: View {
    let text: String
    let symbol: String
    var warn = false
    var button: String?
    var progress: Double?
    var busy = false
    var caption: String?
    var action: () -> Void = {}
    var dismiss: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if busy { ProgressView().controlSize(.small).frame(width: 22) }
                else { Image(systemName: symbol).foregroundStyle(warn ? Color.orange : Color.secondary).frame(width: 22).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    if let caption { Text(caption).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
                if let dismiss {
                    Button(action: dismiss) { Image(systemName: "xmark").font(.footnote.weight(.semibold)).frame(minWidth: 44, minHeight: 44) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss")
                        .padding(.trailing, -12)
                        .padding(.top, -12)
                }
            }
            if let progress { ProgressView(value: progress).padding(.leading, 32) }
            if let button {
                Button(button, action: action).buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).padding(.leading, 32)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

/// At most two notices below the machines (errors, then jobs, then successes); the rest behind one row.
struct NoticeStack: View {
    let notices: [MachineNotice]
    @ObservedObject private var c = MachinesController.shared

    private var sorted: [MachineNotice] { notices.sorted { $0.rank.rawValue < $1.rank.rawValue } }

    var body: some View {
        let all = sorted
        let shown = Array(all.prefix(2))
        ForEach(shown) { notice in
            NoticeView(notice: notice, caption: notice.id == shown.first(where: { $0.rank == .job })?.id ? MachineText.keepOpen : nil)
        }
        if all.count > 2 {
            Button { c.showNotices = true } label: {
                HStack { Text("\(all.count - 2) more").font(.subheadline); Spacer(); Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
            }
            .foregroundStyle(.primary)
        }
    }
}

struct NoticeView: View {
    let notice: MachineNotice
    var caption: String?
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        BannerRow(text: MachineText.notice(notice), symbol: symbol, warn: notice.rank == .error, button: buttonTitle,
                  progress: notice.running ? notice.progress : nil, busy: notice.running, caption: caption, action: act,
                  dismiss: notice.dismissable ? { machines.dismissNotice(notice.id) } : nil)
            .task(id: notice.id) { // a success goes by itself
                guard notice.rank == .success else { return }
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if !Task.isCancelled { machines.dismissNotice(notice.id) }
            }
    }

    private var symbol: String {
        switch notice.rank {
        case .success: return "checkmark.circle"
        case .error: return "exclamationmark.triangle.fill"
        case .job: return "arrow.triangle.2.circlepath"
        }
    }

    private var buttonTitle: String? {
        switch notice.kind {
        case .addFailed, .duplicateFailed: return notice.bytes == nil ? nil : MachineText.freeUp
        case .exportFinished: return "Show in Files"
        case .listUnreadable: return "Look for Machines"
        default: return nil
        }
    }

    private func act() {
        switch notice.kind {
        case .addFailed, .duplicateFailed: c.openStorage()
        case .exportFinished: if let url = machines.lastExport { c.openInFiles(url) }
        case .listUnreadable: c.rescan()
        default: break
        }
    }
}

/// All the notices, when more than two are waiting.
struct NoticesSheet: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var c = MachinesController.shared

    var body: some View {
        NavigationStack {
            List {
                ForEach(MachineBanners.current(machines).sorted { $0.rank.rawValue < $1.rank.rawValue }) { NoticeView(notice: $0) }
            }
            .navigationTitle("Notices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { c.showNotices = false } } }
            .onChange(of: MachineBanners.current(machines).isEmpty) { _, empty in if empty { c.showNotices = false } }
        }
        .presentationDetents([.medium, .large])
    }
}
