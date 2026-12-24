// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit
import Combine

enum CameraRegion {
    /// The island or the notch in the window's coordinates, where iOS says it (27.1 and later).
    /// The window knows it; a view that ignores the safe area is told nothing.
    @MainActor static var current: CGRect? {
        #if canImport(SwiftUI, _version: 8.2)
        if #available(iOS 27.1, *) {
            let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            return window?.reservedRegions(kind: .occlusion).map { $0.frame.inset(by: $0.margins) }.first { $0.width > 0 && $0.height > 0 }
        }
        #endif
        return nil
    }
}

/// Processors and memory as one black band with the Dynamic Island, one on each side of it. A tap shows the figures in words.
struct CameraIndicators: View {
    var ears: (left: CGRect, right: CGRect)
    var full: CGSize
    /// What is behind the capsules besides the app's black (SessionGeometry.surfaces).
    var surfaces: [CGRect]
    /// The size of the screen Linux is on, when that is not the phone's.
    var externalSize: GuestMode?
    /// Something covers the session: nothing is read.
    var hidden: Bool
    @ObservedObject private var feed = VitalsFeed.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var details = false

    private struct Watch: Equatable { var on: Bool }

    var body: some View {
        let r = feed.figures
        let font = IndicatorFont(typeSize)
        let widest = (r.total?.count ?? 0) > 3 ? "88.8 GB" : "8.8 GB"
        let value = max(font.width("100%"), font.width(widest))
        let step = IndicatorStep.fit(room(ears.left).size, value: value)
        let hot = r.heat >= 2
        ZStack(alignment: .topLeading) {
            if step != .hidden {
                indicator(Indicator(step: step, symbol: hot ? "thermometer.high" : "cpu", tint: hot ? Desk.warn : Desk.accentLight,
                                    figure: \.processors, value: r.percent.map { "\($0)%" }, valueWidth: value, font: font.font),
                          in: ears.left, step, value, spoken: IndicatorText.processors(r), name: "Processors")
                indicator(Indicator(step: step, symbol: "memorychip", tint: Desk.good, figure: \.memory,
                                    value: r.used.map { $0 + " GB" }, valueWidth: value, font: font.font),
                          in: ears.right, step, value, spoken: IndicatorText.memory(r), name: "Memory")
                if details { panel(r) }
            }
        }
        .task(id: Watch(on: scenePhase == .active && !hidden && step != .hidden)) {
            if scenePhase == .active, !hidden, step != .hidden { await feed.run() }
        }
        .task(id: details) {
            guard details, !UIAccessibility.isVoiceOverRunning else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { show(false) }
        }
    }

    private func room(_ ear: CGRect) -> CGRect {
        #if DEBUG
        if let width = VitalsDebug.ear { return CGRect(x: ear.midX - width / 2, y: ear.minY, width: width, height: ear.height) }
        #endif
        return ear
    }

