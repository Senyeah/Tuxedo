// SPDX-License-Identifier: GPL-2.0-or-later
// The indicators beside the camera (LoadHistory, IndicatorLayout) and the control row's drawer (DrawerMotion).
import Foundation
import CoreGraphics

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ message: @autoclosure () -> String) {
    if !ok {
        failures += 1
        print("FAIL: \(message())")
    }
}

@main
struct SessionIndicatorTests {
    static func main() {
        history()
        load()
        steps()
        places()
        edges()
        drawer()
        if failures > 0 { print("test_session_indicators: \(failures) failed"); exit(1) }
        print("test_session_indicators: ok")
    }

    static func history() {
        let box = CGSize(width: 40, height: 20)
        var h = LoadHistory()
        check(h.last == nil && h.lines(now: 0, in: box).isEmpty, "empty")
        for k in 0...60 { h.add(Double(k % 2), at: 100 + Double(k) * 0.5) } // 30 seconds
        check(h.points.count <= 22, "10 seconds stay: \(h.points.count) points")
        check(h.points[0].at <= 120 && h.points[1].at > 120, "one older point stays: \(h.points[0].at)")
        let line = h.lines(now: 130, in: box)
        check(line.count == 1, "one piece: \(line.count)")
        check(line[0].last == CGPoint(x: 40, y: 20), "the newest is at the right: \(line[0].last!)")
        check(line[0].first!.x <= 0, "the line reaches the left edge: \(line[0].first!.x)")
        check(line[0].allSatisfy { $0.y >= 0 && $0.y <= 20 }, "inside the box")
        // Away for 4 seconds: a gap.
        h.add(0.5, at: 134)
        h.add(0.5, at: 134.5)
        check(h.lines(now: 134.5, in: box).count == 2, "a gap is not drawn over")
        // Values stay in range, bad ones are left out, and a clock that went back starts again.
        h.add(7, at: 135)
        check(h.last == 1, "clamped")
        h.add(.nan, at: 135.5)
        check(h.points.last?.at == 135, "not a number")
        h.add(0.2, at: 3)
        check(h.points == [.init(at: 3, value: 0.2)], "the clock went back")
        h.add(0.3, at: 60)
        check(h.lines(now: 60, in: box).count == 1, "nothing older than the span is drawn")
    }

    static func load() {
        check(GuestLoad.share(from: [0, 0, 0, 0], to: [500, 0, 0, 0], ms: 500, cpus: 4) == 0.25, "one of four")
        check(GuestLoad.share(from: [0, 0], to: [510, 505], ms: 500, cpus: 2) == 1, "at most all")
        check(GuestLoad.share(from: [100], to: [100, 250], ms: 500, cpus: 2) == 0.25, "a processor that came later")
        check(GuestLoad.share(from: [100, 100], to: [5, 5], ms: 500, cpus: 2) == nil, "a new machine")
        check(GuestLoad.share(from: [0], to: [1], ms: 0, cpus: 1) == nil && GuestLoad.share(from: [0], to: [1], ms: 9, cpus: 0) == nil, "nothing to divide by")
        let use = GuestMemoryUse(totalMB: 4096, availableMB: 3072)
        check(use.usedMB == 1024 && use.share == 0.25 && GuestMemoryUse.gigabytes(use.usedMB) == "1.0", "memory: \(use)")
        check(GuestMemoryUse(totalMB: 0, availableMB: 0).share == 0, "no total")
    }

    static func steps() {
        let value: CGFloat = 44
        var seen: [IndicatorStep] = []
        for width in stride(from: CGFloat(150), through: 0, by: -1) {
            let room = CGSize(width: width, height: 37), step = IndicatorStep.fit(room, value: value)
            if seen.last != step { seen.append(step) }
            let size = step.size(in: room, value: value)
            check(size.width <= room.width && size.height <= room.height, "\(step) of \(size) in \(room)")
            if step == .full { check(size.width >= 22 + 15 + 24 + 10 + value, "the full one holds its parts at \(width)") }
        }
        check(seen == [.full, .graphAndValue, .graph, .hidden], "the steps as the room gets less: \(seen)")
        check(IndicatorStep.fit(CGSize(width: 54, height: 56), value: value) == .stacked, "a narrow, tall place")
        check(IndicatorStep.fit(CGSize(width: 150, height: 18), value: value) == .hidden, "a low place")
        // Larger text takes the icon first, then the value.
        check(IndicatorStep.fit(CGSize(width: 129, height: 37), value: 44) == .full, "usual text")
        check(IndicatorStep.fit(CGSize(width: 129, height: 37), value: 70) == .graphAndValue, "large text")
        check(IndicatorStep.fit(CGSize(width: 111, height: 37), value: 70) == .graph, "large text, less room")
    }

