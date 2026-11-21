// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import QuartzCore

/// What the engine was last told to draw into, and the order of engine calls and sink-owner calls.
nonisolated(unsafe) var engineLayer: UnsafeMutableRawPointer?
nonisolated(unsafe) var events: [String] = []

@_cdecl("tux_vm_set_display_layer")
func recordDisplayLayer(_ layer: UnsafeMutableRawPointer?) {
    engineLayer = layer
    events.append(layer == nil ? "layer nil" : "layer set")
}

@MainActor
final class FakeSinkOwner: RemoteSinkOwner {
    func remotePictureLeft() { events.append("sink cleared") }
    func remotePictureBack() { events.append("sink set") }
}

@main
struct DisplayRouterTests {
    @MainActor static func main() {
        let phoneLayer = CAMetalLayer(), monitorLayer = CAMetalLayer()
        let phone = UUID(), monitor = UUID()
        let router = DisplayRouter()
        func engineShows(_ layer: CAMetalLayer) -> Bool { engineLayer == Unmanaged.passUnretained(layer).toOpaque() }

        router.connect(phone, layer: phoneLayer, role: .device)
        router.connect(monitor, layer: monitorLayer, role: .external)
        precondition(engineShows(monitorLayer) && router.isExternal)

        // Two monitors (USB-C and AirPlay): the later one shows the guest. Disconnecting one
        // monitor's surface leaves the other showing it, not the phone.
        let airPlayLayer = CAMetalLayer(), airPlay = UUID()
        router.connect(airPlay, layer: airPlayLayer, role: .external)
        precondition(engineShows(airPlayLayer))
        router.disconnect(airPlay)
        precondition(engineShows(monitorLayer) && router.isExternal)

        // The last monitor going gives the guest back to the phone, and a late repeat changes nothing.
        router.disconnect(monitor)
        precondition(engineShows(phoneLayer) && !router.isExternal)
        router.disconnect(monitor)
        precondition(engineShows(phoneLayer) && !router.isExternal)

        // The external screen's pixels are reported while it shows the guest, and clear when the phone gets it back.
        let tv = CGSize(width: 3840, height: 2160), small = CGSize(width: 1920, height: 1080)
        precondition(router.externalPixels == nil)
        router.connect(monitor, layer: monitorLayer, role: .external, screenPixels: tv)
        precondition(router.externalPixels == tv)
        router.connect(airPlay, layer: airPlayLayer, role: .external, screenPixels: small)
        precondition(router.externalPixels == small)
        router.disconnect(airPlay)
        precondition(router.externalPixels == tv)
        router.connect(UUID(), layer: CAMetalLayer(), role: .device)
        precondition(router.externalPixels == tv)
        router.disconnect(monitor)
        precondition(router.externalPixels == nil && !router.isExternal)

        // A remote screen: no layer, the sink owner draws, and its pixels become the external pixels.
        let owner = FakeSinkOwner()
        router.remoteSink = owner
        let phoneBack = UUID(), ipad = UUID(), wired = UUID()
        router.connect(phoneBack, layer: phoneLayer, role: .device)
        events = []
        let mini = CGSize(width: 2266, height: 1488)
        router.connectRemote(ipad, pixels: mini)
        precondition(engineLayer == nil && router.isRemote && router.isExternal && router.externalPixels == mini)
        precondition(events == ["layer nil", "sink set"], "\(events)")
        let rotated = CGSize(width: 1488, height: 2266)
        router.updateRemote(ipad, pixels: rotated)
        precondition(router.externalPixels == rotated && router.isRemote)
        router.refresh()
        precondition(engineLayer == nil)

        // A wired monitor takes over: the sink is cleared before the layer is set. Its pixels win.
        events = []
        router.connect(wired, layer: monitorLayer, role: .external, screenPixels: tv)
        precondition(events.suffix(2) == ["sink cleared", "layer set"], "\(events)")
        precondition(engineShows(monitorLayer) && !router.isRemote && router.isExternal && router.externalPixels == tv)

        // The wire goes: the iPad has the picture again, with its own pixels.
        events = []
        router.disconnect(wired)
        precondition(engineLayer == nil && router.isRemote && router.externalPixels == rotated)
        precondition(events == ["layer nil", "sink set"], "\(events)")

        // The remote goes away: the sink is cleared before the layer comes back, and the phone shows the picture.
        events = []
        router.disconnect(ipad)
        precondition(events == ["sink cleared", "layer set"], "\(events)")
        precondition(engineShows(phoneLayer) && !router.isRemote && !router.isExternal && router.externalPixels == nil)
        router.disconnect(ipad) // a repeat changes nothing
        precondition(engineShows(phoneLayer))
        router.updateRemote(ipad, pixels: mini) // a late size for a gone screen is ignored
        precondition(router.externalPixels == nil)
        print("Display router: all checks passed")
    }
}
