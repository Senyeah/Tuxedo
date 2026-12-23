// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import AVFAudio

@main
struct TuxApp: App {
    /// Answers for external display scenes before iOS 27 (LegacyExternalDisplay.swift).
    @UIApplicationDelegateAdaptor(TuxAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Order matters: TuxLog takes over stderr, so the engine's and the JIT
        // allocator's first lines land in Documents/tux.log too.
        TuxLog.start()
        TuxLog.log("boot", "address space: \(tux_largest_reservation_gb()) GB can be reserved in one piece")
        EngineTuning.apply()
        TuxLog.logFootprint("app-launch")
        TuxLog.log("gpu", GPUFamily.summary)
        JITBootstrap.noteLaunchState()
        Readiness.shared.start()
        TuxLog.log("app", "increased memory limit: \(Entitlements.increasedMemory ? "yes" : "no"); extended addressing: \(Entitlements.extendedAddressing ? "yes" : "no"); limit \(Entitlements.memoryLimitAtLaunch >> 20) MB")
        // Without the guard, a brk no debugger answers kills the app instead of failing.
        JITBootstrap.installTrapGuard()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        ScreensDebug.start() // DEBUG launch arguments; seeds files before the import below
        Machines.shared.collectImports()
        SessionOwner.shared.readLastLaunch()
        #if TUX_VKPROBE
        VKProbe.startIfAsked()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL { url in
                    TuxLog.log("app", "opened with \(url.absoluteString)") // tux:// back from LocalDevVPN
                    #if DEBUG
                    if url.host == "session-leave" { SessionOwner.shared.debugLeaveAndReturn(away: 5) }
                    #endif
                }
        }
    }
}

struct RootView: View {
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var jit = JITCoordinator.shared
    @ObservedObject private var controller = MachinesController.shared
    @ObservedObject private var start = StartModel.shared
    private let session = SessionOwner.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var demo: AdditionsDemo? // testing only: Autopilot additions-demo
    @AppStorage(DeskAppearance.key) private var appearance = DeskAppearance.system
    private var running: VirtualMachine? { controller.running }

    var body: some View {
        ZStack {
            MachinesScreen()
                .accessibilityHidden(running != nil || start.progress != nil)
            if let running {
                SessionView(machine: running) { controller.running = nil }
                    .id(running.id) // another machine is another screen
                    .environment(\.colorScheme, .dark) // still dark while it fades out over a light page
                    .accessibilityHidden(start.progress != nil)
                    .transition(.opacity)
                    .zIndex(1)
            }
            StartScreenHost().zIndex(2)
        }
        .background(WindowStyle(style: running != nil || start.progress != nil ? .dark : appearance.style))
                .onChange(of: scenePhase, initial: true) { _, phase in session.scenePhaseChanged(phase) } // the owner needs it while no screen shows the session
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: SessionOwner.debugLeave)) { _ in controller.running = nil } // the owner keeps the machine
        .onReceive(NotificationCenter.default.publisher(for: SessionOwner.debugReturn)) { note in
            if let machine = note.object as? VirtualMachine { controller.running = machine }
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: Autopilot.additionsDemo)) { note in
            let arg = note.object as? String
            let switching = arg == "switch"
            let step = switching ? AdditionsStep.desktop : arg.flatMap(AdditionsStep.init(rawValue:))
            demo = AdditionsDemo(request: AdditionsWizardRequest(step: step, intro: step == .account),
                                 additions: TuxAdditions.demo(switching: switching))
        }
        .fullScreenCover(item: $demo) { d in
            AdditionsWizardView(additions: d.additions, request: d.request, typeCommand: { _ in }, close: { demo = nil })
        }
        .task(id: scenePhase) {
            // Readiness follows the app out to LocalDevVPN and back. It also watches for a debugger (StikDebug can launch
            // Tuxedo before it attaches) and claims the region off the main thread.
            Readiness.shared.scenePhase(scenePhase)
            guard scenePhase == .active else { return }
            machines.collectImports()
            jit.enableAtLaunchIfAsked()
        }
        .task { // testing only: TUX_AUTOPILOT
            await Autopilot.run { machine in controller.start(machine) } // the same path as a tap
        }
    }
}

extension View {
    /// Husk's screens are written against an iOS 15 shim; Tuxedo needs iOS 17, so this is the real thing.
    func tuxDestination<D: Hashable, C: View>(for data: D.Type, @ViewBuilder destination: @escaping (D) -> C) -> some View {
        navigationDestination(for: data, destination: destination)
    }
}

/// The cover's item holds the demo's data: a closure that read a second state could see it unset.
struct AdditionsDemo: Identifiable {
    let id = UUID()
    let request: AdditionsWizardRequest
    let additions: TuxAdditions
}
