// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The parts the screens share. Every text uses a system text style, so it follows the iOS text size.

/// The one wide action of a screen, or its equal partners.
struct WideButton: View {
    enum Kind { case main, plain, destructive }
    var title: String
    var symbol: String?
    var kind = Kind.main
    var action: () -> Void

    init(_ title: String, symbol: String? = nil, kind: Kind = .main, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.kind = kind
        self.action = action
    }

    var body: some View {
        switch kind {
        case .main: Button(action: action) { label }.buttonStyle(.borderedProminent).modifier(Shape())
        case .plain: Button(action: action) { label }.buttonStyle(.bordered).tint(.primary).modifier(Shape())
        case .destructive: Button(role: .destructive, action: action) { label }.buttonStyle(.bordered).tint(.red).modifier(Shape())
        }
    }

    private var label: some View {
        HStack(spacing: 8) {
            if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            Text(title)
        }
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity, minHeight: 28)
    }

    private struct Shape: ViewModifier {
        func body(content: Content) -> some View {
            content.buttonBorderShape(.capsule).controlSize(.large).dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }
}

/// A bar for the main action under a page.
struct ActionBar<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 6) { content }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: 560).frame(maxWidth: .infinity)
            .background(.bar, ignoresSafeAreaEdges: .bottom)
    }
}

/// One stage of a start or a setup.
struct StageRow: View {
    enum State { case waiting, running, done, failed }
    var title: String
    var state: State
    var note: String?
    /// "4 s", or how long it took.
    var time: String?
    @ScaledMetric(relativeTo: .body) private var mark: CGFloat = 24
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            marker.frame(width: mark, height: mark).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(state == .running || state == .failed ? .semibold : .regular)
                    .foregroundStyle(state == .waiting ? .secondary : .primary)
                if let note { Text(note).font(.subheadline).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let time { Text(time).font(.subheadline).monospacedDigit().foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(word)
    }

    private var word: String {
        switch state {
        case .waiting: return "Next"
        case .running: return "Running"
        case .done: return "Done"
        case .failed: return "Failed"
        }
    }

    @ViewBuilder private var marker: some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running: if still { Image(systemName: "ellipsis.circle").foregroundStyle(.tint) } else { ProgressView().controlSize(.small) }
        case .done: Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

/// The load of each guest CPU: P for the fast ones, E for the efficient ones.
struct CoreBars: View {
    var loads: [Double]
    var height: CGFloat = 34

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(loads.enumerated()), id: \.offset) { i, load in
                VStack(spacing: 3) {
                    GeometryReader { g in
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 5).fill(.quaternary)
                            RoundedRectangle(cornerRadius: 5).fill(CoreKinds.isPerformance(i) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tint.opacity(0.6)))
                                .frame(height: max(g.size.height * min(max(load, 0), 1), 2))
                        }
                    }
                    .frame(height: height)
                    Text(CoreKinds.isPerformance(i) ? "P" : "E").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Processor load")
        .accessibilityValue(loads.enumerated().map { "\($0.offset + 1): \(Int($0.element * 100)) percent" }.joined(separator: ", "))
    }
}

/// "After restart, now 8 GB": a saved change that Linux takes at its next start.
struct AfterRestartNote: View {
    var now: String?
    var body: some View {
        // Not a Label: a list gives one a wide icon column.
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
            Text(now.map { "After restart, now \($0)" } ?? "After restart")
        }
        .font(.footnote.weight(.semibold)).foregroundStyle(.orange)
    }
}

/// The last lines of a log, dark in both appearances. It scrolls and its text can be selected.
struct LogBox: View {
    var lines: [String]
    var height: CGFloat = 120
    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(lines.isEmpty ? "No log yet" : lines.joined(separator: "\n"))
                .font(.system(.caption2, design: .monospaced)).foregroundStyle(Color(white: 0.9))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .defaultScrollAnchor(.bottomLeading)
        .frame(height: height)
        .background(Color(red: 0.09, green: 0.094, blue: 0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// − value + for a number with a unit.
struct ValueStepper: View {
    var label: String
    var value: String
    var canLower = true
    var canRaise = true
    var lower: () -> Void
    var raise: () -> Void
    /// A tap on the value, to type it.
    var type: (() -> Void)?

    var body: some View {
        HStack(spacing: 1) {
            button("minus", "Less \(label)", canLower, lower)
            Text(value).fontWeight(.semibold).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(minWidth: 62, minHeight: 36, maxHeight: .infinity).padding(.horizontal, 4).background(.quaternary)
                .onTapGesture { type?() }
            button("plus", "More \(label)", canRaise, raise)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1).fixedSize(horizontal: false, vertical: true)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityAdjustableAction { d in
            if d == .increment { if canRaise { raise() } } else if canLower { lower() }
        }
        .accessibilityActions { if let type { Button("Type a value", action: type) } }
    }

    private func button(_ symbol: String, _ name: String, _ on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: symbol).frame(minWidth: 44, minHeight: 36, maxHeight: .infinity).background(.quaternary).contentShape(Rectangle()) }
            .buttonStyle(.borderless).foregroundStyle(.primary).disabled(!on).opacity(on ? 1 : 0.4).accessibilityLabel(name)
    }
}

enum HeatText {
    /// `heat`: ProcessInfo.ThermalState.
    static func short(_ heat: Int) -> String {
        switch heat {
        case 0: return "Normal"
        case 1: return "Warm"
        case 2: return "Hot"
        default: return "Very hot"
        }
    }
    static func note(_ heat: Int) -> String { heat >= 2 ? "slower" : "full speed" }
}

enum SpanText {
    /// "2 h 14 min", "3 min", "31 s".
    static func string(_ seconds: TimeInterval) -> String {
        let s = Int(max(seconds, 0))
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }
}
