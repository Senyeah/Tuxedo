// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Counts the peer-to-peer (AWDL) objects the process made. Only the JIT lookup makes them: the screen link never does.
final class LinkNetRegistry {
    static let shared = LinkNetRegistry()

    private let lock = NSLock()
    private var everUsed = 0

    /// Peer-to-peer objects made since launch.
    var p2pEverUsed: Int {
        lock.lock(); defer { lock.unlock() }
        return everUsed
    }

    func noteP2PObject() {
        lock.lock(); everUsed += 1; lock.unlock()
    }
}
