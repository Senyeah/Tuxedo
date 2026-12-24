// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Engine (pushed from Settings): the live figures, the speed switches, and the way Linux is allowed.
struct EngineScreen: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var screen = ExternalScreenReport.shared
    @AppStorage(EngineTuning.fastFlushKey) private var fastFlush = true
    @AppStorage(EngineTuning.wfiSpinKey) private var wfiSpin = false
    @AppStorage(EngineTuning.superblocksKey) private var superblocks = false
    #if TUX_VULKAN
    @AppStorage(EngineTuning.vulkanKey) private var vulkan = false
    #endif
    @AppStorage(JITBootstrap.codeCacheKey) private var codeCacheMB = JITBootstrap.defaultCodeCacheMB

    var body: some View {
        Form {
            now
            externalDisplay
            group("Speed", footer: "All three apply after restart.") {
                Toggle(isOn: $fastFlush) { Captioned("Faster Disk Writes", "A power loss can lose recent writes") }
                Toggle(isOn: $wfiSpin) { Captioned("Quicker Wake From Idle", "Uses more battery") }
                Toggle(isOn: $superblocks) { Captioned("Faster Processing", "Experimental, can be unstable") }
            }
            #if TUX_VULKAN
            if EngineTuning.vulkanDriver != nil {
                group("Graphics", footer: "Applies at the next machine start. A GPU driver fault ends Tuxedo and the machine.") {
                    Toggle(isOn: $vulkan) { Captioned("Vulkan", "Experimental, Venus on KosmicKrisp, 1 GB limit") }
                }
            }
            #endif
            group(nil, footer: jit.method == .automatic ? jit.automaticDescription : "Tuxedo uses \(Self.title(jit.method)).") {
                Picker("How Linux Is Allowed", selection: $jit.method) {
                    ForEach(JITMethod.allCases) { Text(Self.title($0)).tag($0) }
                }
                .pickerStyle(.navigationLink)
                Button("Set Up Again") { jit.showSetup = true }
            }
            Section { LabeledContent("Startup Overrides", value: "tux-env.txt in Files") }
        }
        .readableWidth()
        .navigationTitle("Engine")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { screen.refresh() }
    }

    private static func title(_ method: JITMethod) -> String { method == .builtIn ? "Built-in helper" : method.title }

    /// The size in use now differs from the choice until Tuxedo opens again.
    private var cacheCaption: String {
        let inUse = Int(JITBootstrap.jitBytes >> 20)
        let note = "1 GB helps if Linux stops starting. After Tuxedo reopens"
        return inUse == (codeCacheMB == 1536 ? 1536 : 1024) ? note : "\(note), now \(MemoryAmount.text(inUse)) GB"
    }

    private var now: some View {
        group("Now", footer: Entitlements.increasedMemory ? nil : "Reinstall Tuxedo with extra memory to raise this limit.") {
            Picker(selection: $codeCacheMB) {
                Text("1 GB").tag(1024)
                Text("1.5 GB").tag(1536)
            } label: { Captioned("Code Cache", cacheCaption) }
            .pickerStyle(.navigationLink)
            LabeledContent("Extra Memory", value: Entitlements.increasedMemory ? "On" : "Off")
            LabeledContent("Memory Limit", value: SizeText.reading(UInt64(max(Entitlements.memoryLimitAtLaunch, 0))))
            LabeledContent("Free for Tuxedo", value: SizeText.reading(UInt64(max(tux_available_memory(), 0))))
        }
    }

    private var externalDisplay: some View {
        group("External Display", footer: screen.facts == nil ? nil : "iOS does not tell apps the display's name or model.") {
            if let f = screen.facts {
                LabeledContent("Screen", value: "\(DisplayReportPolicy.size(f.mode)) px, \(f.hz) Hz")
                if f.native != f.mode { LabeledContent("Panel", value: "\(DisplayReportPolicy.size(f.native)) px") }
                if let range = DisplayReportPolicy.modeRange(f.modes) { LabeledContent("It Offers", value: range) }
                if f.overscan != .zero { LabeledContent("Overscan", value: "The screen cuts off part of the picture") }
                if let g = screen.guest {
                    LabeledContent("Linux", value: "\(DisplayReportPolicy.size(g.mode)), scale \(Int(g.scale))")
                    Text(DisplayReportPolicy.coverage(guest: g.mode, facts: f)).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("No machine is running on it.").foregroundStyle(.secondary)
                }
            } else {
                Text("No external display is connected.").foregroundStyle(.secondary)
            }
        }
    }
}
