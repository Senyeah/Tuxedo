// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Advanced (pushed from Settings): the way Linux is allowed, speed, and diagnostics. No catalogue address field (the address is built in).
struct AdvancedSettingsScreen: View {
    @ObservedObject private var jit = JITCoordinator.shared
    @AppStorage(JITCoordinator.autoEnableKey) private var jitAtLaunch = false
    @AppStorage(EngineTuning.fastFlushKey) private var fastFlush = true
    @AppStorage(EngineTuning.wfiSpinKey) private var wfiSpin = false
    @AppStorage(EngineTuning.superblocksKey) private var superblocks = false
    @AppStorage(JITBootstrap.codeCacheKey) private var codeCacheMB = JITBootstrap.defaultCodeCacheMB

    var body: some View {
        Form {
            Section {
                Picker("Method", selection: $jit.method) {
                    ForEach(JITMethod.allCases) { Text($0.title).tag($0) }
                }.adaptivePicker()
                Toggle(isOn: $jitAtLaunch) { Captioned("Allow Linux When Tuxedo Opens", "Asks the built-in helper at launch.") }
                Button("Set Up Linux Again") { jit.showSetup = true }
            } footer: {
                Text(jit.method == .automatic ? jit.automaticDescription : "Tuxedo uses \(jit.method.title).")
            }
            Section {
                Toggle(isOn: $fastFlush) { Captioned("Faster Disk Writes", "Applies at the next start; a power loss can lose recent writes.") }
                Toggle(isOn: $wfiSpin) { Captioned("Quicker Wake From Idle", "Applies at the next start; uses more battery.") }
                Toggle(isOn: $superblocks) { Captioned("Faster Processing", "Experimental and may be less stable; applies at the next start.") }
                Picker("Code Cache", selection: $codeCacheMB) {
                    Text("1 GB").tag(1024)
                    Text("1.5 GB").tag(1536)
                }.adaptivePicker()
                Text("Applies when Tuxedo next opens; 1 GB helps if Linux stops starting.")
                    .font(.footnote).foregroundStyle(.secondary)
                LabeledContent("In Use", value: "\(MemoryAmount.text(Int(JITBootstrap.jitBytes >> 20))) GB")
            } header: { Text("Speed").textCase(nil) }
            Section {
                ShareLink(item: TuxLog.logFileURL) { Label("Share Log", systemImage: "square.and.arrow.up") }
                LabeledContent("Startup Overrides", value: "tux-env.txt in Files")
            } header: { Text("Diagnostics").textCase(nil) }
            footer: {
                Text("The log has machine names, iPad names and file paths.")
            }
        }
        .readableWidth()
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }
}
