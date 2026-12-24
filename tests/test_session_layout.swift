// SPDX-License-Identifier: GPL-2.0-or-later
// Where the session's picture, pad, controls and tab go (ios/Tuxedo/Session/SessionGeometry.swift).
import Foundation
import CoreGraphics

nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ message: @autoclosure () -> String) {
    if !ok {
        failures += 1
        print("FAIL: \(message())")
    }
}

struct Phone {
    var name: String
    var size: CGSize
    var safe: DisplayInsets
}

let island = Phone(name: "island upright", size: CGSize(width: 402, height: 874), safe: DisplayInsets(top: 62, left: 0, bottom: 34, right: 0))
let islandSide = Phone(name: "island on its side", size: CGSize(width: 874, height: 402), safe: DisplayInsets(top: 0, left: 62, bottom: 20, right: 62))
let notch = Phone(name: "notch upright", size: CGSize(width: 390, height: 844), safe: DisplayInsets(top: 47, left: 0, bottom: 34, right: 0))
let notchSide = Phone(name: "notch on its side", size: CGSize(width: 844, height: 390), safe: DisplayInsets(top: 0, left: 47, bottom: 21, right: 47))
let plain = Phone(name: "no notch upright", size: CGSize(width: 375, height: 667), safe: DisplayInsets(top: 20))
let plainSide = Phone(name: "no notch on its side", size: CGSize(width: 667, height: 375), safe: .zero)
let pad = Phone(name: "iPad upright", size: CGSize(width: 820, height: 1180), safe: DisplayInsets(top: 24, left: 0, bottom: 20, right: 0))
let padSide = Phone(name: "iPad on its side", size: CGSize(width: 1180, height: 820), safe: DisplayInsets(top: 24, left: 0, bottom: 20, right: 0))
let phones = [island, islandSide, notch, notchSide, plain, plainSide, pad, padSide]

enum Kind: String, CaseIterable { case phoneLinux, fixed, external, console }

/// The input SessionView makes for a machine of `kind` on `p`.
func input(_ p: Phone, _ kind: Kind, full: Bool = false, whole: Bool = false, typing: Bool = false, cameraLeft: Bool = true, barHidden: Bool = false) -> SessionGeometry.Input {
    var safe = p.safe
    if typing { safe.bottom = 390 }
    let isPad = p.name.hasPrefix("iPad")
    var i = SessionGeometry.Input(full: p.size, safe: safe, windowBottom: p.safe.bottom, typing: typing, fullScreen: full, barHidden: barHidden,
                                  console: kind == .console, external: kind == .external, whole: whole, isPad: isPad,
                                  aspect: 16.0 / 9, scale: isPad ? 2 : 3, cameraLeft: cameraLeft)
    if kind == .phoneLinux {
        var held = p.safe
        held.bottom = safe.bottom
        let room = DisplayModePolicy.phoneRoom(window: p.size, safe: held, windowBottom: p.safe.bottom, whole: whole, controls: !full)
        let mode = DisplayModePolicy.phoneMode(window: p.size, insets: room, nativeScale: i.scale)
        i.native = DisplayModePolicy.framePoints(mode, contentsScale: i.scale)
        i.aspect = CGFloat(mode.w) / CGFloat(mode.h)
    }
    return i
}

func inside(_ a: CGRect, _ b: CGRect) -> Bool { b.insetBy(dx: -0.5, dy: -0.5).contains(a) }
/// Touching edges are not an overlap.
func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
    let x = a.intersection(b)
    return !x.isNull && x.width > 0.5 && x.height > 0.5
}

