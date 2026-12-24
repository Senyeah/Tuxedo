// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// Where everything of the session goes, in points from the device's top left corner. Pure, so tests run on macOS.
struct SessionGeometry: Equatable {
    struct Input: Equatable {
        var full: CGSize
        /// SwiftUI's safe area: the bottom also holds the keyboard while it is up.
        var safe: DisplayInsets
        /// The window's own bottom inset: the home bar.
        var windowBottom: CGFloat
        var typing = false
        var fullScreen = false
        /// The control row is hidden: the pad, the console and a scaled picture end at the handle's strip. Phone Linux keeps its size.
        var barHidden = false
        var console = false
        /// Linux is on another screen: the phone is all pad.
        var external = false
        var whole = false
        var isPad = false
        /// The guest's shape.
        var aspect: CGFloat
        /// Phone Linux: the guest's size in points, drawn 1:1.
        var native: CGSize?
        /// Pixels for each point, for whole-pixel places.
        var scale: CGFloat = 3
        var cameraLeft = true
    }

    /// The guest's picture at no zoom.
    var screen = CGRect.zero
    /// The most the zoomed picture may take.
    var room = CGRect.zero
    /// What is a trackpad or a touch surface besides the pad.
    var touch = CGRect.zero
    /// The pad, if one shows: below a fixed-size picture, or the whole phone.
    var pad: CGRect?
    /// The picture has no card edge: it fills its place.
    var fillsPhone = true
    var place = ControlsPlace.bar
    /// The bar's background, down to the screen's edge, as it is with its row shown. Zero with no bar.
    var bar = CGRect.zero
    /// The five controls, in their order. Empty in full screen.
    var controls: [CGRect] = []
    /// The handle's touch area, at the end of the row. It is the same with the row hidden.
    var handle = CGRect.zero
    /// Where the bar's own touches start with the row hidden: nothing else is below this.
    var hiddenTop: CGFloat = 0

    static let controlCount = 5
    static let handleWidth: CGFloat = 52, handleMargin: CGFloat = 8
    /// The island or the notch along a side, with a little room.
    static let islandLength: CGFloat = 130
    static let notchLength: CGFloat = 214

    static func make(_ i: Input) -> SessionGeometry {
        var g = SessionGeometry()
        let full = i.full
        let landscape = full.width > full.height
        let controls = !i.fullScreen
        var safe = i.safe
        safe.bottom = i.windowBottom
        g.place = DisplayModePolicy.controlsPlace(window: full, safe: safe, controls: controls)
        func room(hidden: Bool) -> CGFloat { DisplayModePolicy.barRoom(windowBottom: i.windowBottom, hidden: hidden) }
        let below = g.place == .bar ? room(hidden: i.barHidden) : 0
        if g.place == .bar {
            let height = room(hidden: false)
            g.bar = CGRect(x: 0, y: full.height - height, width: full.width, height: height)
            g.handle = CGRect(x: full.width - handleMargin - handleWidth, y: g.bar.minY, width: handleWidth, height: DisplayModePolicy.barRow)
            g.hiddenTop = i.native != nil && !i.console && !i.external ? g.bar.minY : full.height - room(hidden: true)
            let w = g.handle.minX / CGFloat(controlCount)
            g.controls = (0..<controlCount).map { CGRect(x: CGFloat($0) * w, y: g.bar.minY, width: w, height: DisplayModePolicy.barRow) }
        } else if case .rail(let kind) = g.place {
            g.controls = rail(kind, full: full, safe: safe, cameraLeft: i.cameraLeft)
        }
        // The sides a low landscape screen keeps free for the rail.
        var left: CGFloat = 0, right: CGFloat = 0
        if case .rail(let kind) = g.place {
            switch kind {
            case .island, .notch: (left, right) = (safe.left, safe.right)
            case .plain: (left, right) = (safe.left, max(safe.right, DisplayModePolicy.railWidth))
            }
        }
        g.touch = CGRect(origin: .zero, size: full)

        if i.external && !i.console {
            // PadLayout keeps clear of the side insets itself; only a plain rail needs room.
            var width = full.width
            if g.place == .rail(.plain) { width -= right }
            g.pad = CGRect(x: 0, y: 0, width: width, height: max(full.height - below, 0))
            g.screen = .zero
        } else if i.console {
            let bottom = max(i.safe.bottom, g.place == .bar ? below : i.windowBottom)
            let top = landscape ? i.safe.top : i.safe.top + 2
            let l = max(left, landscape ? i.safe.left : 6), r = max(right, landscape ? i.safe.right : 6)
            g.screen = CGRect(x: l, y: top, width: full.width - l - r, height: max(full.height - bottom - top, 100))
        } else if let native = i.native {
            // Whole pixels, so a guest pixel is a layer pixel. The room is phoneRoom's, as for the guest's size.
            let room = DisplayModePolicy.phoneRoom(window: full, safe: safe, windowBottom: i.windowBottom, whole: i.whole, controls: controls)
            let w = full.width - room.left - room.right, h = full.height - room.top - room.bottom
            g.screen = CGRect(x: ((room.left + (w - native.width) / 2) * i.scale).rounded() / i.scale,
                              y: ((room.top + (h - native.height) / 2) * i.scale).rounded() / i.scale,
                              width: native.width, height: native.height)
            g.room = CGRect(x: room.left, y: room.top, width: w, height: h).union(g.screen)
        } else if landscape, full.height >= 600 {
            // An iPad, or a window on one: above the bar, and above the keyboard while it is up.
            let top = i.typing ? i.safe.top : 0
            let height = i.typing ? full.height - i.safe.bottom - top - 8 : full.height - below
            // An iPad keeps clear of its side insets; a big iPhone (iPhone Duo) fills edge to edge.
            let side = i.isPad ? 2 * max(i.safe.left, i.safe.right) : 0
            g.screen = fit(i.aspect, in: CGRect(x: side / 2, y: top, width: full.width - side, height: max(height, 200)))
        } else if landscape {
            // Phones wider than the guest fill the height, with room to spare beside the camera.
            g.screen = fit(i.aspect, in: CGRect(x: left, y: 0, width: full.width - left - right, height: full.height))
            g.room = CGRect(x: left, y: 0, width: full.width - left - right, height: full.height)
        } else {
            let top = i.safe.top + 6
            let bottom = full.height - (g.place == .bar ? below : i.windowBottom)
            let width = full.width - 16
            // At least 60 points stay for the pad.
            g.screen = fit(i.aspect, in: CGRect(x: 8, y: top, width: width, height: min(width / i.aspect, bottom - top - 70)))
            g.screen.origin.y = top
            g.touch = g.screen
            g.fillsPhone = false
            let padTop = g.screen.maxY + 10
            // In full screen the pad's view reaches the edge, where it stands clear of the home bar by itself.
            let end = g.place == .bar ? bottom : full.height
            g.pad = CGRect(x: 0, y: padTop, width: full.width, height: max(end - padTop, 60))
        }
        if i.console { g.touch = g.screen; g.fillsPhone = false }
        if g.room == .zero { g.room = g.screen }
        return g
    }

