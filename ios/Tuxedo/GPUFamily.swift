// SPDX-License-Identifier: GPL-2.0-or-later
import Metal

/// What the device's GPU can do, for the log: the Vulkan drivers choose features by Apple GPU family (docs/gl4-vulkan-research.md).
enum GPUFamily {
    static var summary: String {
        guard let d = MTLCreateSystemDefaultDevice() else { return "no Metal device" }
        // Raw values, so a family newer than the SDK's names still shows.
        let apple = (1...16).last { n in MTLGPUFamily(rawValue: 1000 + n).map(d.supportsFamily) ?? false } ?? 0
        let metal = (1...4).filter { n in MTLGPUFamily(rawValue: 5000 + n).map(d.supportsFamily) ?? false }
        return "\(d.name): Apple GPU family \(apple); Metal \(metal.map { String($0 + 2) }.joined(separator: ", "));"
            + " working set \(d.recommendedMaxWorkingSetSize >> 20) MB; largest buffer \(d.maxBufferLength >> 20) MB"
    }
}
