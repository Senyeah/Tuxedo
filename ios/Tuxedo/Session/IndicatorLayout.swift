// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// How much of itself an indicator shows in the room it has.
enum IndicatorStep: Equatable {
    /// Icon, graph and value in a row.
    case full
    case graphAndValue
    /// The graph over the value: a narrow, tall place.
    case stacked
    case graph
    case hidden

    static let side: CGFloat = 11, spacing: CGFloat = 5, icon: CGFloat = 15
    static let leastGraph: CGFloat = 24, mostGraph: CGFloat = 40
    static let height: CGFloat = 37, stackedHeight: CGFloat = 56

    /// `value`: the width of the widest value at the present text size.
    static func fit(_ room: CGSize, value: CGFloat) -> IndicatorStep {
        guard room.height >= 24 else { return .hidden }
        let row = side * 2 + leastGraph + spacing + value
        if room.width >= row + icon + spacing { return .full }
        if room.width >= row { return .graphAndValue }
        if room.height >= stackedHeight, room.width >= value + 8 { return .stacked }
        return room.width >= side * 2 + leastGraph ? .graph : .hidden
    }

    /// The capsule's own size in that room: no wider than its content needs.
    func size(in room: CGSize, value: CGFloat) -> CGSize {
        switch self {
        case .full:
            return CGSize(width: min(room.width, Self.side * 2 + Self.icon + Self.mostGraph + value + Self.spacing * 2), height: min(room.height, Self.height))
        case .graphAndValue:
            return CGSize(width: min(room.width, Self.side * 2 + Self.mostGraph + Self.spacing + value), height: min(room.height, Self.height))
        case .stacked: return CGSize(width: room.width, height: Self.stackedHeight)
        case .graph: return CGSize(width: min(room.width, Self.side * 2 + Self.mostGraph), height: min(room.height, Self.height))
        case .hidden: return .zero
        }
    }
}

extension SessionGeometry {
    /// A capsule needs an edge only where something besides the app's black is behind it. `surfaces`: the picture and the pad.
    static func earNeedsEdge(_ capsule: CGRect, over surfaces: [CGRect]) -> Bool {
        surfaces.contains { let common = $0.intersection(capsule); return !common.isNull && common.width > 0.5 && common.height > 0.5 }
    }

    /// What is drawn that is not the app's black. `visible`: the picture as the zoom shows it. A pad for an external screen keeps to the safe area.
    func surfaces(visible: CGRect, full: CGSize, safe: DisplayInsets) -> [CGRect] {
        let free = CGRect(x: safe.left, y: safe.top, width: max(full.width - safe.left - safe.right, 0), height: max(full.height - safe.top - safe.bottom, 0))
        return [visible, pad.map { $0.intersection(free) } ?? .null].filter { !$0.isEmpty }
    }

    /// Between an indicator and the island, and between two of them.
    static let earGap: CGFloat = 8
    /// From the screen's edge: a capsule this far in follows the display's corner.
    static let earMargin: CGFloat = 16

    /// The free places beside the camera, or nil when there are none. `camera`: what the system says the island or the
    /// notch takes; without it (before iOS 27.1) the longest one is assumed.
    static func ears(full: CGSize, safe: DisplayInsets, camera: CGRect?, whole: Bool, fullScreen: Bool, cameraLeft: Bool) -> (left: CGRect, right: CGRect)? {
        if full.width > full.height {
            // On its side with an island, the inset across from the rail is empty.
            guard !fullScreen, DisplayModePolicy.isLowLandscape(full), max(safe.left, safe.right) >= 54 else { return nil }
            let inset = cameraLeft ? safe.right : safe.left
            let x = (cameraLeft ? full.width - inset : 0) + 4, width = inset - 8, height = IndicatorStep.stackedHeight
            guard width > 0 else { return nil }
            return (CGRect(x: x, y: full.height / 2 - earGap / 2 - height, width: width, height: height),
                    CGRect(x: x, y: full.height / 2 + earGap / 2, width: width, height: height))
        }
        guard safe.top >= 44, full.width < 500, !whole else { return nil }
        let island = safe.top >= 54
        var hole = CGRect(x: (full.width - (island ? islandLength : notchLength)) / 2, y: island ? safe.top - DisplayModePolicy.islandTrim - IndicatorStep.height : 0,
                          width: island ? islandLength : notchLength, height: IndicatorStep.height)
        // A region that is not in the middle of the top edge is not the camera.
        if let camera, camera.minY < safe.top, camera.width < full.width / 2 + 40, abs(camera.midX - full.width / 2) < 20 { hole = camera }
        let height = min(IndicatorStep.height, safe.top - 8)
        let y = island ? min(hole.midY - height / 2, safe.top - DisplayModePolicy.islandTrim - height) : (safe.top - height) / 2
        let width = hole.minX - earGap - earMargin
        guard width > 0 else { return nil }
        return (CGRect(x: earMargin, y: y, width: width, height: height),
                CGRect(x: full.width - earMargin - width, y: y, width: width, height: height))
    }
}