@main
struct SessionLayoutTests {
    static func main() {
        let screenOf = { (p: Phone) in CGRect(origin: .zero, size: p.size) }
        for p in phones {
            for kind in Kind.allCases {
                for (full, whole, cameraLeft) in [(false, false, true), (false, false, false), (true, false, true), (false, true, true), (true, true, false)] {
                    let g = SessionGeometry.make(input(p, kind, full: full, whole: whole && kind == .phoneLinux, cameraLeft: cameraLeft))
                    let n = "\(p.name), \(kind), full \(full), whole \(whole), camera \(cameraLeft ? "left" : "right")"
                    check(g.controls.count == (full ? 0 : 5), "\(n): \(g.controls.count) controls")
                    if kind != .external {
                        check(inside(g.screen, screenOf(p)), "\(n): the picture \(g.screen) is off the screen")
                        check(g.screen.width > 100 && g.screen.height > 90, "\(n): the picture is \(g.screen.size)")
                    }
                    for (k, c) in g.controls.enumerated() {
                        check(c.width >= 44 && c.height >= 44, "\(n): control \(k) is \(c.size)")
                        check(inside(c, screenOf(p)), "\(n): control \(k) \(c) is off the screen")
                        check(!overlaps(c, g.screen), "\(n): control \(k) \(c) covers the picture \(g.screen)")
                        if let area = g.pad, g.place == .bar { check(!overlaps(c, area), "\(n): control \(k) covers the pad \(area)") }
                        for other in g.controls.dropFirst(k + 1) { check(!overlaps(c, other), "\(n): controls overlap at \(c)") }
                        var safe = p.safe
                        safe.bottom = p.safe.bottom
                        if let camera = SessionGeometry.cameraZone(full: p.size, safe: safe, cameraLeft: cameraLeft) {
                            check(!overlaps(c, camera), "\(n): the camera \(camera) covers control \(k) \(c)")
                        }
                    }
                    if let area = g.pad {
                        check(inside(area, screenOf(p)), "\(n): the pad \(area) is off the screen")
                        check(!overlaps(area, g.screen) || kind == .external, "\(n): the pad covers the picture")
                        check(area.height >= 60, "\(n): the pad is \(area.height) high")
                    }
                    if g.place == .bar { check(g.bar.maxY == p.size.height && g.bar.height >= p.safe.bottom + 52 && (g.controls + [g.handle]).allSatisfy { g.bar.contains($0) && $0.minY == g.bar.minY }, "\(n): the bar is \(g.bar)")
                        // Nothing to touch in the home bar's zone or in the 8 points above it.
                        for c in g.controls + [g.handle] { check(c.maxY <= p.size.height - p.safe.bottom - 8, "\(n): \(c) is in the home bar's zone") }
                        check(g.handle.width >= 44 && g.handle.height >= 44 && !g.controls.contains { overlaps($0, g.handle) }, "\(n): the handle is \(g.handle)")
                    }
                }
            }
            // The keyboard does not move the phone's picture or the bar's room.
            let down = SessionGeometry.make(input(p, .phoneLinux)), up = SessionGeometry.make(input(p, .phoneLinux, typing: true))
            check(down.screen == up.screen, "\(p.name): the keyboard moved the picture from \(down.screen) to \(up.screen)")
            // The console ends above the keyboard.
            let console = SessionGeometry.make(input(p, .console, typing: true))
            check(console.screen.maxY <= p.size.height - 390 + 0.5 || console.screen.height == 100, "\(p.name): the keyboard covers the console \(console.screen)")
        }

        // The drawn numbers, on the island phone.
        let up = SessionGeometry.make(input(island, .phoneLinux))
        check(up.screen.minY >= 51 && up.screen.minY < 53 && up.screen.maxY <= 874 - 34 - 52 && up.bar.minY == 788, "upright: \(up.screen), bar \(up.bar)")
        for cameraLeft in [true, false] {
            let side = SessionGeometry.make(input(islandSide, .phoneLinux, cameraLeft: cameraLeft))
            check(side.screen.minX >= 62 && side.screen.maxX <= 812 && side.screen.height > 399, "on its side: \(side.screen)")
            check(side.controls.allSatisfy { cameraLeft ? $0.maxX <= 62 : $0.minX >= 812 }, "the rail is on the camera side: \(side.controls)")
        }
        // A notch fills its side: the rail stands in the other inset.
        check(SessionGeometry.make(input(notchSide, .phoneLinux, cameraLeft: true)).controls.allSatisfy { $0.minX >= 844 - 47 }, "notch left: rail right")
        check(SessionGeometry.make(input(notchSide, .phoneLinux, cameraLeft: false)).controls.allSatisfy { $0.maxX <= 47 }, "notch right: rail left")
        // Full screen gives the bar's room to the picture.
        check(SessionGeometry.make(input(island, .phoneLinux, full: true)).screen.height > up.screen.height + 50, "full screen is taller")
        // Whole screen: under the camera, and still above the bar.
        let whole = SessionGeometry.make(input(island, .phoneLinux, whole: true))
        check(whole.screen.minY < 1 && whole.screen.maxY <= 788 + 0.5, "whole screen: \(whole.screen)")
        // A fixed-size machine held upright has the pad under its picture.
        let fixed = SessionGeometry.make(input(island, .fixed))
        check(fixed.pad.map { $0.minY > fixed.screen.maxY && $0.maxY == 788 } == true && fixed.touch == fixed.screen, "fixed size: \(fixed)")

        // Zoom.
        check(SessionGeometry.zoomLevels == [1, 1.5, 2], "zoom levels")
        for p in phones {
            for kind in [Kind.phoneLinux, .fixed] {
                let g = SessionGeometry.make(input(p, kind))
                for zoom in SessionGeometry.zoomLevels {
                    for centre in [CGPoint(x: 0.5, y: 0.5), .zero, CGPoint(x: 1, y: 1)] {
                        let z = SessionGeometry.zoomed(picture: g.screen, room: g.room, zoom: CGFloat(zoom), centre: centre)
                        let n = "\(p.name), \(kind), zoom \(zoom) at \(centre)"
                        check(abs(z.screen.width - g.screen.width * zoom) < 0.01, "\(n): \(z.screen.width)")
                        check(inside(z.visible, z.screen) && inside(z.visible, g.room), "\(n): \(z.visible) in \(z.screen), room \(g.room)")
                        for c in g.controls { check(!overlaps(c, z.visible), "\(n): a control covers the zoomed view") }
                        if zoom == 1 { check(z.screen == g.screen && z.visible == g.screen, "\(n): off is the plain picture") }
                    }
                }
            }
        }
        // Two fingers move the view with them, and it stays on the picture.
        let z = SessionGeometry.zoomed(picture: up.screen, room: up.room, zoom: 2, centre: CGPoint(x: 0.5, y: 0.5))
        let moved = SessionGeometry.panned(CGPoint(x: 0.5, y: 0.5), by: CGSize(width: 40, height: 0), screen: z.screen, visible: z.visible)
        check(moved.x < 0.5 && moved.y == 0.5, "a pan to the right shows more of the left: \(moved)")
        let far = SessionGeometry.panned(moved, by: CGSize(width: 9999, height: 9999), screen: z.screen, visible: z.visible)
        check(far == CGPoint(x: z.visible.width / z.screen.width / 2, y: z.visible.height / z.screen.height / 2), "a pan stops at the picture's corner: \(far)")

        // The row swiped away: the pad and the console end at the handle's strip, phone Linux keeps its size, and the bar has not moved.
        for p in phones {
            for kind in Kind.allCases {
                let shown = SessionGeometry.make(input(p, kind)), hidden = SessionGeometry.make(input(p, kind, barHidden: true))
                let n = "\(p.name), \(kind), the row away"
                guard shown.place == .bar else {
                    check(hidden == shown, "\(n): a rail does not hide")
                    continue
                }
                check(hidden.bar == shown.bar && hidden.controls == shown.controls && hidden.handle == shown.handle, "\(n): the bar moved to \(hidden.bar)")
                let strip = CGRect(x: 0, y: hidden.bar.minY + 20, width: p.size.width, height: p.size.height)
                check(hidden.hiddenTop == (kind == .phoneLinux ? hidden.bar.minY : strip.minY), "\(n): the bar's touches start at \(hidden.hiddenTop)")
                check(strip.minY + 24 <= p.size.height - p.safe.bottom - 8, "\(n): the handle's strip is at \(strip.minY)")
                check(!overlaps(hidden.screen, strip), "\(n): the handle's strip covers the picture \(hidden.screen)")
                if let area = hidden.pad { check(!overlaps(area, strip) && area.maxY == strip.minY, "\(n): the pad \(area)") }
                if kind == .phoneLinux {
                    check(hidden.screen == shown.screen, "\(n): Linux's size changed")
                    continue
                }
                let gained = max(hidden.screen.height - shown.screen.height, (hidden.pad?.height ?? 0) - (shown.pad?.height ?? 0))
                check(gained >= 20 || p.name.hasPrefix("iPad"), "\(n): \(gained) points gained")
            }
        }

        // The tab of full screen: on an edge, on the screen, clear of the camera, and saved.
        for p in phones {
            for edge in [TabPlace.Edge.top, .left, .bottom, .right] {
                for along in [0.0, 0.3, 0.5, 0.9, 1.0] {
                    for cameraLeft in [true, false] {
                        let r = TabPlace(edge: edge, along: along).rect(full: p.size, safe: p.safe, windowBottom: p.safe.bottom, cameraLeft: cameraLeft)
                        let n = "\(p.name), tab \(edge) \(along)"
                        check(inside(r, screenOf(p)), "\(n): \(r) is off the screen")
                        check(min(r.width, r.height) >= 44, "\(n): \(r.size)")
                        if let camera = SessionGeometry.cameraZone(full: p.size, safe: p.safe, cameraLeft: cameraLeft) {
                            check(!overlaps(r, camera), "\(n): the camera covers it: \(r)")
                        }
                    }
                }
            }
        }
        check(TabPlace(edge: .bottom).rect(full: island.size, safe: island.safe, windowBottom: 34, cameraLeft: true).maxY == 832, "the tab at the bottom is clear of the home bar's zone")
        check(TabPlace.nearest(to: CGPoint(x: 5, y: 400), full: island.size).edge == .left, "nearest left")
        check(TabPlace.nearest(to: CGPoint(x: 200, y: 870), full: island.size).edge == .bottom, "nearest bottom")
        let saved = TabPlace(edge: .top, along: 0.25)
        check(TabPlace(text: saved.text) == saved, "the place is read back: \(saved.text)")
        check(TabPlace(text: "nonsense") == TabPlace(), "a bad value gives the default")

        // The console: 80 columns fit the width of a phone.
        for width in [363.0, 390, 418] {
            let size = ConsoleFont.size(width: width, scale: 3, largest: 11) { $0 * 0.6 }
            check((size * 0.6 * 3).rounded() / 3 * 80 <= width && size >= 6, "console text \(size) in \(width)")
        }
        check(ConsoleFont.size(width: 800, scale: 2, largest: 13) { $0 * 0.6 } == 13, "a wide screen keeps the largest size")

        if failures > 0 { print("test_session_layout: \(failures) failed"); exit(1) }
        print("test_session_layout: ok")
    }
}
