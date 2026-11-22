// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import QuartzCore

/// Owns the engine's frame sink while a remote screen has the picture (ScreenLink).
@MainActor
protocol RemoteSinkOwner: AnyObject {
    /// The picture goes elsewhere. Clear every sink before this returns: the router sets a layer next.
    func remotePictureLeft()
    /// The remote screen has the picture again.
    func remotePictureBack()
}

/// Owned by SessionOwner, and shared with its display accessory. Only one layer
/// receives frames; the phone's input views stay alive when the monitor takes over.
@MainActor
final class DisplayRouter: ObservableObject {
    @Published private(set) var isExternal = false
    /// A remote screen (an iPad) has the picture. The phone's behaviour is the same as for a wired monitor.
    @Published private(set) var isRemote = false
    /// A display is connected to the phone (not an iPad): the guest may play sound on it.
    @Published private(set) var hasPhoneDisplay = false
    /// The pixels of the external screen that shows the guest; nil on the phone or when the screen did not say.
    @Published private(set) var externalPixels: CGSize?
    /// The guest UI scale the remote screen asked for. nil: the phone's own rule, and always nil for a wired screen.
    @Published private(set) var externalScale: Double?
    /// The session hides the guest (SessionGate.blanksExternal): every external screen shows black.
    @Published var guestHidden = false
    weak var remoteSink: RemoteSinkOwner?

    private var targets = DisplayTargetSelection()
    private var layers: [UUID: CAMetalLayer] = [:]
    private var screens: [UUID: CGSize] = [:]
    private var scales: [UUID: Double] = [:]
    private var selected: UUID?
    private var sinkOwned = false

    func connect(_ id: UUID, layer: CAMetalLayer, role: DisplayTargetSelection.Role, screenPixels: CGSize? = nil) {
        layers[id] = layer
        screens[id] = screenPixels
        targets.connect(id, role: role)
        updateTarget()
    }

    /// A remote screen has no layer: the engine's layer is cleared, and the sink owner draws.
    func connectRemote(_ id: UUID, pixels: CGSize, scale: Double? = nil) {
        screens[id] = pixels
        scales[id] = scale
        targets.connect(id, role: .remote)
        updateTarget()
    }

    /// The remote screen changed its size or its scale.
    func updateRemote(_ id: UUID, pixels: CGSize, scale: Double? = nil) {
        guard screens[id] != nil else { return }
        screens[id] = pixels
        scales[id] = scale
        updateTarget()
    }

    func disconnect(_ id: UUID) {
        targets.disconnect(id)
        updateTarget()
        layers.removeValue(forKey: id)
        screens.removeValue(forKey: id)
        scales.removeValue(forKey: id)
    }

    /// Re-present the latest frame after layout or a return from the background,
    /// even when the guest is idle and isn't submitting another frame.
    func refresh(_ id: UUID? = nil) {
        guard id == nil || id == selected else { return }
        sendTarget()
    }

    private func updateTarget() {
        let next = targets.selected
        if next != selected {
            selected = next
            sendTarget()
        }
        if isExternal != targets.isExternal { isExternal = targets.isExternal }
        if isRemote != targets.isRemote { isRemote = targets.isRemote }
        if hasPhoneDisplay != targets.hasPhoneDisplay { hasPhoneDisplay = targets.hasPhoneDisplay }
        let pixels = targets.isExternal ? selected.flatMap { screens[$0] } : nil
        if externalPixels != pixels { externalPixels = pixels }
        let scale = targets.isRemote ? selected.flatMap { scales[$0] } : nil
        if externalScale != scale { externalScale = scale }
    }

    private func sendTarget() {
        if targets.isRemote && selected != nil {
            tux_vm_set_display_layer(nil)
            if !sinkOwned {
                sinkOwned = true
                remoteSink?.remotePictureBack()
            }
            return
        }
        // The sink goes first: a layer and a sink must not both be set.
        if sinkOwned {
            sinkOwned = false
            remoteSink?.remotePictureLeft()
        }
        let layer = selected.flatMap { layers[$0] }
        tux_vm_set_display_layer(layer.map { Unmanaged.passUnretained($0).toOpaque() })
    }
}
