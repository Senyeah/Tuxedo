// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The saved machine, newest: every page writes through this.
@MainActor
enum PageEdit {
    static func machine(_ id: UUID, _ change: (inout VirtualMachine) -> Void) {
        guard var m = Machines.shared.find(id) else { return }
        change(&m)
        Machines.shared.update(m)
    }
}

extension View {
    /// A readable width on a wide column.
    func pageColumn() -> some View {
        frame(maxWidth: 720).frame(maxWidth: .infinity).background(Color(.systemGroupedBackground))
    }

    func pageTitle(_ title: String) -> some View {
        navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }
}

/// A title, its second line and a control; the control goes under them at the large text sizes.
struct SettingRow<Control: View>: View {
    var title: String
    var subtitle: String?
    var pending: String?
    @ViewBuilder var control: Control
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            RowLabel(title: title, subtitle: subtitle, pending: pending)
                .frame(maxWidth: .infinity, alignment: .leading)
            control
        }
    }
}

struct RowLabel: View {
    var title: String
    var subtitle: String?
    var pending: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let pending { AfterRestartNote(now: pending) }
            else if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct SwitchRow: View {
    var title: String
    var subtitle: String?
    var pending: String?
    @Binding var on: Bool

    var body: some View {
        Toggle(isOn: $on) { RowLabel(title: title, subtitle: subtitle, pending: pending) }
    }
}

/// Rows of which one is chosen.
struct ChoiceRows<Value: Hashable>: View {
    struct Item: Identifiable {
        var value: Value
        var title: String
        var subtitle: String?
        var id: Value { value }
    }

    var items: [Item]
    var selected: Value?
    var pick: (Value) -> Void

    var body: some View {
        ForEach(items) { item in
            Button { pick(item.value) } label: {
                HStack {
                    RowLabel(title: item.title, subtitle: item.subtitle)
                    Spacer()
                    if selected == item.value { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint).accessibilityHidden(true) }
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            .accessibilityAddTraits(selected == item.value ? .isSelected : [])
        }
    }
}

struct MachineRoutePage: View {
    var route: MachineRoute
    var id: UUID

    var body: some View {
        switch route {
        case .hardware: HardwarePage(id: id)
        case .folders: FoldersPage(machine: id)
        case .network: NetworkPage(id: id)
        case .screen: ScreenControlPage(id: id)
        case .protection: ProtectionPage(id: id)
        case .additions: AdditionsPage(id: id)
        }
    }
}
