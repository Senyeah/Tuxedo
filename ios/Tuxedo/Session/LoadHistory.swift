// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import CoreGraphics

/// The last 10 seconds of one figure, 0 to 1. Pure, so tests run on macOS.
struct LoadHistory: Equatable {
    static let span: TimeInterval = 10
    static let interval: TimeInterval = 0.5
    /// A longer silence (the app was away) is a gap in the graph, not a straight line over it.
    static let gap: TimeInterval = 1.5

    struct Point: Equatable {
        var at: TimeInterval
        var value: Double
    }

    private(set) var points: [Point] = []

    var last: Double? { points.last?.value }

    mutating func add(_ value: Double, at now: TimeInterval) {
        guard value.isFinite else { return }
        if let last = points.last, now <= last.at { points = [] } // the clock went back: start again
        points.append(Point(at: now, value: min(max(value, 0), 1)))
        // One point older than the span stays, so the line reaches the left edge.
        while points.count > 1, points[1].at <= now - Self.span { points.removeFirst() }
    }

    /// The line in a box of `size`, newest at the right edge, one piece for each run without a gap.
    func lines(now: TimeInterval, in size: CGSize) -> [[CGPoint]] {
        var out: [[CGPoint]] = []
        var before: TimeInterval?
        for p in points {
            let at = CGPoint(x: size.width * (1 - (now - p.at) / Self.span), y: size.height * (1 - p.value))
            if let before, p.at - before <= Self.gap { out[out.count - 1].append(at) } else { out.append([at]) }
            before = p.at
        }
        return out.filter { $0.last!.x >= 0 }
    }
}

/// How busy the guest's own processors are.
enum GuestLoad {
    /// The share of all `cpus` that ran between two readings of the guest CPU threads' time. nil: no time passed.
    static func share(from a: [UInt64], to b: [UInt64], ms: Double, cpus: Int) -> Double? {
        guard ms > 1, cpus > 0 else { return nil }
        var busy = 0.0
        for (i, now) in b.enumerated() {
            let before = i < a.count ? a[i] : 0
            guard now >= before else { return nil } // a new machine counts again
            busy += Double(now - before)
        }
        return min(busy / (ms * Double(cpus)), 1)
    }
}

/// What the guest's kernel says of its memory.
struct GuestMemoryUse: Equatable {
    var totalMB: Int
    var availableMB: Int
    var usedMB: Int { max(totalMB - availableMB, 0) }
    var share: Double { totalMB > 0 ? Double(usedMB) / Double(totalMB) : 0 }

    static func gigabytes(_ mb: Int) -> String { String(format: "%.1f", Double(mb) / 1024) }
}
