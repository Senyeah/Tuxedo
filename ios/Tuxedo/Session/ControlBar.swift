// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// One of the session's five controls.
struct SessionControl: Identifiable {
    var id: String { title }
    var title: String
    var symbol: String
    var open = false
    var disabled = false
    var hint: String?
    var action: () -> Void
}

/// The five controls, each at its place from SessionGeometry: with names in the bar, icons only in the rail.
struct SessionControls: View {
    var controls: [SessionControl]
    var frames: [CGRect]
    var named: Bool
    /// The row is away: VoiceOver finds none of them. On the whole row the modifier did nothing.
    var away = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(zip(controls, frames)), id: \.0.id) { control, frame in
                button(control)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge) // as a tab bar: the large content viewer shows the rest
        .accessibilityElement(children: .contain)
    }

    private func button(_ c: SessionControl) -> some View {
        Button(action: c.action) {
            VStack(spacing: 3) {
                Image(systemName: c.symbol).font(named ? .body.weight(.medium) : .title3.weight(.medium)).frame(height: named ? 24 : 28)
                if named { Text(c.title).font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7) }
            }
            .foregroundStyle(c.open ? Desk.accentLight : .white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .disabled(c.disabled)
        .opacity(c.disabled ? 0.4 : 1)
        .accessibilityHidden(away)
        .accessibilityLabel(c.title)
        .accessibilityHint(c.hint ?? "")
        .accessibilityAddTraits(c.open ? .isSelected : [])
        .accessibilityShowsLargeContentViewer { Label(c.title, systemImage: c.symbol) }
    }
}

/// The tab of full screen: a tap brings the controls back, a drag moves it to another edge.
struct FullScreenTab: View {
    var full: CGSize
    var safe: DisplayInsets
    var windowBottom: CGFloat
    var cameraLeft: Bool
    var restore: () -> Void
    @AppStorage(TabPlace.key) private var saved = TabPlace().text
    @State private var dragging: CGPoint?

    var body: some View {
        let place = TabPlace(text: saved)
        let rect = place.rect(full: full, safe: safe, windowBottom: windowBottom, cameraLeft: cameraLeft)
        face(place.edge)
            .frame(width: rect.width, height: rect.height, alignment: alignment(place.edge))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named("session"))
                    .onChanged { dragging = $0.location }
                    .onEnded {
                        saved = TabPlace.nearest(to: $0.location, full: full).text
                        dragging = nil
                    })
            .onTapGesture(perform: restore)
            .accessibilityElement()
            .accessibilityLabel("Show the controls")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, restore)
            .position(dragging ?? CGPoint(x: rect.midX, y: rect.midY))
    }

    private func alignment(_ edge: TabPlace.Edge) -> Alignment {
        switch edge {
        case .top: return .top
        case .bottom: return .bottom
        case .left: return .leading
        case .right: return .trailing
        }
    }

    private func face(_ edge: TabPlace.Edge) -> some View {
        let upright = edge == .left || edge == .right
        let r: CGFloat = 16
        let shape = UnevenRoundedRectangle(topLeadingRadius: edge == .right || edge == .bottom ? r : 0,
                                           bottomLeadingRadius: edge == .right || edge == .top ? r : 0,
                                           bottomTrailingRadius: edge == .left || edge == .top ? r : 0,
                                           topTrailingRadius: edge == .left || edge == .bottom ? r : 0, style: .continuous)
        let symbol = edge == .right ? "chevron.left" : edge == .left ? "chevron.right" : edge == .top ? "chevron.down" : "chevron.up"
        return Image(systemName: symbol)
            .font(.body.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: upright ? 30 : TabPlace.length, height: upright ? TabPlace.length : 30)
            .background(Color(white: 0.08).opacity(0.82), in: shape)
            .overlay(shape.stroke(Color.white.opacity(0.45), lineWidth: 1))
    }
}

/// Which side the camera is on while the phone is on its side. A turn from one side to the other
/// changes no size and no inset, so the scene's orientation is watched.
struct CameraSideProbe: UIViewRepresentable {
    @Binding var left: Bool

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.changed = { if left != $0 { left = $0 } }
        view.report()
    }

    final class Probe: UIView {
        var changed: (Bool) -> Void = { _ in }
        private var watch: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            watch = window?.windowScene?.observe(\.effectiveGeometry) { [weak self] _, _ in
                DispatchQueue.main.async { self?.report() }
            }
            report()
        }

        func report() {
            guard let orientation = window?.windowScene?.interfaceOrientation, orientation.isLandscape else { return }
            let left = orientation == .landscapeRight // home side right: the camera is on the left
            DispatchQueue.main.async { [weak self] in self?.changed(left) }
        }
    }
}
