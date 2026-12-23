// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// Whether the control row is swiped away. It stays across machines and launches.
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

/// The control row under the picture, with a grabber like the home bar. It follows the finger down and up.
/// Everything here takes its touches: none reaches Linux.
struct ControlsDrawer: View {
    @ObservedObject var state: DrawerState
    var controls: [SessionControl]
    /// The controls' places and the bar's, with the row shown.
    var frames: [CGRect]
    var bar: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Here and not in the session's view: a drag lays out nothing else.
    @State private var drag: CGFloat = 0
    @GestureState private var held = false

    @ViewBuilder var body: some View {
        let offset = DrawerMotion.offset(hidden: state.hidden, drag: drag)
        ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous)
                .fill(Color.black)
                .frame(width: bar.width, height: bar.height + 40) // the spring may lift it past its place
            grabber
                .frame(width: bar.width, height: DrawerMotion.grabberHeight)
                .accessibilityElement(children: .ignore)
                .accessibilityHidden(true)
            SessionControls(controls: controls, frames: frames.map { $0.offsetBy(dx: -bar.minX, dy: -bar.minY) }, named: true)
                .frame(width: bar.width, height: bar.height, alignment: .topLeading)
                .opacity(DrawerMotion.controlsOpacity(offset: offset))
                .transaction { if reduceMotion { $0.animation = .easeInOut(duration: 0.2) } }
                .geometryGroup() // the fade is for the opacity only: the place changes at once
                .allowsHitTesting(!state.hidden)
                .accessibilityHidden(state.hidden)
        }
        .frame(width: bar.width, height: bar.height, alignment: .top)
        .contentShape(Rectangle())
        .highPriorityGesture(swipe)
        .onChange(of: held) { _, now in // a cancelled drag has no end
            if !now, drag != 0 { withAnimation(DrawerState.animation(reduceMotion: reduceMotion)) { drag = 0 } }
        }
        .offset(y: offset)
        .position(x: bar.midX, y: bar.midY)
        spokenGrabber
    }

    /// Apart from the drawn one: inside the bar its frame became the whole bar's, which ends below the screen, and VoiceOver lost it.
    private var spokenGrabber: some View {
        Color.clear
            .frame(width: bar.width, height: DrawerMotion.grabberHeight)
            .accessibilityElement()
            .accessibilityLabel("Controls")
            .accessibilityValue(state.hidden ? "Hidden" : "Shown")
            .accessibilityHint(state.hidden ? "Shows the controls" : "Hides the controls")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle() }
            .accessibilityAction(named: state.hidden ? "Show Controls" : "Hide Controls") { toggle() }
            .allowsHitTesting(false)
            .position(x: bar.midX, y: bar.minY + DrawerMotion.grabberHeight / 2 + DrawerMotion.offset(hidden: state.hidden, drag: 0))
    }

    private var grabber: some View {
        Capsule()
            .fill(Color.white.opacity(held ? 0.75 : 0.5))
            .frame(width: 134, height: 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { toggle() }
    }

    private func toggle() { state.set(hidden: !state.hidden, reduceMotion: reduceMotion) }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("session"))
            .updating($held) { _, held, _ in held = true }
            .onChanged { drag = $0.translation.height }
            .onEnded { end in
                let offset = DrawerMotion.offset(hidden: state.hidden, drag: end.translation.height)
                let hide = DrawerMotion.settlesHidden(offset: offset, velocity: end.velocity.height)
                if hide == state.hidden {
                    withAnimation(DrawerState.animation(reduceMotion: reduceMotion)) { drag = 0 }
                } else {
                    let speed = DrawerMotion.springSpeed(offset: offset, velocity: end.velocity.height, hide: hide)
                    state.set(hidden: hide, speed: speed, reduceMotion: reduceMotion) { drag = 0 }
                }
            }
    }
}