    /// The largest box of `aspect` (width over height), centred in `box`.
    static func fit(_ aspect: CGFloat, in box: CGRect) -> CGRect {
        let height = min(box.height, box.width / aspect), width = height * aspect
        return CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
    }

    // MARK: The rail

    static func railX(_ kind: ControlsPlace.Rail, full: CGSize, safe: DisplayInsets, cameraLeft: Bool) -> (x: CGFloat, width: CGFloat) {
        switch kind {
        case .island:
            let inset = cameraLeft ? safe.left : safe.right
            return (cameraLeft ? 0 : full.width - inset, inset)
        case .notch: // opposite the notch
            let inset = cameraLeft ? safe.right : safe.left
            return (cameraLeft ? full.width - inset : 0, inset)
        case .plain:
            let inset = max(safe.right, DisplayModePolicy.railWidth)
            return (full.width - inset, inset)
        }
    }

    private static func rail(_ kind: ControlsPlace.Rail, full: CGSize, safe: DisplayInsets, cameraLeft: Bool) -> [CGRect] {
        let strip = railX(kind, full: full, safe: safe, cameraLeft: cameraLeft)
        let width = min(strip.width, 54), x = strip.x + (strip.width - width) / 2
        func box(_ y: CGFloat, _ height: CGFloat) -> CGRect { CGRect(x: x, y: y, width: width, height: height) }
        if kind == .island {
            // Machines and Keyboard above the camera, the other three below it.
            let span = (full.height - islandLength) / 2
            let upper = min(max((span - 20) / 2, 44), 54)
            let lower = min(max((span - 2) / 3, 44), 54)
            return [box(16, upper), box(16 + upper + 4, upper),
                    box(full.height - 2 - 3 * lower, lower), box(full.height - 2 - 2 * lower, lower), box(full.height - 2 - lower, lower)]
        }
        let step = min((full.height - 16) / CGFloat(controlCount), 60)
        let top = (full.height - step * CGFloat(controlCount)) / 2
        return (0..<controlCount).map { box(top + CGFloat($0) * step, step) }
    }

    /// What the camera takes of a side edge while the phone is on its side.
    static func cameraZone(full: CGSize, safe: DisplayInsets, cameraLeft: Bool) -> CGRect? {
        guard DisplayModePolicy.isLowLandscape(full) else { return nil }
        let inset = cameraLeft ? safe.left : safe.right
        guard inset >= 44 else { return nil }
        let length = inset >= 54 ? islandLength : notchLength
        return CGRect(x: cameraLeft ? 0 : full.width - inset, y: (full.height - length) / 2, width: inset, height: length)
    }

    // MARK: Zoom

