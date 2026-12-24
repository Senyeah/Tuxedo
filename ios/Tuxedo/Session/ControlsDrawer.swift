// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Whether the control row is hidden. It stays across machines and launches.
@MainActor
final class DrawerState: ObservableObject {
    static let shared = DrawerState()

    @Published private(set) var hidden = UserDefaults.standard.bool(forKey: DrawerMotion.key)

    private init() {}

    /// Reduce Motion: nothing slides by itself, and the controls fade (ControlsDrawer).
    static func animation(speed: CGFloat = 0, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .interpolatingSpring(duration: 0.36, bounce: 0.14, initialVelocity: speed)
    }

    /// `speed`: the finger's, as a share of the way still to go each second. `along` changes with it, in one animation.
    func set(hidden now: Bool, speed: CGFloat = 0, reduceMotion: Bool, along: () -> Void = {}) {
        guard now != hidden else { return }
        withAnimation(DrawerState.animation(speed: speed, reduceMotion: reduceMotion)) {
            hidden = now
            along()
        }
        UserDefaults.standard.set(now, forKey: DrawerMotion.key)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// The control row under the picture and its handle, all above the home bar's zone. The row follows the finger down and up.
/// Everything here takes its touches: none reaches Linux.
struct ControlsDrawer: View {
    @ObservedObject var state: DrawerState
    var controls: [SessionControl]
    var layout: SessionGeometry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Here and not in the session's view: a drag lays out nothing else.
    @State private var drag: CGFloat = 0
    @GestureState private var held = false

    @ViewBuilder var body: some View {
        let bar = layout.bar
        let offset = DrawerMotion.offset(hidden: state.hidden, drag: drag)
        ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
                .fill(Color.black)
                .padding(.top, (DisplayModePolicy.barRow - DisplayModePolicy.handleStrip) * DrawerMotion.progress(offset: offset))
            SessionControls(controls: controls, frames: layout.controls.map { $0.offsetBy(dx: -bar.minX, dy: -bar.minY) }, named: true, away: state.hidden)
                .frame(width: bar.width, height: bar.height, alignment: .topLeading)
                .opacity(DrawerMotion.controlsOpacity(offset: offset))
                .transaction { if reduceMotion { $0.animation = .easeInOut(duration: 0.2) } }
                .geometryGroup() // the fade is for the opacity only: the place changes at once
                .offset(y: offset)
                .allowsHitTesting(!state.hidden)
        }
        .frame(width: bar.width, height: bar.height, alignment: .top)
        .contentShape(Below(top: state.hidden ? layout.hiddenTop - bar.minY : 0))
        .highPriorityGesture(swipe)
        .onChange(of: held) { _, now in // a cancelled drag has no end
            if !now, drag != 0 { withAnimation(DrawerState.animation(reduceMotion: reduceMotion)) { drag = 0 } }
        }
        .position(x: bar.midX, y: bar.midY)
        handle(offset: offset)
    }

    /// Outside the bar: inside it, VoiceOver gave it the whole bar's frame, which ends below the screen.
    private func handle(offset: CGFloat) -> some View {
        let frame = layout.handle
        return Chevron(up: DrawerMotion.progress(offset: offset))
            .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            .frame(width: 14, height: 6)
            .frame(width: 40, height: DisplayModePolicy.handleStrip)
            .background(Color(white: held ? 0.34 : 0.2), in: Capsule())
            .position(x: frame.width / 2, y: DrawerMotion.handleY(offset: offset))
            .frame(width: frame.width, height: frame.height)
            .contentShape(Rectangle())
            .onTapGesture { toggle() }
            .highPriorityGesture(swipe)
            .accessibilityElement()
            .accessibilityLabel("Controls")
            .accessibilityValue(state.hidden ? "Hidden" : "Shown")
            .accessibilityHint(state.hidden ? "Shows the controls" : "Hides the controls")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle() }
            .accessibilityAction(named: state.hidden ? "Show Controls" : "Hide Controls") { toggle() }
            .position(x: frame.midX, y: frame.midY)
    }

    /// Down at 0, flat halfway, up at 1.
    private struct Chevron: Shape {
        var up: CGFloat
        var animatableData: CGFloat { get { up } set { up = newValue } }
        func path(in r: CGRect) -> Path {
            Path { p in
                p.move(to: CGPoint(x: r.minX, y: r.minY + r.height * up))
                p.addLine(to: CGPoint(x: r.midX, y: r.maxY - r.height * up))
                p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * up))
            }
        }
    }

    private struct Below: Shape {
        var top: CGFloat
        func path(in rect: CGRect) -> Path { Path(CGRect(x: rect.minX, y: rect.minY + top, width: rect.width, height: max(rect.height - top, 0))) }
    }

    private func toggle() { state.set(hidden: !state.hidden, reduceMotion: reduceMotion) }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: DrawerMotion.slack, coordinateSpace: .named("session"))
            .updating($held) { now, held, _ in held = starts(now) }
            .onChanged { if starts($0) { drag = DrawerMotion.drag($0.translation.height) } }
            .onEnded { end in
                guard starts(end) else { return }
                let offset = DrawerMotion.offset(hidden: state.hidden, drag: DrawerMotion.drag(end.translation.height))
                let hide = DrawerMotion.settlesHidden(offset: offset, velocity: end.velocity.height)
                if hide == state.hidden {
                    withAnimation(DrawerState.animation(reduceMotion: reduceMotion)) { drag = 0 }
                } else {
                    let speed = DrawerMotion.springSpeed(offset: offset, velocity: end.velocity.height, hide: hide)
                    state.set(hidden: hide, speed: speed, reduceMotion: reduceMotion) { drag = 0 }
                }
            }
    }

    private func starts(_ drag: DragGesture.Value) -> Bool { DrawerMotion.starts(at: drag.startLocation.y - layout.bar.minY) }
}