    static func places() {
        struct Phone { var name: String, full: CGSize, safe: DisplayInsets, camera: CGRect?, step: IndicatorStep }
        func upright(_ name: String, _ w: CGFloat, _ h: CGFloat, top: CGFloat, camera: CGRect? = nil, _ step: IndicatorStep) -> Phone {
            Phone(name: name, full: CGSize(width: w, height: h), safe: DisplayInsets(top: top, left: 0, bottom: 34, right: 0), camera: camera, step: step)
        }
        let phones = [
            upright("a short island, measured", 402, 874, top: 62, camera: CGRect(x: 153, y: 14, width: 95, height: 37), .full),
            upright("a long island, not measured", 402, 874, top: 62, .graphAndValue),
            upright("a long island, 393 wide", 393, 852, top: 59, .graphAndValue),
            upright("a wide phone", 440, 956, top: 62, .full),
            upright("a notch", 390, 844, top: 47, .graph),
            upright("a notch, 375 wide", 375, 812, top: 50, .graph),
        ]
        for p in phones {
            guard let e = SessionGeometry.ears(full: p.full, safe: p.safe, camera: p.camera, whole: false, fullScreen: false, cameraLeft: true) else {
                check(false, "\(p.name): no places")
                continue
            }
            let island = p.safe.top >= 54
            let hole = p.camera ?? CGRect(x: (p.full.width - (island ? 126 : 210)) / 2, y: 0, width: island ? 126 : 210, height: 30)
            check(e.left.maxX <= hole.minX - 6 && e.right.minX >= hole.maxX + 6, "\(p.name): \(e) meets the camera \(hole)")
            check(e.left.minX >= 12 && e.right.maxX <= p.full.width - 12, "\(p.name): \(e) meets the edge")
            check(e.left.width == e.right.width && abs(e.left.minX - (p.full.width - e.right.maxX)) < 0.01, "\(p.name): both sides are alike")
            let room = DisplayModePolicy.phoneRoom(window: p.full, safe: p.safe, windowBottom: 34, whole: false, controls: true)
            check(e.left.minY >= 0 && e.left.maxY <= room.top, "\(p.name): \(e.left) covers the picture at \(room.top)")
            check(IndicatorStep.fit(e.left.size, value: 44) == p.step, "\(p.name): \(IndicatorStep.fit(e.left.size, value: 44)) in \(e.left.size)")
        }
        // On its side: across from the rail, clear of the picture.
        let side = CGSize(width: 874, height: 402), safe = DisplayInsets(top: 0, left: 62, bottom: 20, right: 62)
        for cameraLeft in [true, false] {
            let e = SessionGeometry.ears(full: side, safe: safe, camera: nil, whole: false, fullScreen: false, cameraLeft: cameraLeft)!
            check(cameraLeft ? e.left.minX >= 812 && e.left.maxX <= 874 : e.left.minX >= 0 && e.left.maxX <= 62, "on its side: \(e)")
            check(!e.left.intersects(e.right) && e.left.minY > 62 && e.right.maxY < 402 - 62, "on its side: \(e)")
            check(IndicatorStep.fit(e.left.size, value: 44) == .stacked, "on its side: \(e.left.size)")
        }
        // None: a small screen, an iPad, the whole screen, full screen or a notch on its side.
        func none(_ full: CGSize, _ safe: DisplayInsets, whole: Bool = false, fullScreen: Bool = false) -> Bool {
            SessionGeometry.ears(full: full, safe: safe, camera: nil, whole: whole, fullScreen: fullScreen, cameraLeft: true) == nil
        }
        check(none(CGSize(width: 375, height: 667), DisplayInsets(top: 20)), "a home button")
        check(none(CGSize(width: 820, height: 1180), DisplayInsets(top: 24, left: 0, bottom: 20, right: 0)), "an iPad")
        check(none(phones[0].full, phones[0].safe, whole: true), "the whole screen")
        check(none(side, safe, fullScreen: true), "full screen on its side")
        check(none(CGSize(width: 844, height: 390), DisplayInsets(top: 0, left: 47, bottom: 21, right: 47)), "a notch on its side")
        // A region across the top is not the camera.
        func left(_ camera: CGRect?) -> CGRect {
            SessionGeometry.ears(full: phones[1].full, safe: phones[1].safe, camera: camera, whole: false, fullScreen: false, cameraLeft: true)!.left
        }
        check(left(CGRect(x: 0, y: 0, width: 402, height: 20)) == left(nil), "a region across the top is not the camera")
    }

