// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What Tuxedo uses, and the free space. Free space only on the person's say (the Free Up Space sheet).
struct StorageScreen: View {
    @StateObject private var ownModel = StorageModel()
    private let given: StorageModel?
    /// The root opens a machine page from a row.
    var openMachine: ((UUID) -> Void)?
    @State private var freeing = ScreensDebug.wants("free-up")
    @State private var pending: PendingDelete?
    @State private var notice: String?
    @Environment(\.dismiss) private var dismiss

    init(model: StorageModel? = nil, openMachine: ((UUID) -> Void)? = nil) {
        given = model
        self.openMachine = openMachine
    }

    private var model: StorageModel { given ?? ownModel }

    var body: some View {
        Content(model: model, openMachine: openMachine, freeing: $freeing, pending: $pending, notice: $notice)
            .navigationTitle("Storage")
            .navigationBarTitleDisplayMode(.inline)
            .readableWidth()
    }

    private struct Content: View {
        @ObservedObject var model: StorageModel
        var openMachine: ((UUID) -> Void)?
        @Binding var freeing: Bool
        @Binding var pending: PendingDelete?
        @Binding var notice: String?

        var body: some View {
            Group {
                switch model.state {
                case .scanning:
                    List {
                        Section {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Counting…")
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Counting storage")
                        }
                    }
                case .loaded(let report):
                    if report.isEmpty && !report.unreadable {
                        ContentUnavailableView("Tuxedo uses no storage.", systemImage: "internaldrive")
                    } else {
                        list(report)
                    }
                }
            }
            .task { model.load() }
            .toolbar {
                if let plan = model.plan, !plan.isEmpty {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Free Up Space…") { freeing = true }
                            .plainGlass()
                    }
                }
            }
            .sheet(isPresented: $freeing) {
                FreeUpSheet(model: model)
                    .presentationDetents([.medium, .large])
            }
            .alert(pending?.confirmation.title ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { p in
                Button("Delete", role: .destructive) { run(p.items) }
                Button("Cancel", role: .cancel) {}
            } message: { p in
                Text(p.confirmation.message)
            }
            .alert("Not Deleted", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
        }

        private func list(_ report: StorageReport) -> some View {
            List {
                summary(report)
                if report.unreadable {
                    Section {
                        Label("Some files could not be counted.", systemImage: "exclamationmark.triangle.fill")
                            Button("Try Again") { model.load() }
                    }
                }
                if !report.machines.isEmpty {
                    Section {
                        ForEach(report.machines) { m in
                            machineRow(m)
                        }
                    } header: { Text("Machines").textCase(nil) }
                }
                if !report.kept.isEmpty {
                    Section {
                        ForEach(report.kept) { k in
                            row(name: k.name, detail: FreeUpPlan.Item(id: "", group: .keptMachines, name: k.name, bytes: k.bytes, date: k.date, urls: [], needsConfirmation: true).detail)
                                .swipeActions { deleteAction("kept:" + k.id) }
                        }
                    } header: { Text("Kept Machines").textCase(nil) }
                    footer: { Text("Swipe a row to delete it.") }
                }
                if !report.saved.isEmpty {
                    Section {
                        ForEach(report.saved) { s in
                            row(name: s.name, detail: SizeText.string(s.bytes) + (s.inUse ? ", in use" : ""))
                                .swipeActions { if !s.inUse { deleteAction("saved:" + s.id) } }
                        }
                    } header: { Text("Saved System Files").textCase(nil) }
                    footer: { Text("Cached images let a new machine install without a download.") }
                }
                if !report.unfinished.isEmpty {
                    Section {
                        ForEach(report.unfinished) { u in
                            HStack {
                                row(name: u.name, detail: SizeText.string(u.bytes) + ", stopped")
                                if let image = u.image {
                                    Button("Resume") { LinuxInstaller.shared.download(image) }
                                        .buttonStyle(.bordered)
                                }
                            }
                            .swipeActions { deleteAction("unfinished:" + u.id) }
                        }
                    } header: { Text("Unfinished Downloads").textCase(nil) }
                }
                if !report.exports.isEmpty {
                    Section {
                        ForEach(report.exports) { e in
                            row(name: e.name, detail: FreeUpPlan.Item(id: "", group: .exports, name: e.name, bytes: e.bytes, date: e.date, urls: [], needsConfirmation: true).detail)
                                .swipeActions { deleteAction("export:" + e.id) }
                        }
                    } header: { Text("Exports").textCase(nil) }
                    footer: { Text("Swipe a row to delete it.") }
                }
            }
        }

        private func usage(_ r: StorageReport) -> String {
            if r.unreadable { return "Storage use is unknown." }
            if r.total <= 0 { return "Tuxedo uses no storage." }
            if r.total < 1_000_000 { return "Tuxedo uses less than 1 MB." }
            return "Tuxedo uses \(SizeText.string(r.total))."
        }

        private func summary(_ r: StorageReport) -> some View {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text(usage(r))
                        .font(.headline)
                    if r.isLow {
                        WarningLabel("This \(Device.name) has \(SizeText.string(r.freeBytes)) free.")
                    } else if r.freeBytes > 0 {
                        Text("This \(Device.name) has \(SizeText.string(r.freeBytes)) free.")
                            .foregroundStyle(.secondary)
                    }
                    if let f = model.freeing {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Deleting \(f.done) of \(f.total)")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    StorageBar(segments: r.segments)
                }
                .padding(.vertical, 4)
                ForEach(r.segments, id: \.segment) { s in
                    LabeledContent {
                        Text(SizeText.string(s.bytes))
                    } label: {
                        Label {
                            Text(s.segment.title)
                        } icon: {
                            RoundedRectangle(cornerRadius: 3).fill(s.segment.color).frame(width: 12, height: 12)
                        }
                    }
                }
            }
        }

