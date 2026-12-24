// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
#if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
import WiFiAware
import DeviceDiscoveryUI
#endif

/// Details in a session: which iPad has the picture, and the way to send it back to the iPad after taking it.
struct ScreenLinkDetails: View {
    @ObservedObject var link: ScreenLink
    @ObservedObject private var peers = ScreenPeers.shared

    var body: some View {
        Section("iPad screen") {
            if let name = link.screenName {
                LabeledContent("Showing on", value: name)
            }
            if link.tool != nil {
                Button(link.toolLabel) { link.toggleTakeBack() }
            }
            if link.tool == nil && link.screenName == nil {
                Text(peers.pairedCount(override: .current) == 0
                     ? "Pair an iPad in Settings › iPad Screens."
                     : "Tuxedo Screen on a paired iPad shows this machine.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// Settings, iPad screens: the paired iPads, and the system's pairing screen for a new one.
struct IPadScreensSection: View {
    @ObservedObject private var peers = ScreenPeers.shared

    var body: some View {
        Section("iPad screens") {
            if peers.aware.supported {
                ForEach(peers.awareDevices) { device in
                    Text(device.name ?? "Paired iPad")
                }
                PairIPadButton()
                Text(peers.awareDevices.isEmpty
                     ? "Tuxedo Screen shows a running machine on an iPad and returns touch, mouse and keyboard input."
                     : "Tuxedo Screen on a paired iPad shows the running machine.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Remove a paired iPad in the iOS Settings app.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("iPad screens need iOS 26, Wi-Fi Aware hardware and the wifi-aware entitlement.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Desk.card)
    }
}

/// "Pair an iPad": the system shows the pairing screen with the PIN, and the iPad types it.
struct PairIPadButton: View {
    var body: some View {
        #if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
        if #available(iOS 26.0, *), let service = WAPublishableService.allServices[LinkAware.serviceName] {
            DevicePairingView(.wifiAware(.connecting(to: service, from: .userSpecifiedDevices)), label: {
                Text("Pair an iPad")
            }, fallback: {
                Text("This iPhone cannot pair an iPad.")
            })
        }
        #endif
    }
}