    /// A capsule has an edge only over something that is not the app's black.
    static func edges() {
        let full = CGSize(width: 402, height: 874), safe = DisplayInsets(top: 62, left: 0, bottom: 34, right: 0)
        let side = CGSize(width: 874, height: 402), sideSafe = DisplayInsets(top: 0, left: 62, bottom: 20, right: 62)
        func edge(_ full: CGSize, _ safe: DisplayInsets, native: Bool = false, external: Bool = false, console: Bool = false, fullScreen: Bool = false, zoom: CGFloat = 1, stale: CGSize? = nil) -> [Bool] {
            var i = SessionGeometry.Input(full: full, safe: safe, windowBottom: safe.bottom, fullScreen: fullScreen, console: console, external: external, aspect: 16.0 / 9)
            if native {
                let room = DisplayModePolicy.phoneRoom(window: full, safe: safe, windowBottom: safe.bottom, whole: false, controls: !fullScreen)
                i.native = stale ?? DisplayModePolicy.framePoints(DisplayModePolicy.phoneMode(window: full, insets: room, nativeScale: 3), contentsScale: 3)
            }
            let g = SessionGeometry.make(i)
            let visible = SessionGeometry.zoomed(picture: g.screen, room: g.room, zoom: zoom, centre: CGPoint(x: 0.5, y: 0.5)).visible
            let ears = SessionGeometry.ears(full: full, safe: safe, camera: nil, whole: false, fullScreen: fullScreen, cameraLeft: true)!
            return [ears.left, ears.right].map { SessionGeometry.earNeedsEdge($0, over: g.surfaces(visible: visible, full: full, safe: safe)) }
        }
        for (f, s) in [(full, safe), (side, sideSafe)] {
            for zoom in [CGFloat(1), 2] {
                check(edge(f, s, native: true, zoom: zoom) == [false, false] && edge(f, s, zoom: zoom) == [false, false], "over black: \(f), zoom \(zoom)")
            }
            check(edge(f, s, external: true) == [false, false] && edge(f, s, console: true) == [false, false], "the pad and the console: \(f)")
        }
        check(edge(full, safe, native: true, fullScreen: true) == [false, false], "full screen")
        // The picture of full screen, until Linux takes the size with the bar.
        check(edge(full, safe, native: true, stale: CGSize(width: 400, height: 821)) == [true, true], "a picture too tall for its room")
        let ear = CGRect(x: 16, y: 14, width: 129, height: 37)
        check(!SessionGeometry.earNeedsEdge(ear, over: [CGRect(x: 0, y: 51, width: 402, height: 700), .null]), "touching is not over")
        check(SessionGeometry.earNeedsEdge(ear, over: [CGRect(x: 100, y: 0, width: 402, height: 700)]), "half over the picture")
    }

    static func drawer() {
        let travel = DrawerMotion.travel
        check(DrawerMotion.offset(hidden: false, drag: 0) == 0 && DrawerMotion.offset(hidden: true, drag: 0) == travel, "at rest")
        check(DrawerMotion.offset(hidden: false, drag: 20) == 20 && DrawerMotion.offset(hidden: true, drag: -20) == travel - 20, "it follows the finger")
        for drag in [CGFloat(30), 200, 2000] {
            let up = DrawerMotion.offset(hidden: false, drag: -drag), down = DrawerMotion.offset(hidden: true, drag: drag)
            check(up < 0 && up > -14 && down > travel && down < travel + 14, "past the end by \(drag): \(up), \(down)")
        }
        check(DrawerMotion.offset(hidden: false, drag: -60) < DrawerMotion.offset(hidden: false, drag: -30), "it still follows past the end")
        check(!DrawerMotion.settlesHidden(offset: travel * 0.4, velocity: 0) && DrawerMotion.settlesHidden(offset: travel * 0.6, velocity: 0), "a slow drag goes to the nearer end")
        check(DrawerMotion.settlesHidden(offset: 8, velocity: 350) && !DrawerMotion.settlesHidden(offset: travel - 8, velocity: -350), "a short flick is enough")
        check(!DrawerMotion.settlesHidden(offset: travel * 0.8, velocity: -400), "a flick back wins over the place")
        check(DrawerMotion.springSpeed(offset: 4, velocity: 400, hide: true) == 10, "the spring goes on with the finger's speed")
        check(DrawerMotion.springSpeed(offset: 40, velocity: -400, hide: false) == 10, "...up too")
        check(DrawerMotion.springSpeed(offset: 40, velocity: 400, hide: false) == 0 && DrawerMotion.springSpeed(offset: travel, velocity: 900, hide: true) == 0, "no speed away from the end")
        check(DrawerMotion.drag(8) == 0 && DrawerMotion.drag(-8) == 0 && DrawerMotion.drag(30) == 20 && DrawerMotion.drag(-30) == -20, "a thumb that rolls does not move the row")
        check(DrawerMotion.starts(at: 0) && DrawerMotion.starts(at: 51) && !DrawerMotion.starts(at: 52), "a drag from the home bar's zone is the system's")
        for offset in [CGFloat(-10), 0, 22, travel, travel + 10] {
            let y = DrawerMotion.handleY(offset: offset)
            check(y >= 12 && y <= DisplayModePolicy.barRow - 12, "the handle stays in the row: \(y)")
        }
        check(DrawerMotion.handleY(offset: travel) == DisplayModePolicy.barRow - DisplayModePolicy.handleStrip / 2, "hidden, the handle is in its strip")
        check(DrawerMotion.controlsOpacity(offset: 0) == 1 && DrawerMotion.controlsOpacity(offset: travel) == 0, "the controls fade")
    }
}
