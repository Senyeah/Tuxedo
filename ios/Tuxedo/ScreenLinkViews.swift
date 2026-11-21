// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
#if canImport(WiFiAware) && canImport(DeviceDiscoveryUI)
import WiFiAware
import DeviceDiscoveryUI
#endif

/// SessionView's one hook: starts the link when the session appears and follows the machine's state.
struct ScreenLinkHooks: ViewModifier {
    @ObservedObject var link: ScreenLink
    let display: DisplayRouter
    let state: Int32

    func body(content: Content) -> some View {
        content
            .onAppear {
                link.attach(display: display)
                link.machineState(state)
            }
            .onChange(of: state) { _, new in link.machineState(new) }
            .onDisappear { link.end() }
    }
}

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
                     ? "No iPad is paired. Pair one in Settings, under iPad screens."
                     : "Open Tuxedo Screen on a paired iPad to show this machine there.")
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
                     ? "Tuxedo Screen on an iPad can show a running machine and send its touch, mouse and keyboard input back. Pair the iPad once."
                     : "A paired iPad shows a running machine when Tuxedo Screen opens on it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("To remove a paired iPad, use the system Settings app.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("iPad screens need Wi-Fi Aware. This iPhone or this install does not have it.")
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
