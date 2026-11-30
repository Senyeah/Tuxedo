// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// GuestMemoryRule: the engine's memory rule as one pure function (SHARED 3.12): the smallest of the asked amount, free
// storage minus 2 GB, and the largest mapping minus 512 MB, rounded down to 0.5 GB; below 1 GB the start is refused.
@main
struct GuestMemoryRuleTests {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool) {
        if !ok {
            print("FAIL \(what)")
            failures += 1
        }
    }

    static let gib: Int64 = 1 << 30

    /// What Machines.swift's GuestMemory.prepare computed before the rule moved (copied as it was): the code is the truth.
    static func legacy(asked: Int, free: Int64, reach: UInt64) -> UInt64 {
        let room = free > 0 ? UInt64(max(free - (2 << 30), 0)) >> 20 : UInt64.max
        return min(UInt64(asked), room, reach > 512 ? reach - 512 : 0) / 512 * 512
    }

    static func ram(_ asked: Int, _ free: Int64, _ reach: UInt64) -> UInt64 { GuestMemoryRule.plan(askedMB: asked, free: free, largestMappingMB: reach).ramMB }

    static func main() {
        check("the constants", GuestMemoryRule.stepMB == 512 && GuestMemoryRule.leastMB == 1024 && GuestMemoryRule.reserveBytes == 2 * gib && GuestMemoryRule.mappingReserveMB == 512)

        // nothing cuts it
        let easy = GuestMemoryRule.plan(askedMB: 4096, free: 100 * gib, largestMappingMB: 16896)
        check("plenty of room", easy.ramMB == 4096 && !easy.refused && !easy.cut)

        // free storage minus 2 GB
        check("5 GB free leaves 3 GB", ram(4096, 5 * gib, 16896) == 3072)
        check("exactly 2 GB free leaves nothing", ram(4096, 2 * gib, 16896) == 0 && GuestMemoryRule.plan(askedMB: 4096, free: 2 * gib, largestMappingMB: 16896).refused)
        check("less than 2 GB free leaves nothing", ram(4096, 1 * gib, 16896) == 0)
        check("3 GB free leaves exactly 1 GB: allowed", ram(4096, 3 * gib, 16896) == 1024 && !GuestMemoryRule.plan(askedMB: 4096, free: 3 * gib, largestMappingMB: 16896).refused)
        check("a byte under 3 GB free: 1 MB short, rounds to 512 and is refused", ram(4096, 3 * gib - 1, 16896) == 512 && GuestMemoryRule.plan(askedMB: 4096, free: 3 * gib - 1, largestMappingMB: 16896).refused)
        check("3.5 GB free leaves 1.5 GB", ram(4096, 3 * gib + 512 * (1 << 20), 16896) == 1536)
        check("the cut is reported", GuestMemoryRule.plan(askedMB: 4096, free: 5 * gib, largestMappingMB: 16896).cut)

        // the largest mapping minus 512 MB
        check("a 16896 mapping leaves 16384", ram(16384, 200 * gib, 16896) == 16384)
        check("a 16384 mapping leaves 15872", ram(16384, 200 * gib, 16384) == 15872)
        check("a 1536 mapping leaves 1024", ram(8192, 200 * gib, 1536) == 1024)
        check("a 1024 mapping leaves 512 and is refused", ram(8192, 200 * gib, 1024) == 512 && GuestMemoryRule.plan(askedMB: 8192, free: 200 * gib, largestMappingMB: 1024).refused)
        check("a 512 mapping leaves nothing", ram(8192, 200 * gib, 512) == 0)
        check("no mapping at all leaves nothing", ram(8192, 200 * gib, 0) == 0)
        check("513 leaves 1 MB, which rounds to 0", ram(8192, 200 * gib, 513) == 0)
        check("the mapping room is mapping minus 512", GuestMemoryRule.plan(askedMB: 1, free: 0, largestMappingMB: 2048).mappingRoomMB == 1536
              && GuestMemoryRule.plan(askedMB: 1, free: 0, largestMappingMB: 100).mappingRoomMB == 0)

        // rounding down to 0.5 GB
        check("1700 rounds to 1536", ram(1700, 100 * gib, 16896) == 1536)
        check("1536 stays", ram(1536, 100 * gib, 16896) == 1536)
        check("1535 rounds to 1024", ram(1535, 100 * gib, 16896) == 1024)
        check("1023 rounds to 512: refused", ram(1023, 100 * gib, 16896) == 512 && GuestMemoryRule.plan(askedMB: 1023, free: 100 * gib, largestMappingMB: 16896).refused)
        check("1024 is the least that starts", !GuestMemoryRule.plan(askedMB: 1024, free: 100 * gib, largestMappingMB: 16896).refused)
        check("0 and negative ask for nothing", ram(0, 100 * gib, 16896) == 0 && ram(-5, 100 * gib, 16896) == 0)

        // free storage unknown: no cut from storage
        check("0 free means unknown", ram(4096, 0, 16896) == 4096 && GuestMemoryRule.plan(askedMB: 4096, free: 0, largestMappingMB: 16896).storageRoomMB == UInt64.max)
        check("a negative free means unknown", ram(4096, -1, 16896) == 4096)
        check("unknown storage still obeys the mapping", ram(4096, 0, 2048) == 1536)

        // the plan keeps what it was asked
        check("the plan names the ask", GuestMemoryRule.plan(askedMB: 3000, free: 100 * gib, largestMappingMB: 16896).askedMB == 3000)

        // the same answer as the code that was there, over a grid
        var checked = 0
        for asked in [0, 512, 1023, 1024, 1025, 1536, 2048, 3000, 4096, 6144, 8192, 16384, 99999] {
            for free: Int64 in [-5, 0, 1, gib, 2 * gib - 1, 2 * gib, 2 * gib + 1, 3 * gib - 1, 3 * gib, 4 * gib, 6 * gib + 7, 64 * gib] {
                for reach: UInt64 in [0, 1, 512, 513, 1024, 1536, 4096, 8192, 16384, 16896] {
                    let now = ram(asked, free, reach), before = legacy(asked: asked, free: free, reach: reach)
                    if now != before { check("same as before: asked \(asked) free \(free) reach \(reach): \(now) vs \(before)", false) }
                    checked += 1
                }
            }
        }
        check("the grid ran", checked == 13 * 12 * 10)

        // the swap disk: free storage less the reserve and guest RAM, at most 16 GB, in 64 MB steps, at least 256 MB
        check("swap: unknown storage gives none", SwapDiskRule.maxMB(free: 0, ramMB: 4096) == 0)
        check("swap: a big disk is capped", SwapDiskRule.maxMB(free: 200 * gib, ramMB: 6144) == 16384)
        check("swap: RAM and the reserve come first", SwapDiskRule.maxMB(free: 10 * gib, ramMB: 4096) == 4096)
        check("swap: rounded down to 64 MB", SwapDiskRule.maxMB(free: 2 * gib + 1000 << 20, ramMB: 0) == 960)
        check("swap: under 256 MB is none", SwapDiskRule.maxMB(free: 2 * gib + 200 << 20, ramMB: 0) == 0)
        check("swap: RAM bigger than the room is none", SwapDiskRule.maxMB(free: 3 * gib, ramMB: 4096) == 0)

        if failures > 0 { exit(1) }
        print("guest memory rule: ok")
    }
}
