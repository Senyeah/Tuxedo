// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
#if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
import WiFiAware
#endif

/// Settings, iPad Screens: the names of the paired iPads, and the present pairing view. The pairing content is another stage's.
/// No row removes a pairing: the system owns it (`ScreenPeers.forget` removes only the fallback key).
struct IPadScreensScreen: View {
    @ObservedObject private var peers = ScreenPeers.shared

    /// The conditions under which `PairIPadButton` draws anything.
    private static var canPair: Bool {
        #if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
        if #available(iOS 26.0, *) { return WAPublishableService.allServices[LinkAware.serviceName] != nil }
        #endif
        return false
    }

    var body: some View {
        List {
            if peers.aware.supported {
                Section {
                    if peers.awareDevices.isEmpty {
                        Text("No iPad is paired.").foregroundStyle(.secondary)
                    }
                    ForEach(peers.awareDevices) { device in
                        Text(device.name ?? "Paired iPad")
                    }
                } header: { Text("Paired iPads").textCase(nil) }
                footer: { Text("To remove a paired iPad, use the Settings app on this \(Device.name).") }
                if Self.canPair {
                    Section {
                        PairIPadButton()
                    } footer: {
                        Text("Open Tuxedo Screen on the iPad and type the PIN this \(Device.name) shows.")
                    }
                }
            } else {
                Section {
                    Text("This \(Device.name) cannot show a machine on an iPad without Wi-Fi Aware.")
                }
            }
        }
        .readableWidth()
        .navigationTitle("iPad Screens")
        .navigationBarTitleDisplayMode(.inline)
    }
}
