// SPDX-License-Identifier: GPL-2.0-or-later
import CoreGraphics
import Foundation
import QuartzCore
import UIKit

/// The guest's cursor, drawn by the iPad above the video. A layer takes no touches.
/// Messages come on the connection's queue and the layer changes on the main thread, with the newest position only.
final class CursorOverlay: @unchecked Sendable {
    let layer = CALayer()

    private struct State {
        var generation = -1 // the link this accepts; -1: none
        var image: CGImage?
        var serial: UInt32 = 0
        var width = 0, height = 0
        var move: (x: Int32, y: Int32, visible: Bool, serial: UInt32)?
        var scheduled = false
        var images = 0, moves = 0
        var loggedImage = false
        // The picture, from the view. Main thread writes it.
        var active = false
        var scanout = CGSize.zero
        var picture = CGRect.zero
        var screenScale: CGFloat = 2
    }

    private let lock = NSLock()
    private var state = State()
    /// Main thread only.
    private var appliedImage: CGImage?

    init() {
        layer.zPosition = 100
        layer.isHidden = true
        layer.anchorPoint = .zero
        layer.contentsGravity = .resize
        layer.minificationFilter = .linear
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(), "frame": NSNull()]
    }

    /// Cursor images and moves received, for the stats line.
    var counts: (images: Int, moves: Int) {
        lock.lock(); defer { lock.unlock() }
        return (state.images, state.moves)
    }

    /// A new link. Main thread.
    func begin(_ generation: Int) {
        locked { $0 = State(generation: generation, active: $0.active, scanout: $0.scanout, picture: $0.picture, screenScale: $0.screenScale) }
        apply()
    }

    /// The link is gone: the cursor goes. Main thread.
    func end() {
        locked { $0 = State(generation: -1, active: false, scanout: $0.scanout, picture: $0.picture, screenScale: $0.screenScale) }
        apply()
    }

    /// The picture's place in the view, and whether it shows. Main thread.
    func setPicture(active: Bool, scanout: CGSize, picture: CGRect, screenScale: CGFloat) {
        locked {
            $0.active = active
            $0.scanout = scanout
            $0.picture = picture
            $0.screenScale = screenScale
        }
        apply()
    }

    /// Takes a cursor message and returns true. Any other message returns false. Any thread; no wait.
    func receive(_ m: LinkMessage, generation: Int) -> Bool {
        switch m {
        case let .cursorImage(serial, w, h, hotX, hotY, bgra):
            let image = Self.makeImage(width: Int(w), height: Int(h), bgra: bgra)
            var first = false
            var schedule = false
            locked { s in
                guard s.generation == generation else { return }
                s.images += 1
                s.image = image
                s.serial = serial
                s.width = Int(w)
                s.height = Int(h)
                first = !s.loggedImage
                s.loggedImage = true
                schedule = Self.take(&s)
            }
            if first { ScreenLog.log("cursor", "image serial=\(serial) \(w)x\(h) hot=\(hotX),\(hotY)") }
            if schedule { DispatchQueue.main.async { self.apply() } }
            return true
        case let .cursorMove(x, y, visible, serial):
            var schedule = false
            locked { s in
                guard s.generation == generation else { return }
                s.moves += 1
                s.move = (x, y, visible, serial)
                schedule = Self.take(&s)
            }
            if schedule { DispatchQueue.main.async { self.apply() } }
            return true
        default:
            return false
        }
    }

    // MARK: private

    /// True when the caller must queue an apply: none waits yet.
    private static func take(_ s: inout State) -> Bool {
        if s.scheduled { return false }
        s.scheduled = true
        return true
    }

    private func locked(_ body: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&state)
    }

    private static func makeImage(width: Int, height: Int, bgra: Data) -> CGImage? {
        guard let provider = CGDataProvider(data: bgra as CFData) else { return nil }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Main thread: puts the layer where the newest state says.
    private func apply() {
        lock.lock()
        state.scheduled = false
        let s = state
        lock.unlock()
        var frame: CGRect?
        if s.active, let m = s.move, m.visible, s.image != nil, m.serial == s.serial {
            frame = CursorMapping.frame(x: m.x, y: m.y, width: s.width, height: s.height, scanout: s.scanout, picture: s.picture, screenScale: s.screenScale)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let frame else {
            layer.isHidden = true
            return
        }
        if appliedImage !== s.image {
            appliedImage = s.image
            layer.contents = s.image
        }
        layer.contentsScale = s.screenScale
        let nearest = CursorMapping.usesNearest(frame: frame, imageWidth: s.width, screenScale: s.screenScale)
        layer.magnificationFilter = nearest ? .nearest : .linear
        layer.minificationFilter = .linear
        layer.frame = frame
        layer.isHidden = false
    }
}
