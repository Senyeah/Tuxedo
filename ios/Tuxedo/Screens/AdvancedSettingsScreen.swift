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
            group("Speed", footer: "All three apply at the next machine start.") {
                Toggle(isOn: $fastFlush) { Captioned("Barrier Flush", "F_BARRIERFSYNC in place of fsync. Power loss can drop the last writes") }
                Toggle(isOn: $wfiSpin) { Captioned("WFI Spin", "An idle vCPU polls for 50 µs before it sleeps. Uses more power") }
                Toggle(isOn: $superblocks) { Captioned("Superblocks", "Blocks run past conditional branches. On an M4 Pro, 0 to 2% faster with 23% more code") }
            }
            #if TUX_VULKAN
            if EngineTuning.vulkanDriver != nil {
                group("Graphics", footer: "Applies at the next machine start. A GPU driver fault ends Tuxedo and the machine.") {
                    Toggle(isOn: $vulkan) { Captioned("Vulkan", "Experimental. Venus on KosmicKrisp with a 1 GB memory cap") }
                }
            }
            #endif
            group(nil, footer: jit.method == .automatic ? jit.automaticDescription : "Selected method: \(Self.title(jit.method)).") {
                Picker("JIT Method", selection: $jit.method) {
                    ForEach(JITMethod.allCases) { Text(Self.title($0)).tag($0) }
                }
                .pickerStyle(.navigationLink)
                Button("Set Up JIT Again") { jit.showSetup = true }
            }
            Section { LabeledContent("Engine Overrides", value: "tux-env.txt in Files") }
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
        let note = "A full cache is flushed and retranslated. Applies at the next app launch"
        return inUse == (codeCacheMB == 1536 ? 1536 : 1024) ? note : "\(note), \(MemoryAmount.text(inUse)) GB until then"
    }

    private var now: some View {
        group("Memory", footer: Entitlements.increasedMemory ? nil : "Signing with the increased-memory-limit entitlement raises this limit.") {
            Picker(selection: $codeCacheMB) {
                Text("1 GB").tag(1024)
                Text("1.5 GB").tag(1536)
            } label: { Captioned("JIT Code Cache", cacheCaption) }
            .pickerStyle(.navigationLink)
            LabeledContent("Increased Memory Limit", value: Entitlements.increasedMemory ? "On" : "Off")
            LabeledContent("Limit at App Launch", value: SizeText.reading(UInt64(max(Entitlements.memoryLimitAtLaunch, 0))))
            LabeledContent("Available Now", value: SizeText.reading(UInt64(max(tux_available_memory(), 0))))
        }
    }

    private var externalDisplay: some View {
        group("External Display", footer: screen.facts == nil ? nil : "iOS gives apps no display name or model.") {
            if let f = screen.facts {
                LabeledContent("Current Mode", value: "\(DisplayReportPolicy.size(f.mode)) px, \(f.hz) Hz")
                if f.native != f.mode { LabeledContent("Native Size", value: "\(DisplayReportPolicy.size(f.native)) px") }
                if let range = DisplayReportPolicy.modeRange(f.modes) { LabeledContent("Modes", value: range) }
                if f.overscan != .zero { LabeledContent("Overscan", value: "The display crops the edges") }
                if let g = screen.guest {
                    LabeledContent("Linux", value: "\(DisplayReportPolicy.size(g.mode)), scale \(Int(g.scale))")
                    Text(DisplayReportPolicy.coverage(guest: g.mode, facts: f)).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("No machine uses this display.").foregroundStyle(.secondary)
                }
            } else {
                Text("No external display is connected.").foregroundStyle(.secondary)
            }
        }
    }
}
