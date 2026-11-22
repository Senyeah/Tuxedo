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
    @State private var showSetup = false

    var body: some View {
        Form {
            Section {} footer: { Text("Change these only when asked to, or when a machine does not run well.") }
            Section {
                Picker("Method", selection: $jit.method) {
                    ForEach(JITMethod.allCases) { Text($0.title).tag($0) }
                }
                Toggle(isOn: $jitAtLaunch) { captioned("Allow Linux When Tuxedo Opens", "Asks the built-in helper for permission at launch.") }
                Button("Set Up Linux Again") { showSetup = true }
            } header: { Text("Set Up Linux").textCase(nil) }
            footer: {
                Text(jit.method == .automatic ? jit.automaticDescription : "Tuxedo uses \(jit.method.title).")
            }
            Section {
                Toggle(isOn: $fastFlush) { captioned("Faster Disk Writes", "A power loss can lose the last writes.") }
                Toggle(isOn: $wfiSpin) { captioned("Quicker Wake From Idle", "Uses more battery.") }
                Toggle(isOn: $superblocks) { captioned("Faster Processing", "Experimental. Can make machines less stable.") }
                Picker("Code Cache", selection: $codeCacheMB) {
                    Text("1 GB").tag(1024)
                    Text("1.5 GB").tag(1536)
                }
                LabeledContent("In Use", value: "\(MemoryAmount.text(Int(JITBootstrap.jitBytes >> 20))) GB")
            } header: { Text("Speed").textCase(nil) }
            footer: {
                Text("Changes apply when a machine next starts, and Code Cache when Tuxedo opens.")
            }
            Section {
                ShareLink(item: TuxLog.logFileURL) { Label("Share Log", systemImage: "square.and.arrow.up") }
                LabeledContent("Startup Overrides", value: "tux-env.txt in Files")
            } header: { Text("Diagnostics").textCase(nil) }
            footer: {
                Text("The log has machine names, iPad names and file paths.")
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showSetup) { JITSetupFlow() }
    }

    private func captioned(_ title: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(caption).font(.footnote).foregroundStyle(.secondary)
        }
    }
}
