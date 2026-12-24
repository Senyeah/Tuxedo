// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The empty list of a new install: the whole way to a desktop on one page.
struct FirstRunPage: View {
    /// A fixed answer for screenshots; nil reads the device.
    var forced: Bool?
    @ObservedObject private var readiness = Readiness.shared
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .body) private var mark: CGFloat = 34

    private var allowed: Bool { forced ?? FirstRunModel.allowed(SetUpLinuxModel.mode(machine: readiness.machine, env: .current)) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Run Linux on this \(Device.name)").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 26) { ForEach(FirstRunModel.parts(allowed: allowed)) { row($0) } }
                        .padding(.horizontal, 18).padding(.vertical, 22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    Text("Pairing and debugging stay on this \(Device.name).").font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 6)
                    // Large text: the buttons scroll with the page.
                    if type.isAccessibilitySize { buttons }
                }
                .padding(16)
                .padding(.top, 14)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            if !type.isAccessibilitySize {
                buttons.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var buttons: some View {
        VStack(spacing: 4) {
            WideButton(allowed ? "Create a Machine" : "Enable JIT") {
                if allowed { c.showInstall = true } else { JITCoordinator.shared.showSetup = true }
            }
            Button { c.showAddExisting = true } label: { Text("Add Existing Machine").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44) }
        }
    }

    private func row(_ part: FirstRunPart) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(part.state == .done ? AnyShapeStyle(.green) : part.state == .now ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                if part.state == .done {
                    Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(.white)
                } else {
                    Text("\(part.id)").font(.callout.weight(.bold)).foregroundStyle(part.state == .now ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
            }
            .frame(width: mark, height: mark)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(part.title).font(.headline)
                Text(part.detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(part.state == .done ? "Done" : part.state == .now ? "Next" : "Later")
    }
}
