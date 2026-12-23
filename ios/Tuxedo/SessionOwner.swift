// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import Combine
import GameController
import LocalAuthentication

/// The one running machine, outside the view tree; SessionView is a window onto it (rules: SessionPhase).
@MainActor
final class SessionOwner: ObservableObject {
    static let shared = SessionOwner()

    /// What in the saved machine decides a Linux guest's size.
    struct ScreenChoiceKey: Equatable {
        var width: Int?, height: Int?, external: Bool?, whole: Bool?, full: Bool?, scale: Double
        init(_ m: VirtualMachine) {
            (width, height, external, whole, full) = (m.screenWidth, m.screenHeight, m.screenFollowsExternal, m.wholeScreen, m.fullScreen)
            scale = TextScale.clamped(m.textScale)
        }
    }

    enum ConsoleChoice { case screen, console }

    /// What the guest's size depends on: the window and its safe area, in points.
    struct WindowKey: Equatable {
        var size: CGSize
        var insets: DisplayInsets
    }

    // MARK: Objects that live as long as the app

    let display = DisplayRouter()
    let additions = TuxAdditions()
    let firstStart = FirstStartSession.live()
    let screenLink = ScreenLink(peers: .shared, engine: TuxScreenEngine())
    let console = ConsoleModel()

    // MARK: The session

    @Published private(set) var core = SessionMachine()
    var phase: SessionPhase { core.phase }
    /// The machine of the session, as it was when the session started.
    @Published private(set) var machine: VirtualMachine?
    /// A start another machine blocks: the sentence for the card.
    @Published private(set) var error: String?
    @Published private(set) var readout = EngineReadout() { didSet { if readout.state != oldValue.state { screenLink.machineState(readout.state) } } }
    private(set) var state: Int32 { get { readout.state } set { readout.state = newValue } }
    private(set) var userCode: Bool { get { readout.userCode } set { readout.userCode = newValue } }
    private(set) var cpusOn: Int32 { get { readout.cpusOn } set { readout.cpusOn = newValue } }
    private(set) var blocksPerSecond: Double { get { readout.blocksPerSecond } set { readout.blocksPerSecond = newValue } }
    private(set) var framesOut: UInt64 { get { readout.framesOut } set { readout.framesOut = newValue } }
    private(set) var framesIn: UInt64 { get { readout.framesIn } set { readout.framesIn = newValue } }
    @Published private(set) var log: [String] = []
    /// Load, memory and network of the last second. nil until the second look.
    @Published private(set) var vitals: Vitals?
    /// Linux has drawn since this start: the start screen can go.
    @Published private(set) var guestDrew = false
    /// The memory Linux got at this start: less than the setting when storage was short.
    private(set) var grantedMB: Int?
    /// The processors Linux got at this start.
    private(set) var grantedCPUs: Int?
    private var lastSample: VitalsSample?
    private var drawWatch = DrawWatch()
    private var lastLook: TimeInterval = 0
    @Published private(set) var started = Date()
    @Published private(set) var thermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var helperRunning = false
    @Published private(set) var shutdownOverdue = false
    /// The power key was pressed and the guest has not stopped.
    var shuttingDown: Bool { core.phase == .shuttingDown }

    // The Face ID gate. Its didSet keeps every external screen black while the guest is hidden.
    @Published private(set) var gate = SessionOwner.makeGate() { didSet { syncGuestHidden() } }
    @Published private(set) var gateMessage: String?
    @Published private(set) var inactive = false { didSet { syncGuestHidden() } } // the app switcher's picture is taken while inactive
    var hidesGuest: Bool { gate.hidesGuest(inactive: inactive) }

    // What the screen shows; it stays across a leave and a return.
    @Published var typing = false { didSet { if !typing { keyboardFollow.closed() } } }
    /// 1 is off. The machine page offers SessionGeometry.zoomLevels.
    @Published var zoom = 1.0
    @Published var zoomCentre = CGPoint(x: 0.5, y: 0.5) // where the zoomed view is, 0...1 of the guest's screen
    @Published var showDetails = false
    @Published var wizard: AdditionsWizardRequest? { didSet { syncAdditionsPhase() } }
    @Published var pendingWizard: AdditionsWizardRequest? { didSet { syncAdditionsPhase() } } // waits for the machine page or for the screen
    // Linux starts on the console: U-Boot draws on the GPU at once, so "until the GPU draws" would never show it.
    @Published var consoleChoice = ConsoleChoice.screen

    // Phone Linux follows the screen (R8): windowMode is what this orientation wants, liveMode what the guest was sent.
    @Published private(set) var windowMode: GuestMode?
    @Published private(set) var liveMode: GuestMode? { didSet { reportGuest() } }
    // An external screen sets the guest's mode (R7).
    @Published private(set) var externalMode: GuestMode? { didSet { reportGuest() } }

    private var follower: ModeFollower?
    private var lastWindow: WindowKey?
    private var keyboardFollow = KeyboardFollow()
    private var runTask: Task<Void, Never>?
    private var modeTask: Task<Void, Never>?
    private var keyboardTask: Task<Void, Never>?
    private var clipboardTask: Task<Void, Never>?
    private var pendingStart: Task<Void, Never>?
    private var pendingMachine: UUID?
    private var presentation: MachinePresentation?
    private var scenePhase = ScenePhase.active
    private var cancellables = Set<AnyCancellable>()
    private var authTask: Task<Void, Never>?
    private var choiceKey: ScreenChoiceKey?
    private var gateRule: RequireFaceID?
    private var vaultRule: [Bool?] = []
    /// Closes the screen that shows the session (the root's `running`); nil while the screen is away.
    private var screenClose: (() -> Void)?

    private var memoryWarnings: UInt64 = 0
    private var lastHost = [UInt64](repeating: 0, count: Int(TUX_VM_HOST_N))
    private var lastFlushes: UInt64 = 0

