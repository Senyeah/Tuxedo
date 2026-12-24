// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import GameController
import LocalAuthentication

/// A running machine: Linux's picture, and the five controls in a bar under it or, on a phone on its side,
/// in a rail beside it. A fixed-size machine held upright has a trackpad below its picture.
/// A keyboard, trackpad or mouse attached to an iPad works throughout.
struct SessionView: View {
    let machine: VirtualMachine
    let close: () -> Void

    // The machine lives in SessionOwner; this view is a window onto it and can come back.
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var display = SessionOwner.shared.display
    @ObservedObject private var additions = SessionOwner.shared.additions
    @ObservedObject private var console = SessionOwner.shared.console
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var folders = FolderSession.shared
    @ObservedObject private var drawer = DrawerState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var gate: SessionGate { owner.gate }
    private var hidesGuest: Bool { owner.hidesGuest }
    private var folderNotice: String? { folders.notice }
    private var state: Int32 { owner.state }
    private var windowMode: GuestMode? { owner.windowMode }
    private var liveMode: GuestMode? { owner.liveMode }
    private var externalMode: GuestMode? { owner.externalMode }
    private var typing: Bool { get { owner.typing } nonmutating set { owner.typing = newValue } }
    private var zoomCentre: CGPoint { get { owner.zoomCentre } nonmutating set { owner.zoomCentre = newValue } }
    private var showDetails: Bool { get { owner.showDetails } nonmutating set { owner.showDetails = newValue } }
    private var wizard: AdditionsWizardRequest? { get { owner.wizard } nonmutating set { owner.wizard = newValue } }
    private var pendingWizard: AdditionsWizardRequest? { get { owner.pendingWizard } nonmutating set { owner.pendingWizard = newValue } }
    private var consoleChoice: ConsoleChoice { get { owner.consoleChoice } nonmutating set { owner.consoleChoice = newValue } }

    @State private var pointerRefused = false
    @AppStorage(VolumeClicks.inputModeKey) private var inputMode = VolumeClicks.InputMode.touchscreen
    @AppStorage(VolumeClicks.modeKey) private var volumeMode = VolumeClicks.Mode.delayHold
    @AppStorage(TrackpadFeel.hapticsKey) private var hapticLevel = PadHaptics.Level.all
    @AppStorage(TrackpadFeel.motionKey) private var motionFeel = PadTuning.Motion().style
    @State private var externalPad = PadSession(ghostKey: "tux.trackpad.ghostShown")
    @State private var panelPad = PadSession()
    @State private var map: UIImage?
    @State private var shown = CGSize(width: 0.5, height: 0.5) // how much of the guest's screen the zoomed view shows
    @State private var cameraLeft = true

    private typealias ConsoleChoice = SessionOwner.ConsoleChoice
    private typealias WindowKey = SessionOwner.WindowKey

    /// The machine as saved now: the screen choice in settings can change while it runs (R9).
    private var current: VirtualMachine { machines.all.first { $0.id == machine.id } ?? machine }

    /// On a monitor the phone is the pad: a console there would be invisible and still hold the keys. The saved choice stays.
    private var consoleShown: Bool { owner.consoleShown }
    /// LINUX-PLAN-12: the picture takes direct touches. Only while the phone shows the picture; the saved choice stays.
    private var touchActive: Bool { current.usesTouch && !consoleShown && !display.isExternal }
    private var zoomShown: Bool { owner.zoom > 1 && !consoleShown && !display.isExternal }
    private var fullScreen: Bool { current.fullScreen == true }
    /// The guest is on a monitor: the phone is all pad.
    private var padShown: Bool { display.isExternal && !consoleShown && state != 2 }

    /// The guest's shape now: the phone's own screen for phone Linux, else the machine's fixed size.
    private var layoutAspect: CGFloat { owner.machine == nil ? current.aspect : owner.layoutAspect }
    /// The size the guest really has, for the pointer's pixels.
    private var guestScreen: (width: Int, height: Int) {
        if let m = liveMode { return (m.w, m.h) }
        return machine.screen
    }

