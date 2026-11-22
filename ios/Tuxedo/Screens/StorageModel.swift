// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What the Storage screen and its sheet read. Sizes come from the report only; until it arrives the state is `scanning`.
@MainActor
final class StorageModel: ObservableObject {
    enum State { case scanning, loaded(StorageReport) }

    @Published private(set) var state: State = .scanning
    /// Items done and total while a free-up runs.
    @Published private(set) var freeing: (done: Int, total: Int)?
    private let loader: @MainActor () async -> StorageReport
    private let remover: @MainActor ([FreeUpPlan.Item], @escaping (Int) -> Void) async -> (freed: Int64, skipped: [String])
    private var gate = ReloadGate()

    init(loader: @escaping @MainActor () async -> StorageReport = { await StorageModel.live() },
         remover: @escaping @MainActor ([FreeUpPlan.Item], @escaping (Int) -> Void) async -> (freed: Int64, skipped: [String]) = { items, progress in
             await StorageScan.freeUpOffMain(items, progress: progress)
         }) {
        self.loader = loader
        self.remover = remover
    }

    var report: StorageReport? {
        if case .loaded(let r) = state { return r }
        return nil
    }

    var plan: FreeUpPlan? { report.map(FreeUpPlan.make) }

    static func live() async -> StorageReport {
        #if DEBUG
        try? await Task.sleep(nanoseconds: ScreensDebug.scanDelay * 1_000_000_000)
        #endif
        var report = await StorageScan.report()
        #if DEBUG
        if let free = ScreensDebug.freeBytes { report.freeBytes = free }
        if ScreensDebug.unreadable { report.unreadable = true }
        #endif
        return report
    }

    /// Keeps the old figures on screen while it counts again. A request during a scan runs once more after it.
    func load() {
        guard gate.request() else { return }
        Task {
            repeat {
                state = .loaded(await loader())
            } while gate.finished()
        }
    }

    /// Deletes through `StorageScan`, which checks again before each item that it is not in use; then counts again.
    func freeUp(_ items: [FreeUpPlan.Item]) async -> (freed: Int64, skipped: [String]) {
        freeing = (0, items.count)
        let result = await remover(items) { [weak self] done in self?.freeing = (done, items.count) }
        freeing = nil
        load()
        return result
    }
}

extension StorageReport.Segment {
    var title: String {
        switch self {
        case .machines: return "Machines"
        case .keptMachines: return "Kept Machines"
        case .savedSystemFiles: return "Saved System Files"
        case .downloads: return "Downloads"
        case .exports: return "Exports"
        case .other: return "Other"
        }
    }

    var color: Color {
        switch self {
        case .machines: return .blue
        case .keptMachines: return .indigo
        case .savedSystemFiles: return .teal
        case .downloads: return .purple
        case .exports: return .cyan
        case .other: return .gray
        }
    }
}

extension FreeUpPlan.Group {
    var title: String {
        switch self {
        case .unfinishedDownloads: return "Unfinished Downloads"
        case .savedSystemFiles: return "Saved System Files"
        case .keptMachines: return "Kept Machines"
        case .exports: return "Exports"
        }
    }
}

extension FreeUpPlan.Item {
    /// "352 MB, 21/11/2026", or the size alone with no date.
    var detail: String {
        [SizeText.string(bytes), date?.formatted(date: .numeric, time: .omitted)].compactMap { $0 }.joined(separator: ", ")
    }
}

/// A delete the person asked for, waiting for the dialog.
struct PendingDelete: Identifiable {
    let id = UUID()
    var items: [FreeUpPlan.Item]
    var confirmation: FreeUpPlan.Confirmation
}

extension View {
    /// The one prominent control: glass on iOS 26 and later, the system prominent style before.
    @ViewBuilder func prominentGlass() -> some View {
        if #available(iOS 26.0, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }

    /// A control that is not the prominent one (it opens a delete flow, or it is disabled): plain glass.
    @ViewBuilder func plainGlass() -> some View {
        if #available(iOS 26.0, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }

    /// In regular width the content keeps a readable column, centred, on the grouped background.
    func readableWidth() -> some View { modifier(ReadableWidth()) }
}

private struct ReadableWidth: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .regular {
            content
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .background(Color(.systemGroupedBackground))
        } else {
            content
        }
    }
}

/// A warning line: the icon is amber, the text keeps the primary colour (amber text is too faint on white).
struct WarningLabel: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange).accessibilityHidden(true)
            Text(text).foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
    }
}