    private func show(_ on: Bool) { withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.2)) { details = on } }

    private func indicator(_ view: Indicator, in ear: CGRect, _ step: IndicatorStep, _ value: CGFloat, spoken: String, name: String) -> some View {
        #if DEBUG
        let ear = ear.offsetBy(dx: 0, dy: VitalsDebug.drop)
        #endif
        let size = step.size(in: room(ear).size, value: value)
        var view = view
        view.edge = SessionGeometry.earNeedsEdge(CGRect(x: ear.midX - size.width / 2, y: ear.midY - size.height / 2, width: size.width, height: size.height), over: surfaces)
        return view
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .onTapGesture { show(!details) }
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(spoken)
            .accessibilityAddTraits([.isButton, .updatesFrequently])
            .accessibilityAction { show(!details) }
            .accessibilityShowsLargeContentViewer { Label(spoken, systemImage: view.symbol) }
            .position(x: ear.midX, y: ear.midY)
    }

    private func panel(_ r: VitalsFeed.Figures) -> some View {
        let upright = full.height > full.width
        let width = min(full.width - 32, 340)
        let rows: [(String, String)] = [("Processors", IndicatorText.processors(r, named: false)), ("Memory", IndicatorText.memory(r))]
            + (r.heat > 0 ? [("Temperature", HeatText.short(r.heat))] : [])
            + (externalSize.map { [("External display", "\($0.w) × \($0.h)")] } ?? [])
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(rows, id: \.0) { name, text in
                ViewThatFits(in: .horizontal) {
                    HStack { Text(name).foregroundStyle(Color(white: 0.7)); Spacer(minLength: 16); Text(text).monospacedDigit() }
                    VStack(alignment: .leading, spacing: 2) { Text(name).foregroundStyle(Color(white: 0.7)); Text(text).monospacedDigit() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2) // four rows fit a phone on its side
        .padding(.horizontal, 20).padding(.vertical, 16)
        .frame(width: width)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        .contentShape(Rectangle())
        .onTapGesture { show(false) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .padding(.top, upright ? ears.left.maxY + 8 : 0)
        .frame(width: full.width, height: full.height, alignment: upright ? .top : .center)
        .transition(reduceMotion ? .opacity : .scale(scale: 0.86, anchor: upright ? UnitPoint(x: 0.5, y: 0.06) : .center).combined(with: .opacity))
    }
}

/// The figures in words, with what the whole is.
@MainActor
enum IndicatorText {
    static func processors(_ r: VitalsFeed.Figures, named: Bool = true) -> String {
        guard let percent = r.percent else { return "Not known yet" }
        return "\(percent)% of \(r.cpus)" + (named ? " processor" : " core") + (r.cpus == 1 ? "" : "s")
    }

    static func memory(_ r: VitalsFeed.Figures) -> String {
        guard let used = r.used, let total = r.total else { return "Not known yet" }
        return "\(used) of \(total) GB used"
    }
}

/// The value's text: it grows with the text size as far as the island's height lets it.
private struct IndicatorFont {
    let font: UIFont

    init(_ size: DynamicTypeSize) {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let points = min(UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 13, compatibleWith: traits), 21)
        font = .monospacedDigitSystemFont(ofSize: points, weight: .semibold)
    }

    func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
}

private struct Indicator: View {
    var step: IndicatorStep
    var symbol: String
    var tint: Color
    var figure: KeyPath<VitalsFeed.Reading, LoadHistory>
    var value: String?
    var valueWidth: CGFloat
    var font: UIFont
    var edge = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: step == .stacked ? 18 : IndicatorStep.height / 2, style: .continuous)
        Group {
            switch step {
            case .full:
                HStack(spacing: IndicatorStep.spacing) {
                    Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).frame(width: IndicatorStep.icon)
                    graph
                    text.frame(width: valueWidth, alignment: .trailing)
                }
            case .graphAndValue:
                HStack(spacing: IndicatorStep.spacing) {
                    graph
                    text.frame(width: valueWidth, alignment: .trailing)
                }
            case .stacked:
                VStack(spacing: 2) {
                    graph.padding(.horizontal, 8)
                    text
                }
                .padding(.vertical, 7)
            case .graph: graph
            case .hidden: EmptyView()
            }
        }
        .padding(.horizontal, step == .stacked ? 0 : IndicatorStep.side)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black, in: shape)
        .overlay { if edge { shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5) } }
    }

    private var text: some View {
        Text(value ?? "–").font(Font(font)).foregroundStyle(.white).lineLimit(1).fixedSize()
    }

    private var graph: some View {
        LoadGraph(figure: figure, tint: UIColor(tint))
            .frame(maxWidth: .infinity)
            .frame(height: 19)
    }
}

/// The graph as two shape layers that take each reading themselves: a Canvas drew it at 1% of a core.
private struct LoadGraph: UIViewRepresentable {
    var figure: KeyPath<VitalsFeed.Reading, LoadHistory>
    var tint: UIColor

    func makeUIView(context: Context) -> Graph { Graph(figure) }

    func updateUIView(_ view: Graph, context: Context) {
        view.line.strokeColor = tint.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).cgColor
        view.area.fillColor = tint.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).withAlphaComponent(0.32).cgColor
    }

    final class Graph: UIView {
        let area = CAShapeLayer(), line = CAShapeLayer(), base = CALayer()
        private let figure: KeyPath<VitalsFeed.Reading, LoadHistory>
        private var watch: AnyCancellable?

        init(_ figure: KeyPath<VitalsFeed.Reading, LoadHistory>) {
            self.figure = figure
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            clipsToBounds = true
            layer.cornerRadius = 3
            base.backgroundColor = UIColor(white: 1, alpha: 0.22).cgColor
            line.fillColor = nil
            line.lineWidth = 1.5
            line.lineJoin = .round
            line.lineCap = .round
            for l in [base, area, line] { layer.addSublayer(l) }
            watch = VitalsFeed.shared.readings.sink { [weak self] r in self?.draw(r) }
        }

        required init?(coder: NSCoder) { fatalError("made in code") }

        override func layoutSubviews() {
            super.layoutSubviews()
            draw(VitalsFeed.shared.readings.value)
        }

        private func draw(_ r: VitalsFeed.Reading) {
            guard bounds.width > 0 else { return }
            #if DEBUG
            VitalsDebug.draws += 1
            #endif
            let lines = CGMutablePath(), areas = CGMutablePath(), bottom = bounds.height
            for piece in r[keyPath: figure].lines(now: r.now, in: CGSize(width: bounds.width, height: bottom - 2)) {
                let points = piece.map { CGPoint(x: $0.x, y: $0.y + 1) }
                lines.addLines(between: points)
                areas.addLines(between: points + [CGPoint(x: points.last!.x, y: bottom), CGPoint(x: points[0].x, y: bottom)])
                areas.closeSubpath()
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            base.frame = CGRect(x: 0, y: bottom - 1, width: bounds.width, height: 1)
            line.path = lines
            area.path = areas
            CATransaction.commit()
        }
    }
}
