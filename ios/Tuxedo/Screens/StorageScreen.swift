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
                            .accessibilityElement(children: .combine)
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
                            .prominentGlass()
                    }
                }
            }
            .sheet(isPresented: $freeing) {
                FreeUpSheet(model: model)
                    .presentationDetents([.medium, .large])
            }
            .confirmationDialog(pending?.confirmation.title ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { p in
                Button("Delete", role: .destructive) { run(p.items) }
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
                        Label("Could not count some files.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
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
                    footer: { Text("These folders are in Files and not in device backups.") }
                }
                if !report.saved.isEmpty {
                    Section {
                        ForEach(report.saved) { s in
                            row(name: s.name, detail: ByteText.string(s.bytes) + (s.inUse ? ", in use" : ""))
                                .swipeActions { if !s.inUse { deleteAction("saved:" + s.id) } }
                        }
                    } header: { Text("Saved System Files").textCase(nil) }
                    footer: { Text("A saved system file saves a download for the next machine. Delete one to free space.") }
                }
                if !report.unfinished.isEmpty {
                    Section {
                        ForEach(report.unfinished) { u in
                            HStack {
                                row(name: u.name, detail: ByteText.string(u.bytes) + ", stopped")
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
                    footer: { Text("An export is a machine's only copy after you remove it.") }
                }
            }
        }

        private func summary(_ r: StorageReport) -> some View {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Tuxedo uses \(ByteText.string(r.total)).")
                        .font(.headline)
                    if r.isLow {
                        Label("This \(Device.name) has \(ByteText.string(r.freeBytes)) free.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else if r.freeBytes > 0 {
                        Text("This \(Device.name) has \(ByteText.string(r.freeBytes)) free.")
                            .foregroundStyle(.secondary)
                    }
                    StorageBar(segments: r.segments)
                }
                .padding(.vertical, 4)
                ForEach(r.segments, id: \.segment) { s in
                    LabeledContent {
                        Text(ByteText.string(s.bytes))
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
            let detail = m.installing ? "Installing" : ByteText.string(m.bytes)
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
            Button("Delete", role: .destructive) { ask(id) }
        }

        /// One row: a dialog first when it may hold the only copy of a disk.
        private func ask(_ id: String) {
            guard let plan = model.plan else { return }
            let items = plan.chosen([id])
            guard !items.isEmpty else { return }
            if let c = plan.confirmation([id]) { pending = PendingDelete(items: items, confirmation: c) } else { run(items) }
        }

        private func run(_ items: [FreeUpPlan.Item]) {
            let result = model.freeUp(items)
            if !result.skipped.isEmpty {
                let names = items.filter { result.skipped.contains($0.id) }.map { "“\($0.name)”" }.joined(separator: ", ")
                notice = "\(names) is in use now."
            }
        }
    }
}

/// The report as one bar. Content, so it has no glass; the legend under it names every segment.
struct StorageBar: View {
    var segments: [(segment: StorageReport.Segment, bytes: Int64)]

    var body: some View {
        let total = max(segments.reduce(0) { $0 + $1.bytes }, 1)
        GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(segments, id: \.segment) { s in
                    Rectangle()
                        .fill(s.segment.color)
                        .frame(width: max(4, geo.size.width * CGFloat(s.bytes) / CGFloat(total)))
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 12)
        .accessibilityElement()
        .accessibilityLabel("Storage use. " + segments.map { "\($0.segment.title) \(ByteText.string($0.bytes))." }.joined(separator: " "))
    }
}
