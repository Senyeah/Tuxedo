// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Memory, processors, disk and graphics. A running machine keeps what it started with until a restart.
struct HardwarePage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @AppStorage("tux.cpus") private var globalCpus = 4
    @State private var typing = false
    @State private var typed = ""
    @State private var typeProblem: String?
    @State private var growing = false
    @State private var confirmRestart = false

    private var machine: VirtualMachine? { c.machine(id) }
    private var live: Bool { owner.core.machine == id && owner.phase != .off }

    /// What Linux runs with, while it runs.
    private var started: VirtualMachine? {
        if live { return owner.machine }
        #if DEBUG
        return MachinePageDebug.started(of: id)
        #else
        return nil
        #endif
    }

    var body: some View {
        if let m = machine {
            page(m)
        }
    }

    private func page(_ m: VirtualMachine) -> some View {
        let pending = started.map { PendingChanges.between(started: $0, now: m, fallbackCpus: globalCpus) } ?? PendingChanges(items: [])
        func now(_ item: PendingChanges.Item) -> String? {
            guard let started, pending.contains(item) else { return nil }
            if item == .memory, live, let got = owner.grantedMB { return PageRows.memory(got) } // storage can cut it at the start
            return PendingText.now(item, started: started, fallbackCpus: globalCpus)
        }
        return List {
            memorySection(m, pending: now(.memory), processors: now(.processors))
            diskSection(m)
            graphicsSection(m, now: now)
        }
        .listStyle(.insetGrouped)
        .pageColumn()
        .pageTitle("Hardware")
        .safeAreaInset(edge: .bottom) { if !pending.isEmpty { pendingBar(pending, m) } }
        .alert("Memory in GB", isPresented: $typing) {
            TextField("GB", text: $typed).keyboardType(.decimalPad)
            Button("Set") { setTyped() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Memory", isPresented: Binding(get: { typeProblem != nil }, set: { if !$0 { typeProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(typeProblem ?? "") }
        .alert("Restart Linux?", isPresented: $confirmRestart) {
            Button("Restart", role: .destructive) {
                c.restart(m)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Unsaved work can be lost.") }
        .sheet(isPresented: $growing) { GrowDiskSheet(id: id) }
    }

    private func memorySection(_ m: VirtualMachine, pending: String?, processors: String?) -> some View {
        let notes = PageText.memoryNotes(ramMB: m.ramMB, suggestedGB: Device.suggestedRAMGB,
                                         startsWithMB: Int(GuestMemory.plan(m, free: c.free).ramMB), free: c.free)
        return Section {
            SettingRow(title: "Memory", pending: pending) {
                ValueStepper(label: "Memory", value: PageRows.memory(m.ramMB),
                             canLower: MemoryAmount.clamped(m.ramMB - MemoryAmount.stepMB) < m.ramMB,
                             canRaise: MemoryAmount.clamped(m.ramMB + MemoryAmount.stepMB) > m.ramMB,
                             lower: { setMemory(MemoryAmount.clamped(m.ramMB - MemoryAmount.stepMB)) },
                             raise: { setMemory(MemoryAmount.clamped(m.ramMB + MemoryAmount.stepMB)) },
                             type: { typed = MemoryAmount.text(m.ramMB); typing = true })
            }
            processorRow(m, pending: processors)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("vCPUs 0 and 1 run at user-interactive QoS for P-cores. The others run at utility QoS for E-cores.")
                ForEach(notes, id: \.self) { Text($0) }
            }
        }
    }

    private func processorRow(_ m: VirtualMachine, pending: String?) -> some View {
        let count = m.cpuCount(fallback: globalCpus)
        return SettingRow(title: "vCPUs", subtitle: CoreKinds.text(count), pending: pending) {
            ValueStepper(label: "vCPUs", value: "\(count)",
                         canLower: count > VirtualMachine.cpuRange.lowerBound, canRaise: count < VirtualMachine.cpuRange.upperBound,
                         lower: { PageEdit.machine(id) { $0.cpus = count - 1 } },
                         raise: { PageEdit.machine(id) { $0.cpus = count + 1 } })
        }
    }

    private func diskSection(_ m: VirtualMachine) -> some View {
        let locked = live || machines.jobs[id] != nil || m.install != nil
        return Section {
            SettingRow(title: "Disk", subtitle: MachineSize.used(m.bytesUsed, of: m.logicalDiskBytes) + " used") {
                Button("Grow…") { growing = true }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .disabled(locked)
                    .accessibilityHint(locked ? "Needs the machine off." : "")
            }
        } footer: {
            Text(live ? "The disk grows only while the machine is off and cannot shrink." : "The disk can grow and cannot shrink.")
        }
    }

    private func graphicsSection(_ m: VirtualMachine, now: (PendingChanges.Item) -> String?) -> some View {
        Section {
            SwitchRow(title: "Graphics Acceleration", subtitle: "virgl on ANGLE and Metal, OpenGL ES 3.0", pending: now(.graphics),
                      on: Binding(get: { m.accel == true }, set: { v in PageEdit.machine(id) { $0.accel = v } }))
            SwitchRow(title: "Video Decoding", subtitle: m.accel == true ? "H.264, VP9 and AV1" : "Needs graphics acceleration",
                      pending: now(.videoDecoding),
                      on: Binding(get: { m.decodesVideo }, set: { v in PageEdit.machine(id) { $0.video = v } }))
                .disabled(m.accel != true)
            SwitchRow(title: "Video Encoding", subtitle: "H.264 and HEVC through tux-ffmpeg", pending: now(.videoEncoding),
                      on: Binding(get: { m.encodesVideo }, set: { v in PageEdit.machine(id) { $0.encode = v } }))
        } header: {
            Text("Graphics")
        } footer: {
            Text("An accelerated machine uses more memory, pauses in the background and can end on a renderer fault. Video runs on VideoToolbox.")
        }
    }

    private func pendingBar(_ pending: PendingChanges, _ m: VirtualMachine) -> some View {
        ActionBar {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(PendingText.title(pending.items.count)).fontWeight(.semibold)
                    Text(PendingText.names(pending)).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button("Restart Now") { confirmRestart = true }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    .disabled(live && owner.phase == .shuttingDown)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    private func setMemory(_ mb: Int) { PageEdit.machine(id) { $0.ramMB = mb } }

    private func setTyped() {
        switch MemoryAmount.parse(typed) {
        case .success(let mb): setMemory(mb)
        case .failure(let why): typeProblem = why.message
        }
    }
}

private struct GrowDiskSheet: View {
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var c = MachinesController.shared
    @State private var target = 0
    @State private var error: String?
    @State private var confirm = false

    private static let step = 4

    var body: some View {
        NavigationStack {
            if let m = c.machine(id) {
                let now = Int((m.logicalDiskBytes + (1 << 30) - 1) >> 30)
                let top = max(now + 1, 512)
                let size = min(max(target, now + Self.step), top)
                Form {
                    Section {
                        SettingRow(title: "New Size") {
                            ValueStepper(label: "New Size", value: "\(size) GB", canLower: size - Self.step > now, canRaise: size < top,
                                         lower: { target = size - Self.step }, raise: { target = min(size + Self.step, top) })
                        }
                        if let error { Text(error).foregroundStyle(.red) }
                    } footer: {
                        Text("The partition and the file system grow at the next boot. The disk cannot shrink again.")
                    }
                }
                .pageTitle("Grow Disk")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Grow") { confirm = true } }
                }
                .alert("Grow the disk to \(size) GB?", isPresented: $confirm) {
                    Button("Grow Disk") { grow(m, toGB: size) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("The disk cannot shrink again.") }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func grow(_ m: VirtualMachine, toGB: Int) {
        let state = tux_vm_state()
        guard SessionOwner.shared.core.machine != id || SessionOwner.shared.phase == .off, state != 1 && state != 3 else {
            error = "Shut down this machine first."
            return
        }
        do {
            try DiskGrowth.grow(m.disk, toBytes: Int64(toGB) << 30)
            PageEdit.machine(id) { $0.diskBytes = $0.logicalDiskBytes }
            TuxLog.log("machines", "grew \(m.name)'s disk to \(toGB) GB")
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