    /// One line each second: what the system gave the machine. A lag report needs it at the time of the lag.
    private func logHost(_ heat: ProcessInfo.ThermalState) {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        tux_vm_host_env(Int32(heat.rawValue), lowPower ? 1 : 0, memoryWarnings)
        var host = [UInt64](repeating: 0, count: Int(TUX_VM_HOST_N))
        tux_vm_host(&host)
        var perf = [UInt64](repeating: 0, count: Int(TUX_VM_PERF_N))
        tux_vm_perf(&perf)
        let d = zip(host, lastHost).map { $0 &- $1 }
        let flushes = perf[6] >= lastFlushes ? perf[6] - lastFlushes : perf[6] // a new machine counts from 0
        lastHost = host
        let memory = Self.memory()
        let sample = VitalsSample(at: ProcessInfo.processInfo.systemUptime, cpuMS: host[0], guestMS: Array(host[6..<(6 + min(Int(host[5]), host.count - 6))]),
                                  framesIn: framesIn, framesOut: framesOut, usedMB: memory.used, freeMB: memory.free)
        vitals = lastSample.flatMap { Vitals.between($0, sample, heat: heat.rawValue) }
        lastSample = sample
        lastFlushes = perf[6]
        let cpus = (0..<min(Int(host[5]), Int(TUX_VM_HOST_N) - 6)).map { String(d[6 + $0]) }.joined(separator: " ")
        TuxLog.log("host", "cpu \(d[0]) ms, on performance cores \(d[0] > 0 ? d[1] * 100 / d[0] : 0)%, guest cpus \(cpus) ms, "
                     + "stalls \(d[2]) (\(d[3]) ms), thermal \(Self.thermalLabel(heat)), low power \(lowPower ? "on" : "off"), "
                     + "full flushes \(flushes), memory warnings \(memoryWarnings)")
    }

    /// The app's footprint, which iOS judges it by, and what it can still take.
    static func memory() -> (used: Int, free: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return (rc == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0, Int(max(tux_available_memory(), 0) >> 20))
    }

    private func liveRecord(_ id: UUID) -> LiveRecord {
        let m = Self.memory()
        return LiveRecord(machine: id, started: started, seen: Date(), usedMB: m.used, freeMB: m.free, heat: thermalState.rawValue)
    }

    /// The last launch ended with a machine running: the machine says so once.
    func readLastLaunch() {
        guard let r = LiveRecord.read() else { return }
        LiveRecord.write(nil)
        Machines.shared.setLastRun(r.lastRun, of: r.machine)
        saySelfStopped(r.machine, nil)
        TuxLog.log("session", "the last launch ended with a machine running: \(r.lastRun.cause.rawValue), used \(r.usedMB) MB, free \(r.freeMB) MB")
    }

