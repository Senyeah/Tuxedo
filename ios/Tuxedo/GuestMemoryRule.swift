// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The engine's room rule for guest RAM (SHARED 3.12), the same one GuestMemory.prepare applies at start.
enum GuestMemoryRule {
    /// The engine rounds down to this.
    static let stepMB: UInt64 = 512
    /// Below this the start is refused.
    static let leastMB: UInt64 = 1024
    /// Free storage kept back for the system and the machine's other files.
    static let reserveBytes: Int64 = 2 << 30
    /// Address space kept back from the largest mapping.
    static let mappingReserveMB: UInt64 = 512

    struct Plan: Equatable {
        var askedMB: Int
        /// What the engine gives the guest.
        var ramMB: UInt64
        /// Free storage minus the reserve, in MB. UInt64.max when the free figure is unknown.
        var storageRoomMB: UInt64
        /// The largest mapping minus its reserve.
        var mappingRoomMB: UInt64
        var refused: Bool { ramMB < GuestMemoryRule.leastMB }
        /// The asked amount is cut by the room.
        var cut: Bool { ramMB < UInt64(max(askedMB, 0)) }
    }

    /// `free`: free storage in bytes; 0 or less means unknown (no cut). `largestMappingMB`: tux_largest_mapping_mb.
    static func plan(askedMB: Int, free: Int64, largestMappingMB: UInt64) -> Plan {
        let storage = free > 0 ? UInt64(max(free - reserveBytes, 0)) >> 20 : UInt64.max
        let mapping = largestMappingMB > mappingReserveMB ? largestMappingMB - mappingReserveMB : 0
        let ram = min(UInt64(max(askedMB, 0)), storage, mapping) / stepMB * stepMB
        return Plan(askedMB: askedMB, ramMB: ram, storageRoomMB: storage, mappingRoomMB: mapping)
    }
}

/// The most a swap disk may take, the storage half of the rule; the engine then cuts it to the address space it finds.
enum SwapDiskRule {
    static let capMB: UInt64 = 16 << 10
    static let leastMB: UInt64 = 256
    static let stepMB: UInt64 = 64

    /// `free`: free storage in bytes (0 or less: unknown, no disk). `ramMB`: guest RAM, which can fill a file of its own.
    static func maxMB(free: Int64, ramMB: UInt64) -> UInt64 {
        guard free > 0 else { return 0 }
        let room = UInt64(max(free - GuestMemoryRule.reserveBytes, 0)) >> 20
        let mb = min(room > ramMB ? room - ramMB : 0, capMB) / stepMB * stepMB
        return mb >= leastMB ? mb : 0
    }
}
