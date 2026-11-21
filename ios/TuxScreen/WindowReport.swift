// SPDX-License-Identifier: GPL-2.0-or-later
import UIKit

/// What the scene and its window look like now, as one log line. It shows which windowing case the next run is in.
struct WindowReport {
    var text: String
    var fillsScreen: Bool
    /// effectiveGeometry.isInterfaceOrientationLocked. Per the UIKit header the system locks only for a centred, screen-sized scene.
    var orientationLocked: Bool

    private static func size(_ s: CGSize) -> String { String(format: "%.1fx%.1f", s.width, s.height) }
    private static func rect(_ r: CGRect) -> String { String(format: "(%.1f,%.1f %.1fx%.1f)", r.minX, r.minY, r.width, r.height) }

    private static func orientation(_ o: UIInterfaceOrientation) -> String {
        switch o {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        default: return "unknown"
        }
    }

    private static func state(_ s: UIScene.ActivationState) -> String {
        switch s {
        case .unattached: return "unattached"
        case .foregroundActive: return "foregroundActive"
        case .foregroundInactive: return "foregroundInactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    @MainActor
    static func make(scene: UIWindowScene, window: UIWindow?) -> WindowReport {
        let bounds: CGRect
        if #available(iOS 26.0, *) { bounds = scene.effectiveGeometry.coordinateSpace.bounds } else { bounds = scene.coordinateSpace.bounds }
        let screen = scene.screen
        let fills = WindowFit.fillsScreen(window: bounds.size, screen: screen.bounds.size)
        var orientationLocked = false
        var parts = [
            "scene=\(rect(bounds))",
            "screen=\(size(screen.bounds.size)) native=\(size(screen.nativeBounds.size)) scale=\(screen.scale)",
            "windowFillsScreen=\(fills)",
            "window=\(window.map { rect($0.frame) } ?? "none")",
        ]
        if let w = window {
            let i = w.safeAreaInsets
            parts.append(String(format: "safeArea=(t%.1f l%.1f b%.1f r%.1f)", i.top, i.left, i.bottom, i.right))
        }
        let io: UIInterfaceOrientation
        if #available(iOS 26.0, *) { io = scene.effectiveGeometry.interfaceOrientation } else { io = scene.interfaceOrientation }
        parts.append("orientation=\(orientation(io))")
        parts.append("activation=\(state(scene.activationState))")
        if let r = scene.sizeRestrictions {
            parts.append("sizeRestrictions min=\(size(r.minimumSize)) max=\(size(r.maximumSize))")
        } else {
            parts.append("sizeRestrictions=nil")
        }
        if #available(iOS 26.0, *) {
            let g = scene.effectiveGeometry
            parts.append("effective bounds=\(rect(g.coordinateSpace.bounds)) interactivelyResizing=\(g.isInteractivelyResizing) orientationLocked=\(g.isInterfaceOrientationLocked)")
            orientationLocked = g.isInterfaceOrientationLocked
        }
        let t = scene.traitCollection
        parts.append("sizeClass=\(t.horizontalSizeClass.rawValue)/\(t.verticalSizeClass.rawValue)")
        return WindowReport(text: parts.joined(separator: " "), fillsScreen: fills, orientationLocked: orientationLocked)
    }
}
