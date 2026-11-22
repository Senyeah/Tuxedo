// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

extension VirtualMachine {
    /// What the disk file takes on flash.
    var bytesUsed: Int64 {
        Int64((try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }
}
