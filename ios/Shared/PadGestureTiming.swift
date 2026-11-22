// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The times and distances of the trackpad's gestures. The phone's pad and the iPad's trackpad use the same ones.
enum PadGestureTiming {
    /// A finger that stays this long presses the left button: moving then drags.
    static let holdTime: TimeInterval = 0.4
    /// A tap is shorter than this.
    static let tapTime: TimeInterval = 0.3
    /// A tap moves less than this, in points.
    static let tapDistance: CGFloat = 8
    /// Four fingers that tap together show the controls: they may take twice as long and move three times as far.
    static let revealTime: TimeInterval = tapTime * 2
    static let revealDistance: CGFloat = tapDistance * 3
}