        private func machineRow(_ m: StorageReport.Machine) -> some View {
            let detail = m.installing ? "Installing" : SizeText.string(m.bytes)
            return Group {
                if let openMachine {
                    Button { openMachine(m.id) } label: { LabeledContent(m.name, value: detail) }
                        .foregroundStyle(.primary)
                } else {
                    LabeledContent(m.name, value: detail)
                }
            }
        }

        private func row(name: String, detail: String) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }

        private func deleteAction(_ id: String) -> some View {
            Button("Delete") { ask(id) }.tint(.red) // no destructive role: the row must stay until the answer
        }

        /// One row: a dialog first when it may hold the only copy of a disk.
        private func ask(_ id: String) {
            guard let plan = model.plan else { return }
            let items = plan.chosen([id])
            guard !items.isEmpty else { return }
            if let c = plan.confirmation([id]) { pending = PendingDelete(items: items, confirmation: c) } else { run(items) }
        }

        private func run(_ items: [FreeUpPlan.Item]) {
            Task {
                let result = await model.freeUp(items)
                if !result.skipped.isEmpty {
                    let names = items.filter { result.skipped.contains($0.id) }.map { "“\($0.name)”" }.joined(separator: ", ")
                    notice = "\(names) is in use now."
                }
            }
        }
    }
}

/// The report as one bar. Content, so it has no glass; the legend under it names and sizes every segment.
struct StorageBar: View {
    var segments: [(segment: StorageReport.Segment, bytes: Int64)]

    /// Widths that always add up to the available width: each segment gets a minimum, the rest is shared by size.
    static func widths(_ bytes: [Int64], available: CGFloat, spacing: CGFloat = 2, minimum: CGFloat = 4) -> [CGFloat] {
        let n = CGFloat(bytes.count)
        guard n > 0 else { return [] }
        let room = max(0, available - spacing * (n - 1))
        let spare = max(0, room - minimum * n)
        let total = CGFloat(max(bytes.reduce(0, +), 1))
        let min = Swift.min(minimum, room / n)
        return bytes.map { min + spare * CGFloat($0) / total }
    }

    var body: some View {
        GeometryReader { geo in
            let w = Self.widths(segments.map(\.bytes), available: geo.size.width)
            HStack(spacing: 2) {
                ForEach(Array(segments.enumerated()), id: \.offset) { i, s in
                    Rectangle().fill(s.segment.color).frame(width: w[i])
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Storage use")
        .accessibilityValue(segments.map { "\($0.segment.title) \(SizeText.string($0.bytes))" }.joined(separator: ", "))
    }
}