    /// Looks at the picture five times a second until Linux shows something to work with.
    private func noteDrawing() {
        guard !guestDrew else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLook >= 0.2 else { return }
        lastLook = now
        var pixels = [UInt8](repeating: 0, count: DrawWatch.side * DrawWatch.side * 4)
        let got = tux_vm_snapshot(&pixels, Int32(DrawWatch.side), Int32(DrawWatch.side)) == 0
        // Before user code there is only the firmware and the kernel; a disk that never gets further shows after the longest wait.
        if (userCode && consoleShown) || drawWatch.look(at: now, bgra: got && userCode ? pixels : []) { guestDrew = true }
    }

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.memoryWarnings += 1
                TuxLog.log("host", "memory warning")
            }
        }
        // Not weakly captured from a view: the owner and these objects live as long as the app.
        additions.$promptRequest
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] request in MainActor.assumeIsolated { self?.openWizard(request) } }
            .store(in: &cancellables)
        additions.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.syncAdditionsPhase() } }
            .store(in: &cancellables)
        firstStart.$runner
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.syncAdditionsPhase() } }
            .store(in: &cancellables)
        firstStart.awake = { on in KeepAwake.set(.setup, on) }
        // After the change: the value read inside is then the new one.
        display.$externalPixels.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pixels in MainActor.assumeIsolated { self?.externalChanged(pixels) } }
            .store(in: &cancellables)
        display.$externalScale.dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applyLinuxScreen(rescale: true) } }
            .store(in: &cancellables)
        Machines.shared.$all
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let now = self.current, now.requireFaceID != self.gateRule { self.gateRule = now.requireFaceID }
                    if let now = self.current, [now.sharesVault, now.unlocks1Password] != self.vaultRule { self.syncVault() } // a running guest hears of the switch
                    guard let key = self.current.map(ScreenChoiceKey.init), key != self.choiceKey else { return }
                    self.choiceKey = key
                    self.screenChoiceChanged()
                }
            }
            .store(in: &cancellables)
        FolderSession.shared.$notice
            .compactMap { $0 }
            .filter { !$0.hasPrefix("Downloading ") } // a download notice stays until it is done
            .sink { text in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    if FolderSession.shared.notice == text { FolderSession.shared.notice = nil }
                }
            }
            .store(in: &cancellables)
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    AppLock.shared.leave()
                    guard let self, self.core.machine != nil else { return }
                    if SessionGate.away(scene: .active, appInBackground: false, deviceLocking: true).lock { self.leaveGate(deviceLocking: true) } // the device locks
                }
            }
            .store(in: &cancellables)
        center.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.core.machine != nil else { return }
                    if self.scenePhase == .active { AppLock.shared.comeBack(); self.setBackground(false) } // asks again if the lock left the session away
                }
            }
            .store(in: &cancellables)
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { AppLock.shared.leave(); if self?.core.machine != nil { self?.setBackground(true) } } }
            .store(in: &cancellables)
        AppLock.shared.ended = { [weak self] in if self?.core.machine != nil { self?.leaveGate() } }
        center.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { if self?.core.machine != nil { self?.setBackground(false) } } }
            .store(in: &cancellables)
    }

    private static func makeGate() -> SessionGate {
        let environment = ProcessInfo.processInfo.environment
        var gate = SessionGate(check: SessionGate.Check.for(environment: environment))
        if SessionGate.testUnlock(environment: environment) { gate.unlockForTest() }
        return gate
    }

    // MARK: What the screens read

    /// The machine as saved now: the screen choice in settings can change while it runs (R9).
    var current: VirtualMachine? { machine.map { m in Machines.shared.all.first { $0.id == m.id } ?? m } }

    /// The list row's state for a machine (SHARED 3.1).
    func rowState(for id: UUID) -> MachineRowState {
        core.rowState(for: id, locked: core.machine == id && gate.covered, now: ProcessInfo.processInfo.systemUptime)
    }

    /// On a monitor the phone is the pad: a console there would be invisible and still hold the keys. The saved choice stays.
    var consoleShown: Bool { consoleChoice == .console && !display.isExternal }

    var globalCpus: Int { (UserDefaults.standard.object(forKey: "tux.cpus") as? Int) ?? 4 }
    var cpus: Int { (current ?? machine)?.cpuCount(fallback: globalCpus) ?? globalCpus }

    /// A fixed Linux size (R9 choices, or an older saved size); nil follows the phone or an external screen.
    func fixedMode(_ m: VirtualMachine) -> GuestMode? {
        guard !Device.isPad, m.screenWidth != nil else { return nil } // an iPad's saved size has always yielded to a screen
        return GuestMode(w: m.screen.width, h: m.screen.height)
    }

    /// The window's own bottom inset: the home bar, never the keyboard.
    static var windowBottom: CGFloat? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.bottom
    }

    func wholeScreen(landscape: Bool) -> Bool {
        guard let m = current else { return false }
        return m.wholeScreen == true && m.followsPhoneScreen && !landscape && !display.isExternal
    }

    /// The scale the guest is told with `mode`: 2 on the phone, by height on an external screen.
    func guestScale(for mode: GuestMode) -> Double {
        if externalMode != nil {
            return DisplayModePolicy.guestScale(shortSide: min(mode.w, mode.h), isPhone: false, requested: display.isRemote ? display.externalScale : nil)
        }
        return current?.followsPhoneScreen == true ? TextScale.clamped(current?.textScale) : 1
    }

    static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "Hot — performance reduced"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    // MARK: The screen comes and goes

    enum ScreenMode: Equatable {
        case session
        case waiting                // the engine is being stopped: this machine starts when it is off
        case blocked(running: UUID) // no guest, no input and no power action for another machine's session
    }

    /// What a screen for machine `id` may show and do.
    func screenMode(for id: UUID) -> ScreenMode {
        if pendingMachine == id { return .waiting }
        switch core.arrival(of: id) {
        case .start, .returnToScreen: return .session
        case .waitForExit: return .waiting
        case .blocked(let running): return .blocked(running: running)
        }
    }

    /// The screen appeared for `m`: a start, or a return to a session that kept running.
    func screenAppeared(_ m: VirtualMachine, close: @escaping () -> Void) {
        screenClose = close
        switch core.arrival(of: m.id) {
        case .start:
            startSession(m)
        case .returnToScreen:
            core.send(.returnToScreen)
            if wizard == nil, !showDetails, let request = pendingWizard { // it waited for the screen
                pendingWizard = nil
                wizard = request
            }
            TuxLog.log("session", "screen back, phase \(core.phase)")
        case .waitForExit:
            waitThenStart(m)
        case .blocked(let running):
            TuxLog.log("session", "start of \(m.name) refused: \(running) is not off (\(core.phase))")
            objectWillChange.send()
        }
    }

    /// The screen went. `id`: the machine it showed. What stays depends on the phase (SessionMachine.leave).
    func screenDisappeared(_ id: UUID) {
        if pendingMachine == id { pendingStart?.cancel(); pendingStart = nil; pendingMachine = nil }
        screenClose = nil
        releaseScreenInput()
        guard core.machine == id else { return }
        switch core.leaveEffect {
        case .nothing:
            break
        case .cancelStart, .closeCard:
            core.send(.leaveScreen)
            endSession()
        case .keepRunning:
            core.send(.leaveScreen)
            typing = false
            TuxLog.log("session", "screen left, phase \(core.phase)")
        }
    }

    /// The input the screen holds: it goes when the screen goes, the machine stays.
    private func releaseScreenInput() {
        KeepAwake.set(.screen, false)
        tux_vm_screen_touch_cancel()
        tux_vm_set_touch_mode(0)
        StickyKeys.shared.releaseAll()
        HardwareKeys.releaseAll()
        HardwareMouse.shared.stop()
        VolumeClicks.shared.stop()
        PointerButtons.guest.releaseAll()
    }

    // MARK: Starting

    private func waitThenStart(_ m: VirtualMachine) {
        pendingMachine = m.id
        pendingStart?.cancel()
        pendingStart = Task { @MainActor [weak self] in
            while let self, self.core.phase != .off {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingMachine = nil
            self.startSession(m)
        }
        objectWillChange.send()
    }

    private func startSession(_ m: VirtualMachine) {
        guard Machines.shared.startRefusal(m.id) == nil, core.send(.start(m.id)) == .accepted else { return } // a job holds the disk
        machine = m
        Machines.shared.clearIssue(of: m.id, reason: .stoppedByItself)
        gate = Self.makeGate()
        gateRule = current?.requireFaceID
        inactive = scenePhase != .active
        choiceKey = current.map(ScreenChoiceKey.init)
        screenLink.attach(display: display)
        screenLink.machineState(state)
        let presentation = MachinePresentation(display: display, aspect: layoutAspect)
        self.presentation = presentation
        LegacyExternalDisplay.shared.begin(presentation)
        clipboardTask = Task { await Sharing.followGuestClipboard() }
        beginRun()
    }

    private func beginRun() {
        if let now = current { machine = now } // a restart takes the settings that waited for it
        guard let m = machine else { return }
        error = nil // before the first frame: a stale stopped card must not show
        readout = EngineReadout()
        (vitals, lastSample, drawWatch, guestDrew) = (nil, nil, DrawWatch(), false)
        runTask?.cancel()
        keyboardTask?.cancel()
        runTask = Task { @MainActor [weak self] in await self?.run(m) }
        keyboardTask = Task { @MainActor [weak self] in await self?.followGuestKeyboard() }
    }

    /// The start screen shows a failure. With none up (a restart from inside Linux) the list has to say it.
    private func bootDidFail() {
        core.send(.bootFailed)
        guard StartModel.shared.progress == nil, let id = machine?.id else { return }
        Machines.shared.setIssue(.stoppedAtStart, detail: error, of: id)
        let close = screenClose
        core.send(.leaveScreen)
        endSession()
        close?()
    }

    /// A start of the same machine again.
    func restart() {
        guard let m = machine, core.send(.start(m.id)) == .accepted else { return }
        beginRun()
    }

    // MARK: Layout the guest follows

    /// The shape of the guest's picture now.
    var layoutAspect: CGFloat {
        let m = current
        if let mode = externalMode ?? (m?.followsPhoneScreen == true ? windowMode : nil) { return CGFloat(mode.w) / CGFloat(mode.h) }
        return m?.aspect ?? 1
    }

    /// The size the guest really has, for the pointer's pixels.
    var guestScreen: (width: Int, height: Int) {
        if let m = liveMode { return (m.w, m.h) }
        return machine?.screen ?? (width: 1, height: 1)
    }

    private func reportGuest() {
        ExternalScreenReport.shared.guest = liveMode.flatMap { m in externalMode != nil ? (m, guestScale(for: m)) : nil }
    }

    /// The window changed (rotation): the frame moves at once, the guest's mode follows after the debounce.
    func windowChanged(_ window: WindowKey) {
        let full = window.size, insets = window.insets
        lastWindow = window
        guard current?.followsPhoneScreen == true, full.width > 0 else { return }
        // The keyboard raises SwiftUI's bottom inset; the window's own inset does not hold it.
        let bottom = Self.windowBottom ?? insets.bottom
        let room = DisplayModePolicy.phoneRoom(window: full, safe: insets, windowBottom: bottom,
                                               whole: wholeScreen(landscape: full.width > full.height), controls: current?.fullScreen != true)
        let mode = DisplayModePolicy.phoneMode(window: full, insets: room, nativeScale: Device.nativeScale)
        guard mode != windowMode else { return }
        TuxLog.log("display", "window \(Int(full.width))x\(Int(full.height)) pt, safe insets t\(insets.top) l\(insets.left) b\(insets.bottom) (used \(bottom)) r\(insets.right), typing \(typing), "
                   + "scale \(Device.nativeScale) -> \(mode.w)x\(mode.h)")
        windowMode = mode
        guard var f = follower else { return }
        let pending = f.orientation(mode, now: ProcessInfo.processInfo.systemUptime)
        follower = f
        schedule(pending)
    }

    /// An external screen came or went: the guest follows its size, and the machine remembers it.
    private func externalChanged(_ pixels: CGSize?) {
        guard core.machine != nil else { return }
        saveExternalScreen(pixels)
        TuxLog.log("display", "external screen \(pixels.map { "\(Int($0.width))x\(Int($0.height))" } ?? "gone")")
        applyLinuxScreen()
    }

    /// The screen choice changed in settings: the guest takes it at once.
    private func screenChoiceChanged() {
        guard core.machine != nil else { return }
        if let lastWindow { windowChanged(lastWindow) } // the phone mode may be stale after a fixed size
        applyLinuxScreen(rescale: true)
    }

    /// The target for the saved choice and the screens there now, sent through the follower.
    private func applyLinuxScreen(rescale: Bool = false) {
        guard let m = current, core.machine != nil else { return }
        let mode = DisplayModePolicy.linuxTarget(fixed: fixedMode(m), live: display.externalPixels,
                                                 remembered: m.lastExternalScreen.map { CGSize(width: $0.width, height: $0.height) },
                                                 wantsExternal: m.screenFollowsExternal == true)
        externalMode = mode
        TuxLog.log("display", "linux screen choice -> guest \(mode.map { "\($0.w)x\($0.h)" } ?? "phone mode")\(display.isRemote ? " (iPad, scale \(display.externalScale.map { "\($0)" } ?? "auto"))" : "")")
        guard var f = follower else { return } // before boot, run() reads it
        let delay = display.isRemote ? ModeFollower.remoteDelay : ModeFollower.externalDelay
        let pending = f.externalDisplay(mode, now: ProcessInfo.processInfo.systemUptime, delay: delay, rescale: rescale && (display.isRemote || mode == nil))
        follower = f
        schedule(pending)
    }

    private func schedule(_ pending: ModeFollower.Pending?) {
        modeTask?.cancel()
        guard let pending else { return }
        modeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let wait = pending.at - ProcessInfo.processInfo.systemUptime
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000) }
                guard !Task.isCancelled else { return }
                var f = self.follower
                if let m = f?.take(now: ProcessInfo.processInfo.systemUptime) {
                    let nudge = f?.sameSize == true
                    self.follower = f
                    self.liveMode = m
                    let scale = self.guestScale(for: m)
                    tux_vm_set_display_scale(scale) // before the mode: the guest reads both when the mode event comes
                    if nudge {
                        // The guest reads the scale at a display event, and a same-size mode makes none: shrink for a moment.
                        tux_vm_set_display(UInt32(max(m.w - 8, 8)), UInt32(m.h))
                        TuxLog.log("session", "linux screen scale \(scale) only: size nudged \(max(m.w - 8, 8))x\(m.h), then \(m.w)x\(m.h)")
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        guard !Task.isCancelled else { return }
                    }
                    tux_vm_set_display(UInt32(m.w), UInt32(m.h))
                    TuxLog.log("session", "linux screen \(m.w)x\(m.h) scale \(scale) (\(self.externalMode != nil ? "external" : "phone"))")
                    return
                }
                if f?.pending == nil { return }
            }
        }
    }

    private func saveExternalScreen(_ pixels: CGSize?) {
        guard let pixels, let id = machine?.id else { return }
        let size = PixelSize(width: Int(pixels.width), height: Int(pixels.height))
        guard var current = Machines.shared.all.first(where: { $0.id == id }), current.lastExternalScreen != size else { return }
        current.lastExternalScreen = size
        Machines.shared.update(current)
    }

    /// The external screen's guest mode, if a screen is there or shows up within about a second of boot.
    private func bootExternalMode() async -> GuestMode? {
        func mode() -> GuestMode? { display.externalPixels.map { DisplayModePolicy.externalMode(pixels: $0) } }
        if let m = mode() { return m }
        let present = UIApplication.shared.connectedScenes.contains { $0.session.role == .windowExternalDisplayNonInteractive }
        guard present else { return nil }
        for _ in 0..<20 where !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let m = mode() { return m }
        }
        return nil
    }

    // MARK: Keyboard and clipboard

    /// A Linux desktop says when the focused program wants text (tux-keyboard): the keyboard comes and goes with it.
    private func followGuestKeyboard() async {
        KeyboardFrame.start() // before the console can hide the probe
        var seq: UInt = 0
        _ = tux_share_keyboard_wanted(&seq)
        keyboardFollow = KeyboardFollow(seq: seq)
        var lastDecision = ""
        while !Task.isCancelled {
            let wanted = tux_share_keyboard_wanted(&seq) != 0
            screenLink.setTextWanted(wanted)
            // With an iPad linked its wish and its hardware keyboard count too (KeyboardPlacement).
            let pad = screenLink.padKeyboard
            let inputs = KeyboardPlacement.Inputs(linked: pad.linked, wish: pad.wish, hideWithHardware: pad.hideWithHardware,
                                                  phoneHardware: GCKeyboard.coalesced != nil, padHardware: pad.padHardware, wanted: wanted || typing)
            let venue = KeyboardPlacement.venue(inputs)
            let text = KeyboardPlacement.text(inputs, venue)
            if text != lastDecision {
                lastDecision = text
                TuxLog.log("keyboard", "decision \(text)")
            }
            var could = inputs
            could.wanted = true
            let phoneMay = KeyboardPlacement.venue(could) == .phone
            // A linked iPad that gets the keyboard, or hides it for a hardware keyboard, leaves none on this phone.
            if pad.linked, !phoneMay, typing { typing = false }
            // The console has the keys while it shows. A hardware keyboard needs no keyboard on the screen.
            let follows = (UserDefaults.standard.object(forKey: KeyboardFollow.storageKey) as? Bool) ?? true
            let allowed = follows && state == 1 && !consoleShown && phoneMay && !core.screenAway
            // Nor during a drag: the keyboard would cover the pad's keys under the finger. It moves when the drag ends.
            let held = PointerButtons.guest.anyDown
            if let show = keyboardFollow.poll(wanted: wanted, seq: seq, typing: typing, allowed: allowed, held: held) { typing = show }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    // MARK: Additions sheets

    /// Opens the wizard now, or when the machine page has closed.
    func openWizard(_ request: AdditionsWizardRequest) {
        if screenClose == nil { // no screen: it waits for the return
            pendingWizard = request
        } else if showDetails {
            pendingWizard = request
            showDetails = false
        } else {
            wizard = request
        }
    }

    /// The Additions job and the wizard decide two of the phases.
    private func syncAdditionsPhase() {
        guard let m = current, core.machine != nil else { return }
        let job = additions.state.running
        let planned = firstStart.isActive // the plan's own account step is setup, not an update
        let account = m.guestUser != nil && !planned
        if (job || planned || wizard != nil || pendingWizard != nil) && !account { core.send(.setupBegan) } else if core.phase == .firstStartSetup { core.send(.setupEnded) }
        if job && account { core.send(.updateBegan) } else if core.phase == .updatingAdditions { core.send(.updateEnded) }
        objectWillChange.send()
    }

    // MARK: Running

    private func run(_ machine: VirtualMachine) async {
        error = nil
        readout = EngineReadout()
        zoom = 1
        #if DEBUG
        if let text = ProcessInfo.processInfo.environment["TUX_SESSION_ZOOM"], let level = Double(text) { zoom = level }
        #endif
        tux_vm_screen_touch_cancel()
        zoomCentre = CGPoint(x: 0.5, y: 0.5)
        shutdownOverdue = false
        consoleChoice = current?.showsConsole == true ? .console : .screen
        console.reset()
        console.start()
        while tux_vm_state() == 3 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard !Task.isCancelled else { return }
        gate.end() // a restart asks again
        KeychainStore.shared.setUnlocked(false)
        askToOpen()
        while gate.phase != .open { // a refusal waits here for Try Again or Close
            guard !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        KeepAwake.set(.machine, true) // a lock suspends the app, and the machine with it
        if !core.screenAway {
            KeepAwake.set(.screen, true)
            HardwareMouse.shared.start()
        }
        let ram = GuestMemory.prepare(machine)
        SwapDisk.prepare(current ?? machine, ramMB: ram)
        TuxLog.log("session", "available memory \(tux_available_memory() >> 20) MB")
        guard ram >= 1024 else {
            error = "There is not room for this machine's memory: it needs a few GB of free storage."
            bootDidFail()
            return
        }
        grantedMB = Int(ram)
        grantedCPUs = cpus
        var buffer = [CChar](repeating: 0, count: 256)
        JITBootstrap.releaseLingeringDebugger()
        Sharing.prepare()
        // After the Face ID check: the folders are private. They stay open while the wallet is locked (decision 6).
        FolderSession.shared.start(current ?? machine)
        ForwardSession.shared.start(current ?? machine)
        KeychainStore.shared.attach(machine)
        openWallet()
        DeviceStatus.shared.start { [display] in !display.isExternal }
        EngineTuning.apply()
        let saved = current ?? machine
        var phone = GuestMode(w: saved.screen.width, h: saved.screen.height)
        if saved.followsPhoneScreen {
            while windowMode == nil && !Task.isCancelled {
                if let lastWindow { windowChanged(lastWindow) } // the screen's first report came before the session had a machine
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard !Task.isCancelled, let mode = windowMode else { return }
            phone = mode
        }
        let fixed = fixedMode(saved)
        let live = fixed == nil ? await bootExternalMode() : nil // a fixed size ignores screens
        guard !Task.isCancelled else { return }
        if current?.followsPhoneScreen == true, let latest = windowMode { phone = latest } // rotation during the wait
        let remembered = saved.lastExternalScreen.map { CGSize(width: $0.width, height: $0.height) }
        let external = DisplayModePolicy.linuxTarget(fixed: fixed, live: live.map { CGSize(width: $0.w, height: $0.h) },
                                                 remembered: remembered, wantsExternal: saved.screenFollowsExternal == true)
        let boot = external ?? phone
        externalMode = external
        liveMode = boot
        follower = ModeFollower(initial: boot, phone: phone, external: external)
        tux_vm_set_display_scale(guestScale(for: boot))
        tux_vm_set_display(UInt32(boot.w), UInt32(boot.h))
        TuxLog.log("session", "linux screen \(guestScreen.width)x\(guestScreen.height)\(current?.followsPhoneScreen == true ? " (phone native, scale 2)" : "")\(machine.accel == true ? ", graphics acceleration" : "")\(machine.decodesVideo ? ", video decode" : "")\(machine.encodesVideo ? ", video encode" : "")")
        core.send(.booting)
        let rc = tux_vm_boot_linux(machine.firmware.path, machine.disk.path, ram, Int32(cpus), machine.accel == true ? 1 : 0,
                                   machine.decodesVideo ? 1 : 0, machine.encodesVideo ? 1 : 0, &buffer, buffer.count)
        if rc != 0 {
            error = String(cString: buffer)
            FolderSession.shared.end()
            ForwardSession.shared.end()
            bootDidFail()
            return
        }
        started = Date()
        if tux_vm_swap_mb() > 0 { TuxLog.log("session", "swap disk \(tux_vm_swap_mb()) MB") }
        additions.begin(current ?? machine) // after the boot: the engine made a new, empty log of events
        // The prompt on the Installed screen asked for the wizard: it waits at Connect until the guest answers
        let hint = SetupHint.take(machine.id)
        let planned = firstStart.begin(machine: current ?? machine, guest: additions)
        additions.promptSuppressed = planned // a machine with a plan never gets the old prompt or wizard
        if !planned, hint, additions.insert() { openWizard(AdditionsWizardRequest()) }
        var used = Machines.shared.all.first { $0.id == machine.id } ?? machine // keeps lastExternalScreen
        used.lastUsed = started
        Machines.shared.update(used)
        var lastBlocks = tux_vm_blocks()
        var lastTime = Date()
        var lastGPUFrames = tux_vm_gpu_frames()
        var lastPerf = [UInt64](repeating: 0, count: Int(TUX_VM_PERF_N))
        var tick = 0
        while !Task.isCancelled {
            state = tux_vm_state()
            if state == 3 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            let uptime = ProcessInfo.processInfo.systemUptime
            if core.phase == .shuttingDown && core.shutdownOverdue(now: uptime) { shutdownOverdue = true }
            cpusOn = tux_vm_cpus_on()
            let hadUserCode = userCode
            userCode = userCode || tux_vm_guest_el0() != 0
            if userCode && !hadUserCode {
                core.send(.guestRan)
                debugScheduleLeave()
            }
            let now = Date(), blocks = tux_vm_blocks()
            blocksPerSecond = Double(blocks &- lastBlocks) / max(now.timeIntervalSince(lastTime), 0.001)
            lastBlocks = blocks
            lastTime = now
            framesOut = tux_vm_net_frames(1)
            framesIn = tux_vm_net_frames(0)
            helperRunning = Sharing.helperRunning
            log = Array(TuxLog.recentLines(200))
            let heat = ProcessInfo.processInfo.thermalState
            if heat.rawValue != thermalState.rawValue {
                thermalState = heat
                TuxLog.log("session", "thermal state: \(Self.thermalLabel(heat))")
            }
            if state == 2 {
                engineStopped()
                let outcome = tux_vm_exit_outcome()
                let asked = core.phase == .shuttingDown || core.phase == .forceStopped
                let stop: StopOutcome
                switch outcome {
                case Int32(TUX_VM_OUTCOME_SHUTDOWN.rawValue): stop = .shutdown
                case Int32(TUX_VM_OUTCOME_RESTART.rawValue): stop = .restart
                case Int32(TUX_VM_OUTCOME_HOST_STOP.rawValue): stop = .hostStop
                default: stop = .error
                }
                let canStart = tux_vm_can_start() != 0, reason = String(cString: tux_vm_exit_reason())
                if !(stop == .restart && canStart) {
                    record(machine.id, asked: asked || stop == .shutdown, reason: reason)
                    core.send(.leaveScreen) // no card: the list says how it ended
                }
                core.send(.engineExited(stop, canStart: canStart))
                TuxLog.log("session", "the engine stopped (\(stop)): \(reason)")
                if core.phase == .off {
                    let close = screenClose
                    endSession()
                    close?()
                    break
                }
                if core.phase == .starting { beginRun() } // restart
                break
            }
            tick += 1
            logHost(heat)
            if tick % 10 == 1 { LiveRecord.write(liveRecord(machine.id)) }
            if tick % 10 == 0 {
                let gpuFrames = tux_vm_gpu_frames()
                TuxLog.log("perf", "blocks/s \(String(format: "%.0f", blocksPerSecond)), GPU frames/10s \(gpuFrames &- lastGPUFrames), "
                             + "network tx \(framesOut), rx \(framesIn), dns \(tux_vm_dns(0)) answered \(tux_vm_dns(2)) unanswered, "
                             + "thermal \(Self.thermalLabel(heat))")
                lastGPUFrames = gpuFrames
                ThermalProbe.shared.sampleLater()
                var perf = [UInt64](repeating: 0, count: Int(TUX_VM_PERF_N))
                tux_vm_perf(&perf)
                let d = zip(perf, lastPerf).map { $0 &- $1 }
                lastPerf = perf
                let pcs = (0..<8).map { tux_vm_cpu_pc(Int32($0)) }.filter { $0 != 0 }.map { String($0, radix: 16) }
                TuxLog.log("perf", "engine/10s exc \(d[0]) irq \(d[1]) tlbflush \(d[2]) translated \(d[3]) "
                             + "drops smc \(d[4]) ic \(d[5]) full \(d[6]) ijcreset \(d[7]) wfi \(d[8]) | "
                             + "entries fill \(d[9]) kick \(d[10]) exc \(d[11]) irq \(d[12]) cached \(d[13]) miss \(d[14]) | "
                             + "pc \(pcs.joined(separator: " "))")
                JITBootstrap.releaseLingeringDebugger()
            }
            if tick % 30 == 0 { TuxLog.logFootprint("session") } // how close to the limit, for a memory kill leaves no crash report
            if tick % 60 == 0 { MachinePreview.save(for: machine) }
            // An idle console guest is in user code for a few ms only: one look each second can miss it for ever.
            for _ in 0..<50 where !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000)
                if !userCode, tux_vm_guest_el0() != 0 {
                    userCode = true
                    core.send(.guestRan)
                    debugScheduleLeave()
                }
                noteDrawing()
            }
        }
    }

    private func record(_ id: UUID, asked: Bool, reason: String) {
        var run = liveRecord(id).lastRun
        run.cause = asked ? .asked : .engine
        run.detail = asked ? nil : reason
        Machines.shared.setLastRun(run, of: id)
        if !asked { saySelfStopped(id, reason) }
    }

    /// A problem that waits for the person (setup, a restart) says more than the stop: it stays.
    private func saySelfStopped(_ id: UUID, _ reason: String?) {
        guard Machines.shared.find(id)?.issue?.showing != true else { return }
        Machines.shared.setIssue(.stoppedByItself, detail: reason, of: id)
    }

    /// The engine is at state 2: everything the running guest had goes, the card or the list takes over.
    private func engineStopped() {
        typing = false
        showDetails = false
        wizard = nil
        firstStart.end()
        additions.stop()
        StickyKeys.shared.releaseAll()
        HardwareKeys.releaseAll()
        HardwareMouse.shared.stop()
        for reason in [KeepAwake.Reason.machine, .screen, .setup] { KeepAwake.set(reason, false) }
        gate.end() // no machine runs: the wallet locks
        KeychainStore.shared.setUnlocked(false)
        FolderSession.shared.end()
        ForwardSession.shared.end()
    }

    /// The session is over: nothing of it is left running, and the next start begins clean.
    private func endSession() {
        authTask?.cancel()
        authTask = nil
        readout = EngineReadout()
        error = nil
        runTask?.cancel()
        runTask = nil
        keyboardTask?.cancel()
        keyboardTask = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        modeTask?.cancel()
        modeTask = nil
        console.stop()
        releaseScreenInput()
        ExternalScreenReport.shared.guest = nil
        DeviceStatus.shared.stop()
        gate.end()
        KeychainStore.shared.setUnlocked(false)
        FolderSession.shared.end()
        ForwardSession.shared.end()
        firstStart.end()
        additions.stop()
        screenLink.end()
        if let presentation { LegacyExternalDisplay.shared.end(presentation) }
        presentation = nil
        #if DEBUG
        debugScheduled = false
        #endif
        follower = nil
        lastWindow = nil
        windowMode = nil
        liveMode = nil
        externalMode = nil
        display.guestHidden = false
        typing = false
        showDetails = false
        wizard = nil
        pendingWizard = nil
        choiceKey = nil
        machine = nil
        (vitals, lastSample, drawWatch, guestDrew) = (nil, nil, DrawWatch(), false)
        LiveRecord.write(nil)
        TuxLog.log("session", "session ended")
    }

    // MARK: From the person

    /// Asks Linux to turn off (tux_vm_shutdown); the run loop ends the session when the guest is off. Not running: the screen closes.
    func requestShutdown() {
        guard state == 1, let m = machine else {
            screenClose?()
            return
        }
        MachinePreview.saveNow(for: m)
        typing = false
        HardwareKeys.releaseAll() // a held key would spoil the engine's Ctrl-Alt-Del
        tux_vm_shutdown()
        core.send(.askShutdown(now: ProcessInfo.processInfo.systemUptime))
        shutdownOverdue = false
        objectWillChange.send()
    }

    /// The person gives Linux another wait before Force Stop is offered again.
    func keepWaiting() {
        core.send(.keepWaiting(now: ProcessInfo.processInfo.systemUptime))
        shutdownOverdue = false
        objectWillChange.send()
    }

    /// The engine stops at once. The loop ends the session at state 2.
    func forceStop() {
        tux_vm_stop()
        core.send(.forceStop)
        objectWillChange.send()
    }

    /// The Close button of a card, or of the lock cover.
    func closeScreen() { screenClose?() }

    // MARK: Gate and background

    func scenePhaseChanged(_ phase: ScenePhase) {
        scenePhase = phase
        if phase == .background { AppLock.shared.leave() } else if phase == .active { AppLock.shared.comeBack() }
        guard core.machine != nil else { return }
        inactive = phase != .active
        guard phase != .active else {
            display.refresh()
            setBackground(false)
            return
        }
        tux_vm_screen_touch_cancel()
        HardwareKeys.releaseAll()
        HardwareMouse.shared.releaseButtons()
        VolumeClicks.shared.releaseButtons()
        PointerButtons.guest.releaseAll()
        DeviceStatus.shared.leaveForeground()
        // An external screen's scene can keep the app out of the background: the machine runs on, the wallet locks.
        let away = SessionGate.away(scene: phase == .background ? .background : .inactive,
                                    appInBackground: UIApplication.shared.applicationState == .background, deviceLocking: false)
        if away.pause { setBackground(true) }
        else if away.lock { leaveGate() }
        else if phase == .inactive { setBackground(false) }
    }

    private func syncGuestHidden() { display.guestHidden = gate.blanksExternal(inactive: inactive) }

    /// Pauses in the background so iOS freezing it does not jump the guest's clock; a machine with graphics always pauses.
    private func setBackground(_ away: Bool) {
        if !away, gate.checked { leaveGate() } // the approval can have ended while iOS had stopped the app
        if away {
            leaveGate()
        } else if gate.phase == .away {
            askToOpen() // resumes when it passes
            return
        } else if gate.covered {
            return
        }
        firstStart.setBackground(away)
        let was = tux_vm_paused() != 0
        tux_vm_set_background(away ? 1 : 0) // sound keeps only a machine without acceleration running; it pauses when the sound stops
        let now = tux_vm_paused() != 0
        if now != was { TuxLog.log("session", now ? "paused in the background" : "resumed") }
    }

    /// The wallet locks and the next return asks again (SessionGate.away).
    private func leaveGate(deviceLocking: Bool = false) {
        gate.leave(approved: AppLock.shared.holds(gateRule), deviceLocking: deviceLocking)
        guard gate.phase == .away else { return } // still open: the approval holds
        typing = false
        KeychainStore.shared.setUnlocked(false)
    }

    /// The machine's own items after the gate, and the vault's when the machine may have them.
    private func openWallet() {
        syncVault()
        KeychainStore.shared.setUnlocked(gate.secretsUnlocked)
    }

    private func syncVault() {
        let m = current ?? machine
        let exposed = VaultExposure.allowed(checked: gate.checked, deviceProtected: gate.checked && SessionAuth.available, shares: m?.sharesVault)
        KeychainStore.shared.setApproves1Password(VaultExposure.approves1Password(exposed: exposed, unlocks: m?.unlocks1Password))
        KeychainStore.shared.setVault(exposed)
        vaultRule = [m?.sharesVault, m?.unlocks1Password]
    }

    func askToOpen() {
        guard let machine else { return }
        switch gate.ask(approved: AppLock.shared.holds(gateRule)) {
        case .nothing:
            return
        case .opened: // the approval holds, or TUX_AUTOPILOT
            if gate.check == .skippedForTest {
                TuxLog.log("session", "face id: skipped (TUX_AUTOPILOT); wallet \(gate.secretsUnlocked ? "unlocked by the test" : "locked")")
            }
            openWallet()
            setBackground(false)
        case .check(let ticket):
            gateMessage = nil
            let generation = core.generation
            authTask?.cancel()
            authTask = Task { @MainActor [weak self] in
                let outcome = await AppLock.shared.ask(machine.name)
                guard let self, !Task.isCancelled, self.core.isCurrent(generation) else { return } // an earlier session's answer
                switch outcome {
                case .passed:
                    self.gate.checked(ticket, passed: true)
                    guard self.gate.secretsUnlocked else { return } // the app left during the check
                    self.openWallet()
                    self.setBackground(false)
                case .failed(let message):
                    self.gate.checked(ticket, passed: false)
                    self.gateMessage = message
                }
            }
        }
    }

    // MARK: Testing (debug builds)

    #if DEBUG
    static let debugLeave = Notification.Name("tux.session.debug-leave")
    static let debugReturn = Notification.Name("tux.session.debug-return")
    private var debugScheduled = false

    /// Leaves the screen and comes back after `away` seconds.
    func debugLeaveAndReturn(away: TimeInterval) {
        guard core.machine != nil else { return }
        NotificationCenter.default.post(name: Self.debugLeave, object: nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(away * 1e9))
            NotificationCenter.default.post(name: Self.debugReturn, object: self?.machine)
        }
    }

    /// TUX_SESSION_LEAVE="<after>,<away>" (seconds): once the guest runs, leave after `after` and return after `away`.
    private func debugScheduleLeave() {
        guard !debugScheduled, let text = ProcessInfo.processInfo.environment["TUX_SESSION_LEAVE"] else { return }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return }
        debugScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(parts[0] * 1e9))
            TuxLog.log("session", "debug: leave the screen for \(parts[1]) s")
            self?.debugLeaveAndReturn(away: parts[1])
        }
    }
    #else
    private func debugScheduleLeave() {}
    #endif
}