    var body: some View {
        Group {
            switch owner.screenMode(for: machine.id) {
            case .session: sessionBody
            case .waiting: waitingCover
            case .blocked(let running): blockedCover(running)
            }
        }
        .onAppear { owner.screenAppeared(machine, close: close) }
        .onDisappear { owner.screenDisappeared(machine.id) }
    }

    /// Another machine's session runs: this screen shows none of it and acts on none of it (SHARED 3.3).
    private func blockedCover(_ running: UUID) -> some View {
        let other = machines.all.first { $0.id == running }?.name ?? "the other machine"
        return ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                Text("\u{201C}\(other)\u{201D} is running").font(.headline)
                Text("Tuxedo runs one machine at a time. Shut it down to start \u{201C}\(machine.name)\u{201D}.")
                    .font(.subheadline).foregroundStyle(Desk.dim)
                Button("Cancel") { close() }.font(.body.weight(.semibold)).foregroundStyle(Desk.accentLight)
            }
            .padding(18)
            .frame(maxWidth: 390, alignment: .leading)
            .background(Desk.raised, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(16)
        }
    }

    /// The engine is still stopping: this machine starts as soon as it is off.
    private var waitingCover: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView().tint(.white)
                Button("Cancel") { close() }.font(.body.weight(.semibold)).foregroundStyle(Desk.accentLight)
            }
        }
    }

    private var sessionBody: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            let full = CGSize(width: geo.size.width + insets.leading + insets.trailing,
                              height: geo.size.height + insets.top + insets.bottom)
            let safe = DisplayInsets(top: insets.top, left: insets.leading, bottom: insets.bottom, right: insets.trailing)
            let window = WindowKey(size: full, insets: safe)
            let homeBar = SessionOwner.windowBottom ?? insets.bottom
            let layout = SessionGeometry.make(.init(
                full: full, safe: safe, windowBottom: homeBar, typing: typing, fullScreen: fullScreen, barHidden: drawer.hidden, console: consoleShown,
                external: display.isExternal, whole: owner.wholeScreen(landscape: full.width > full.height), isPad: Device.isPad,
                aspect: layoutAspect,
                native: current.followsPhoneScreen ? windowMode.map { DisplayModePolicy.framePoints($0, contentsScale: Device.nativeScale) } : nil,
                scale: Device.nativeScale, cameraLeft: cameraLeft))
            let zoomed = SessionGeometry.zoomed(picture: layout.screen, room: layout.room,
                                                zoom: zoomShown ? CGFloat(owner.zoom) : 1, centre: zoomCentre)
            let landscape = full.width > full.height
            ZStack(alignment: .topLeading) {
                Color.black
                // One view in every layout: it holds the layer the engine draws into.
                BootDisplay(display: display, role: .device, console: console,
                            showConsole: consoleShown, typing: $owner.typing)
                    .opacity(display.isExternal ? 0 : 1)
                    .frame(width: zoomed.screen.width, height: zoomed.screen.height)
                    .clipShape(RoundedRectangle(cornerRadius: layout.fillsPhone || consoleShown ? 0 : 15, style: .continuous))
                    .overlay {
                        if !layout.fillsPhone && !consoleShown {
                            RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.5)
                        }
                    }
                    .position(x: zoomed.screen.midX, y: zoomed.screen.midY)
                    .frame(width: full.width, height: full.height)
                    .clipShape(Window(rect: zoomShown ? zoomed.visible : CGRect(origin: .zero, size: full)))
                if state != 2 {
                    if !consoleShown { // the console takes touches itself
                        if let pad = layout.pad { padView(pad, layout: layout, external: padShown) }
                        if !padShown {
                            if touchActive {
                                let area = zoomShown ? zoomed.visible : layout.touch
                                TouchScreen(guestRect: touchPicture(zoomed.screen, in: area),
                                            pan: zoomShown ? { pan($0, zoomed: zoomed) } : nil)
                                    .frame(width: area.width, height: area.height)
                                    .position(x: area.midX, y: area.midY)
                            } else {
                                Trackpad(keyboardUp: typing)
                                    .frame(width: layout.touch.width, height: layout.touch.height)
                                    .position(x: layout.touch.midX, y: layout.touch.midY)
                            }
                        }
                        if inputMode == .volumeButtons && volumeMode == .intercept {
                            // The capture interaction must live in the SwiftUI hierarchy to receive
                            // the volume-button events; it passes touches through to the trackpad.
                            CaptureInteractionView()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .allowsHitTesting(false)
                        }
                    }
                    if zoomShown && !typing { zoomMap(zoomed) }
                    if !typing && !layout.controls.isEmpty {
                        if layout.place == .bar {
                            ControlsDrawer(state: drawer, controls: controls, layout: layout)
                        } else {
                            SessionControls(controls: controls, frames: layout.controls, named: false)
                        }
                    }
                    if fullScreen {
                        FullScreenTab(full: full, safe: DisplayInsets(top: safe.top, left: safe.left, bottom: homeBar, right: safe.right),
                                      windowBottom: homeBar, cameraLeft: cameraLeft, restore: showControls)
                    }
                    if let ears = SessionGeometry.ears(full: full, safe: safe, camera: CameraRegion.current, whole: owner.wholeScreen(landscape: landscape),
                                                       fullScreen: fullScreen, cameraLeft: cameraLeft) {
                        CameraIndicators(ears: ears, full: full, surfaces: layout.surfaces(visible: zoomed.visible, full: full, safe: safe),
                                         externalSize: display.isExternal ? externalMode : nil, hidden: hidesGuest)
                    }
                    notices(full: full, top: insets.top)
                }
                if hidesGuest { lockCover(layout, full) }
                if owner.phase == .shuttingDown || owner.phase == .forceStopped {
                    ShutdownCover(machine: machine, stopping: owner.phase == .forceStopped, close: close)
                        .frame(width: full.width, height: full.height)
                }
                CameraSideProbe(left: $cameraLeft).frame(width: 0, height: 0)
                KeyboardCatcher(active: $owner.typing, suspended: consoleShown).frame(width: 0, height: 0)
                if state == 1 && !consoleShown && !display.isExternal {
                    // Plasma keeps the active window above the keyboard (KeyboardPanel)
                    KeyboardPanelProbe(guest: CGSize(width: guestScreen.width, height: guestScreen.height), frame: zoomed.screen)
                        .frame(width: zoomed.screen.width, height: zoomed.screen.height)
                        .position(x: zoomed.screen.midX, y: zoomed.screen.midY)
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "session")
            // The first edge swipe is the guest's. Above the bar no guest surface meets the bottom edge: the home gesture stays as it is.
            .defersSystemGestures(on: display.isExternal || touchActive ? (layout.place == .bar ? [.top, .horizontal] : .all) : [])
            .frame(width: full.width, height: full.height)
            .ignoresSafeArea()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: zoomShown)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: typing)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: fullScreen)
            .animation(.easeInOut(duration: 0.25), value: folderNotice)
            .onReceive(NotificationCenter.default.publisher(for: UIPointerLockState.didChangeNotification)) { _ in
                pointerRefused = PointerLock.refused
            }
            .onReceive(NotificationCenter.default.publisher(for: .GCMouseDidConnect)) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { pointerRefused = PointerLock.refused }
            }
            .onReceive(NotificationCenter.default.publisher(for: Trackpad.revealTap)) { _ in
                if fullScreen { showControls() } else { drawer.set(hidden: false, reduceMotion: reduceMotion) }
            }
            .onAppear {
                shown = shownPart(zoomed)
                owner.windowChanged(window)
                externalPad.visible = padShown && !hidesGuest
            }
            .onChange(of: padShown && !hidesGuest) { externalPad.visible = $0 }
            .onChange(of: shownPart(zoomed)) { shown = $0 }
            .onChange(of: window) { owner.windowChanged($0) } // the new value: the closure's captures are from the old body
            .onChange(of: display.isExternal) {
                liftEverything() // the pad's views change: no finger or button stays down
            }
        }
        .statusBarHidden(zoomShown || Device.isPad || display.isExternal || hasFigures || owner.wholeScreen(landscape: false))
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $owner.showDetails, onDismiss: {
            if let request = pendingWizard { wizard = request; pendingWizard = nil }
        }) {
            MachinePageSheet(id: machine.id)
        }
        .fullScreenCover(item: $owner.wizard) { request in
            AdditionsWizardView(additions: additions, request: request,
                                typeCommand: { text in Sharing.paste(text + "\r", console: true) }, // the serial console is always there
                                close: { wizard = nil })
        }
        .onReceive(NotificationCenter.default.publisher(for: Autopilot.details)) { _ in showDetails = true }
        // Again at each change of the zoom or the input mode, and on a return with the zoom on.
        .task(id: zoomShown ? (touchActive ? 1 : 2) : 0) { await followPointer(moving: !touchActive) }
        .onChange(of: pointerNeeded) { PointerLock.set(!$0) }
        .onChange(of: touchActive) { touchModeChanged($0) }
        .onChange(of: typing) { _, up in if !up { releaseKeys() } }
        .onChange(of: consoleShown) { liftEverything(); releaseKeys() }
        .onChange(of: fullScreen) { liftEverything(); releaseKeys() }
        .onChange(of: showDetails) { _, showing in
            if showing { liftEverything(); releaseKeys() }
        }
        .onChange(of: wizard) { _, request in
            if request != nil { releaseKeys() }
        }
        .onAppear {
            KeepAwake.set(.screen, true)
            HardwareMouse.shared.start()
            VolumeClicks.shared.start()
            tux_vm_set_touch_mode(touchActive ? 1 : 0)
        }
        .onChange(of: state) {
            if $0 == 0 { map = nil }
        }
        .modifier(FirstStartHost(owner: owner))
        .modifier(ExternalDisplayModifier(presentation: MachinePresentation(display: display, aspect: layoutAspect)))
    }

    /// The part of the picture's view that the zoom shows.
    private struct Window: Shape {
        var rect: CGRect
        func path(in _: CGRect) -> Path { Path(rect) }
        var animatableData: AnimatablePair<CGPoint.AnimatableData, CGSize.AnimatableData> {
            get { AnimatablePair(rect.origin.animatableData, rect.size.animatableData) }
            set {
                rect.origin.animatableData = newValue.first
                rect.size.animatableData = newValue.second
            }
        }
    }

    /// When there is something of the app's to point at, iPadOS gets its own pointer back.
    private var pointerNeeded: Bool { state == 2 || showDetails || wizard != nil || owner.firstStart.panelShown }

    private var hasFigures: Bool {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return false }
        let safe = window.safeAreaInsets
        // The status bar is away for the figures, so only the width and the island decide, not the bar itself.
        return SessionGeometry.ears(full: window.bounds.size, safe: DisplayInsets(top: safe.top, left: safe.left, bottom: safe.bottom, right: safe.right),
                                    camera: CameraRegion.current, whole: owner.wholeScreen(landscape: false), fullScreen: fullScreen, cameraLeft: cameraLeft) != nil
    }

    // MARK: Controls

    private var controls: [SessionControl] {
        let touch = current.usesTouch && !display.isExternal
        return [
            SessionControl(title: "Machines", symbol: "rectangle.stack", hint: "Linux keeps running") { MachinesController.shared.leave() },
            SessionControl(title: "Keyboard", symbol: "keyboard") { typing.toggle() },
            SessionControl(title: touch ? "Touch" : "Pointer", symbol: touch ? "hand.point.up.left" : "cursorarrow",
                           disabled: display.isExternal, // the phone shows no picture to touch
                           hint: touch ? "Switches to the pointer" : "Switches to touch") { switchInput() },
            SessionControl(title: "Console", symbol: "terminal", open: consoleShown, disabled: display.isExternal) { switchView() },
            SessionControl(title: "Machine", symbol: "slider.horizontal.3") { showDetails = true },
        ]
    }

    private func switchInput() {
        var m = current
        m.touchInput = !m.usesTouch
        Machines.shared.update(m)
    }

    /// Linux: the screen and the serial console are both always there; this shows the other one.
    private func switchView() {
        owner.zoom = 1
        consoleChoice = consoleShown ? .screen : .console
        var m = current
        m.showsConsole = consoleChoice == .console ? true : nil
        Machines.shared.update(m)
    }

    private func showControls() {
        var m = current
        m.fullScreen = nil
        Machines.shared.update(m)
    }

    private func releaseKeys() {
        HardwareKeys.releaseAll()
        StickyKeys.shared.releaseAll()
    }

    // MARK: The pad

    /// Below a fixed-size picture, or the whole phone while Linux is on a monitor. Its bottom stands on the
    /// bar, or on the home bar's safe edge in full screen (PadLayout).
    @ViewBuilder private func padView(_ area: CGRect, layout: SessionGeometry, external: Bool) -> some View {
        let tuning = TrackpadFeel.tuning(motion: motionFeel, page: external ? nil : "#000000")
        let top = external ? area.minY : area.minY - tuning.layout.margin
        let height = max(area.maxY - top, 0)
        Group {
            if external {
                PadView(touchView: externalPad.surface, buttons: .guest, tuning: tuning, value: "Linux is on the external display",
                        hapticLevel: hapticLevel, made: externalPad.attach)
            } else {
                PadView(touchView: panelPad.surface, buttons: .guest, tuning: tuning, value: "", hapticLevel: hapticLevel,
                        corner: 30 + tuning.layout.margin, made: panelPad.attach)
            }
        }
        .frame(width: area.width, height: height)
        .position(x: area.midX, y: top + height / 2)
        if !typing {
            VStack(spacing: 2) {
                Text("Trackpad").font(.headline)
                Text("Tap to click, use two fingers to scroll").font(.subheadline)
            }
            .foregroundStyle(Color(white: 0.68))
            .multilineTextAlignment(.center)
            .frame(width: max(area.width - 48, 0))
            .position(x: area.midX, y: top + (height - 64) / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true) // the pad says it is a trackpad
        }
    }

    @ViewBuilder private func notices(full: CGSize, top: CGFloat) -> some View {
        // At the top: the bar's controls and a prompt line are at the bottom
        FirstStartReopen(session: owner.firstStart)
            .position(x: full.width / 2, y: top + 24)
        if pointerRefused {
            toast("Make Tuxedo full screen to use the trackpad or mouse as the machine's", "cursorarrow.rays", full: full)
                .position(x: full.width / 2, y: top + (owner.firstStart.canReopen ? 84 : 40))
        }
        if let folderNotice, !hidesGuest {
            toast(folderNotice, "folder", full: full)
                .position(x: full.width / 2, y: top + (pointerRefused ? 110 : 56) + (owner.firstStart.canReopen ? 44 : 0))
        }
    }

    private func toast(_ text: String, _ symbol: String, full: CGSize) -> some View {
        Label(text, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .deskGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .frame(maxWidth: min(full.width - 40, 520))
            .transition(.opacity)
            .allowsHitTesting(false)
    }

    /// The guest picture in the touch view's coordinates, as the layer fits it into the screen's frame.
    private func touchPicture(_ screen: CGRect, in area: CGRect) -> CGRect {
        let frame = screen.offsetBy(dx: -area.minX, dy: -area.minY)
        return TouchMapping.pictureRect(guest: CGSize(width: guestScreen.width, height: guestScreen.height), in: frame)
    }

    /// A switch between the trackpad and touch: nothing stays down in the guest across it.
    private func touchModeChanged(_ on: Bool) {
        TuxLog.log("input", "touch input \(on ? "on" : "off")")
        tux_vm_set_touch_mode(on ? 1 : 0)
        if on {
            liftEverything()
        } else {
            tux_vm_screen_touch_cancel()
        }
    }

    /// Every pad finger up and every button let go, as a surface goes away.
    private func liftEverything() {
        let ms = UInt32(truncatingIfNeeded: Int(ProcessInfo.processInfo.systemUptime * 1000))
        for id in Int32(1)...5 { tux_vm_touch(id, 2, 0, 0, ms) }
        tux_vm_touch_frame(ms)
        externalPad.surface.reset()
        panelPad.surface.reset()
        PointerButtons.guest.releaseAll()
        tux_vm_mouse_button(0, 0) // a drag in progress ends
    }

    // MARK: Zoom

    private func shownPart(_ z: (screen: CGRect, visible: CGRect)) -> CGSize {
        CGSize(width: min(z.visible.width / max(z.screen.width, 1), 1), height: min(z.visible.height / max(z.screen.height, 1), 1))
    }

    /// Two fingers in touch mode.
    private func pan(_ delta: CGSize, zoomed: (screen: CGRect, visible: CGRect)) {
        zoomCentre = SessionGeometry.panned(zoomCentre, by: delta, screen: zoomed.screen, visible: zoomed.visible)
    }

    /// The whole screen, small, with where the zoomed view is on it.
    private func zoomMap(_ z: (screen: CGRect, visible: CGRect)) -> some View {
        let width = min(112, 112 * layoutAspect), height = width / layoutAspect // 112 on the longer side
        let part = shownPart(z)
        let left = (z.visible.minX - z.screen.minX) / z.screen.width * width
        let top = (z.visible.minY - z.screen.minY) / z.screen.height * height
        return ZStack(alignment: .topLeading) {
            Color.black
            if let map { Image(uiImage: map).resizable() }
            RoundedRectangle(cornerRadius: 3).stroke(Color.white, lineWidth: 1.5)
                .frame(width: part.width * width, height: part.height * height)
                .offset(x: left, y: top)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .padding(3)
        .deskGlass(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .position(x: z.visible.maxX - width / 2 - 11, y: z.visible.minY + height / 2 + 11)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Keeps the small picture fresh, and in pointer mode the pointer in view. In touch mode two fingers move the view.
    private func followPointer(moving: Bool) async {
        guard zoomShown else { return }
        var tick = 0
        while !Task.isCancelled {
            var x: Int32 = 0, y: Int32 = 0
            if moving && tux_vm_pointer(&x, &y) == 0 {
                moveZoom(toward: CGPoint(x: CGFloat(x) / CGFloat(guestScreen.width), y: CGFloat(y) / CGFloat(guestScreen.height)))
            }
            if tick % 60 == 0, let image = MachinePreview.capture(width: 224, height: Int(224 / layoutAspect)) { map = UIImage(cgImage: image) }
            tick += 1
            try? await Task.sleep(nanoseconds: 33_000_000)
        }
    }

    private func moveZoom(toward p: CGPoint) {
        // How much of the screen the view shows, and a margin inside that.
        let shownX = shown.width, shownY = shown.height
        let reachX = shownX * 0.3, reachY = shownY * 0.3
        var c = zoomCentre
        if p.x < c.x - reachX { c.x = p.x + reachX } else if p.x > c.x + reachX { c.x = p.x - reachX }
        if p.y < c.y - reachY { c.y = p.y + reachY } else if p.y > c.y + reachY { c.y = p.y - reachY }
        c.x = min(max(c.x, shownX / 2), 1 - shownX / 2)
        c.y = min(max(c.y, shownY / 2), 1 - shownY / 2)
        guard c != zoomCentre else { return }
        withAnimation(.linear(duration: 0.08)) { zoomCentre = c }
    }

    /// Hides the guest until the check passes. A refusal offers the check again, or leaves.
    private func lockCover(_ layout: SessionGeometry, _ full: CGSize) -> some View {
        ZStack {
            Color.black.frame(width: full.width, height: full.height)
            if gate.phase == .refused {
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(machine.name) is locked").font(.headline)
                    Text(owner.gateMessage ?? "Face ID did not pass.").font(.subheadline).foregroundStyle(Desk.dim)
                    if state == 1 {
                        Text("Turn Off stops it at once: anything not saved on it is lost.").font(.subheadline).foregroundStyle(Desk.dim)
                    }
                    HStack(spacing: 24) {
                        Button("Try Again") { owner.askToOpen() }.foregroundStyle(Desk.accentLight)
                        Button(state == 1 ? "Turn Off" : "Close") {
                            if state == 1 { owner.forceStop() }
                            close()
                        }
                        .foregroundStyle(state == 1 ? Desk.bad : Desk.accentLight)
                    }
                    .font(.body.weight(.semibold))
                }
                .padding(18)
                .frame(width: min(full.width, 390) - 32, alignment: .leading)
                .background(Desk.raised, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                Image(systemName: "faceid").font(.largeTitle).foregroundStyle(Desk.dim)
            }
        }
        .frame(width: full.width, height: full.height)
    }
}