    static let zoomLevels: [Double] = [1, 1.5, 2]

    /// The zoomed picture, and the part of the room that shows it. `centre`: the wanted middle, 0...1 of the picture.
    static func zoomed(picture: CGRect, room: CGRect, zoom: CGFloat, centre: CGPoint) -> (screen: CGRect, visible: CGRect) {
        guard zoom > 1, picture.width > 0, picture.height > 0 else { return (picture, picture) }
        let size = CGSize(width: picture.width * zoom, height: picture.height * zoom)
        let w = min(size.width, room.width), h = min(size.height, room.height)
        let visible = CGRect(x: min(max(picture.midX - w / 2, room.minX), room.maxX - w),
                             y: min(max(picture.midY - h / 2, room.minY), room.maxY - h), width: w, height: h)
        let c = clamped(centre, shown: CGSize(width: w / size.width, height: h / size.height))
        return (CGRect(x: visible.midX - c.x * size.width, y: visible.midY - c.y * size.height, width: size.width, height: size.height), visible)
    }

    /// Keeps the shown part inside the picture. `shown`: the share of the picture in view.
    static func clamped(_ c: CGPoint, shown: CGSize) -> CGPoint {
        CGPoint(x: min(max(c.x, shown.width / 2), 1 - shown.width / 2), y: min(max(c.y, shown.height / 2), 1 - shown.height / 2))
    }

    /// Two fingers moved by `delta` points: the picture moves with them.
    static func panned(_ centre: CGPoint, by delta: CGSize, screen: CGRect, visible: CGRect) -> CGPoint {
        guard screen.width > 0, screen.height > 0 else { return centre }
        let shown = CGSize(width: visible.width / screen.width, height: visible.height / screen.height)
        let now = clamped(centre, shown: shown)
        return clamped(CGPoint(x: now.x - delta.width / screen.width, y: now.y - delta.height / screen.height), shown: shown)
    }
}

/// Where the tab of full screen stays: an edge, and how far along it.
struct TabPlace: Equatable {
    enum Edge: String { case top, left, bottom, right }
    var edge = Edge.right
    var along: CGFloat = 0.51

    static let key = "tux.controls.tabPlace"
    static let thickness: CGFloat = 44, length: CGFloat = 72
    private static let corner: CGFloat = 60

    var text: String { "\(edge.rawValue),\(String(format: "%.3f", Double(along)))" }

    init(edge: Edge = .right, along: CGFloat = 0.51) { (self.edge, self.along) = (edge, along) }

    init(text: String) {
        let p = text.split(separator: ",")
        guard p.count == 2, let edge = Edge(rawValue: String(p[0])), let along = Double(p[1]), along.isFinite else { self.init(); return }
        self.init(edge: edge, along: CGFloat(min(max(along, 0), 1)))
    }

    /// The tab's touch area. It stays off the corners and the camera.
    func rect(full: CGSize, safe: DisplayInsets, windowBottom: CGFloat, cameraLeft: Bool) -> CGRect {
        let t = Self.thickness, n = Self.length
        func slide(_ total: CGFloat) -> CGFloat { min(max(along * total - n / 2, Self.corner), max(total - Self.corner - n, Self.corner)) }
        switch edge {
        case .top: return CGRect(x: slide(full.width), y: full.height > full.width ? safe.top : 0, width: n, height: t)
        case .bottom: return CGRect(x: slide(full.width), y: full.height - windowBottom - DisplayModePolicy.homeClearance - t, width: n, height: t)
        case .left, .right:
            var r = CGRect(x: edge == .left ? 0 : full.width - t, y: slide(full.height), width: t, height: n)
            if let camera = SessionGeometry.cameraZone(full: full, safe: safe, cameraLeft: cameraLeft), camera.intersects(r) {
                r.origin.y = r.midY < camera.midY ? camera.minY - n : camera.maxY
            }
            return r
        }
    }

    /// The place for a finger at `p`: the nearest edge.
    static func nearest(to p: CGPoint, full: CGSize) -> TabPlace {
        let distances: [(Edge, CGFloat)] = [(.right, full.width - p.x), (.left, p.x), (.bottom, full.height - p.y), (.top, p.y)]
        let edge = distances.min { $0.1 < $1.1 }!.0
        let along = edge == .top || edge == .bottom ? p.x / max(full.width, 1) : p.y / max(full.height, 1)
        return TabPlace(edge: edge, along: min(max(along, 0), 1))
    }
}

/// The console's text size: the largest at which 80 columns fit the width.
enum ConsoleFont {
    /// `advance`: a character's width at a size. SwiftTerm rounds it to whole pixels.
    static func size(width: CGFloat, scale: CGFloat, largest: CGFloat, advance: (CGFloat) -> CGFloat) -> CGFloat {
        var size = largest
        while size > 6, (advance(size) * scale).rounded() / scale * 80 > width { size -= 0.25 }
        return size
    }
}
