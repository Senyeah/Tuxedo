// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The control row as a drawer above the home bar's zone. Offsets are points down from the shown place. Pure, so tests run on macOS.
enum DrawerMotion {
    static let key = "tux.controls.barHidden"
    static let travel = DisplayModePolicy.barRow
    /// A thumb that rolls this far on a control still taps it.
    static let slack: CGFloat = 10

    /// A drag that starts in the home bar's zone belongs to the system. `y`: from the bar's top.
    static func starts(at y: CGFloat) -> Bool { y < DisplayModePolicy.barRow + DisplayModePolicy.homeClearance }

    /// The row's move for a finger's: it starts at 0, with no jump over the slack.
    static func drag(_ moved: CGFloat) -> CGFloat { moved > 0 ? max(moved - slack, 0) : min(moved + slack, 0) }

    /// 0 shown, 1 hidden: the handle turns and goes down into its strip with it.
    static func progress(offset: CGFloat) -> CGFloat { min(max(offset / travel, 0), 1) }

    /// The handle's middle, from the bar's top.
    static func handleY(offset: CGFloat) -> CGFloat {
        let row = DisplayModePolicy.barRow, strip = DisplayModePolicy.handleStrip
        return row / 2 + (row - strip) / 2 * progress(offset: offset)
    }

    /// The row under a finger that moved by `drag`. Past either end it follows less and less.
    static func offset(hidden: Bool, drag: CGFloat) -> CGFloat {
        let y = (hidden ? travel : 0) + drag
        if y < 0 { return -rubber(-y) }
        if y > travel { return travel + rubber(y - travel) }
        return y
    }

    private static func rubber(_ over: CGFloat) -> CGFloat {
        let most: CGFloat = 14
        return most * (1 - 1 / (over * 0.55 / most + 1))
    }

    /// Where the row goes when the finger lifts: as far as its speed (points each second, down is positive) would carry it.
    static func settlesHidden(offset: CGFloat, velocity: CGFloat) -> Bool {
        offset + velocity * 0.1 > travel / 2
    }

    /// The finger's speed as a spring takes it: the share of the way still to go, each second.
    static func springSpeed(offset: CGFloat, velocity: CGFloat, hide: Bool) -> CGFloat {
        let left = (hide ? travel : 0) - offset
        return abs(left) < 1 ? 0 : min(max(velocity / left, 0), 20)
    }

    /// The controls fade as they leave: hidden, none shows in the handle's strip.
    static func controlsOpacity(offset: CGFloat) -> Double {
        Double(min(max(1 - offset / (travel * 0.8), 0), 1))
    }
}
