// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Where finger touches go: the engine on the phone, the link on the iPad. x and y are 0...32767 of the picture.
protocol TouchSink: AnyObject {
    func touch(slot: Int, phase: Int, x: Int, y: Int)
    func touchFrame()
    func touchCancel()
}
