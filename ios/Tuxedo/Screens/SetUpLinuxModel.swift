// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

// Pure core of the Set Up Linux page: steps, failures, kill and return, texts. Needs ReadinessMachine.swift and JIT/JITNetworkAdvice.swift.

/// Why the built-in helper cannot run, as a kind (`ReadinessFacts.helperUnavailable` holds only the helper's own words).
enum SetUpLinuxHelperState: Equatable {
    case available
    case oldSystem          // iOS before 26
    case liveContainer
    case missing            // a sideloader left the helper out
    case simulator          // never on a phone
}

/// What the page needs besides the readiness machine. The adapter reads it off the main thread's snapshot.
struct SetUpLinuxEnvironment: Equatable {
    var device = "iPhone"
    var chipTooOld = false
    /// iOS 27: the device can pair with itself.
    var pairsOnDevice = true
    var helper = SetUpLinuxHelperState.available
}

enum SetUpLinuxNotSupported: Equatable {
    case chipTooOld, pairsOnlyFromIOS27, oldSystem, liveContainer, helperMissing, simulator
}

enum SetUpLinuxMode: Equatable {
    /// The four steps of the built-in helper.
    case steps
    /// All four steps are done.
    case done
    /// StikDebug, TrollStore or a jailbreak: the gate passes with no pairing.
    case otherMethod(ConnectMethod)
    case notSupported(SetUpLinuxNotSupported)
}

enum SetUpLinuxAction: Equatable {
    case startPairing, cancelPairing, pairAgain
    case openSettings
    case getLocalDevVPN, connectLocalDevVPN, openLocalDevVPN
    /// Run the check again; the VPN is connected first when `connectVPN`.
    case retryCheck(connectVPN: Bool)
    case retryTest
    case resetSupportFiles
    case otherWays
    case finish, close
}

struct SetUpLinuxButton: Equatable {
    var action: SetUpLinuxAction
    var title: String
}

struct SetUpLinuxRow: Equatable {
    var step: SetupStep
    var title: String
    var state: StepState
    var stateWord: String
    var isCurrent: Bool
    /// One fact for each line. Shown for the current row only.
    var detail: [String]
    /// The pairing code, when the device asked for it (step 1).
    var code: String?
    var buttons: [SetUpLinuxButton]
    var note: String?
    /// What a later step will do.
    var hint: String?
}

struct SetUpLinuxPage: Equatable {
    var mode: SetUpLinuxMode
    var rows: [SetUpLinuxRow]
    var current: SetupStep?
    /// The one prominent button; nil while the page waits for something.
    var primary: SetUpLinuxButton?
    /// The plain button under it.
    var secondary: SetUpLinuxButton?
    var intro: [String]
    /// Mode lines (Done, Not Supported, other method).
    var headline: [String]
    /// "Step 1 of 3: Pair".
    var stepLine: String? = nil
    /// Where in Settings the code goes, while pairing runs.
    var path: [String] = []
    /// The line under the prominent button.
    var footnote: String? = nil
}

/// What the page shows of the pairing in progress (the `OnDevicePairing` values the adapter copies).
struct SetUpLinuxPairingView: Equatable {
    var code: String?
    var backgroundLimited = false
    /// Notifications are allowed, so the code also arrives as one.
    var notifies = false
}

enum SetUpLinuxModel {
    // MARK: Page

    static func page(machine m: ReadinessMachine, env: SetUpLinuxEnvironment,
                     pairing: SetUpLinuxPairingView = SetUpLinuxPairingView()) -> SetUpLinuxPage {
        let mode = mode(machine: m, env: env)
        let intro = ["Allow Linux once on this \(env.device). Nothing leaves the \(env.device)."]
        switch mode {
        case .notSupported(let kind):
            let text = notSupportedText(kind, device: env.device)
            return SetUpLinuxPage(mode: mode, rows: [], current: nil, primary: text.button, secondary: nil,
                                  intro: [], headline: text.lines)
        case .otherMethod(let method):
            return SetUpLinuxPage(mode: mode, rows: [], current: nil,
                                  primary: SetUpLinuxButton(action: .finish, title: "Done"),
                                  secondary: SetUpLinuxButton(action: .otherWays, title: "Other Ways to Allow Linux"),
                                  intro: [], headline: [otherMethodLine(method)])
        case .done:
            return SetUpLinuxPage(mode: mode, rows: rows(machine: m, env: env, pairing: pairing, current: nil),
                                  current: nil, primary: SetUpLinuxButton(action: .finish, title: "Done"),
                                  secondary: SetUpLinuxButton(action: .otherWays, title: "Other Ways to Allow Linux"),
                                  intro: [], headline: ["Linux works on this \(env.device)."])
        case .steps:
            let current = currentStep(m)
            let pairingNow = current == .allowPairing && m.state(of: .allowPairing) == .working
            let button = current.flatMap { primary(for: $0, machine: m, env: env) }
            var rows = rows(machine: m, env: env, pairing: pairing, current: current)
            // The prominent button is not repeated inside its row.
            for i in rows.indices where rows[i].isCurrent { rows[i].buttons.removeAll { $0 == button } }
            var page = SetUpLinuxPage(mode: mode, rows: rows, current: current,
                                      primary: button,
                                      secondary: SetUpLinuxButton(action: .otherWays, title: "Other Ways to Allow Linux"),
                                      intro: intro, headline: [])
            if let i = rows.firstIndex(where: \.isCurrent) { page.stepLine = "Step \(i + 1) of \(rows.count): \(rows[i].title)" }
            if pairingNow {
                page.path = settingsPath
                if pairing.backgroundLimited { page.footnote = "Open Settings at once, because Tuxedo can wait 30 seconds." }
            }
            return page
        }
    }

    static func mode(machine m: ReadinessMachine, env: SetUpLinuxEnvironment) -> SetUpLinuxMode {
        if env.chipTooOld { return .notSupported(.chipTooOld) }
        // Linux already works (a debugger at launch, a held region, a device that grants its own): whatever the system or container.
        let f = m.facts
        if f.launchReady || f.regionHeld || f.silentCheck == .ready || f.canGrantOwnJIT { return .done }
        let method = m.facts.method
        if method != .builtIn { return .otherMethod(method) }
        switch env.helper {
        case .missing: return .notSupported(.helperMissing)
        case .liveContainer: return .notSupported(.liveContainer)
        case .oldSystem: return .notSupported(.oldSystem)
        case .simulator: return .notSupported(.simulator)
        case .available: break
        }
        // iOS 26 runs the helper but cannot make the pairing: a pairing file made elsewhere still passes.
        if !env.pairsOnDevice, !m.facts.hasPairing { return .notSupported(.pairsOnlyFromIOS27) }
        return m.setupComplete ? .done : .steps
    }

    /// The first step that is not done.
    static func currentStep(_ m: ReadinessMachine) -> SetupStep? {
        SetupStep.allCases.first { m.state(of: $0) != .done }
    }

    // MARK: Rows

    static let settingsPath = ["Settings", "Privacy & Security", "Developer Mode", "Pair with Tuxedo"]

    static func title(_ step: SetupStep) -> String {
        switch step {
        case .allowPairing: return "Pair"
        case .getVPN: return "Get LocalDevVPN"
        case .check, .test: return "Test Linux"
        }
    }

    static func hint(_ step: SetupStep) -> String? {
        switch step {
        case .allowPairing: return nil
        case .getVPN: return "Opens the App Store"
        case .check, .test: return "About 1 minute, by itself"
        }
    }

    /// VoiceOver's word. The next step and the later ones never share it.
    static func stateWord(_ state: StepState, isCurrent: Bool) -> String {
        switch state {
        case .waiting: return isCurrent ? "Next" : "Later"
        case .working: return "Working"
        case .done: return "Done"
        case .needsAttention: return "Needs attention"
        }
    }

    /// "4:12 left. The code is in a notification too."
    static func codeNote(secondsLeft: Int?, hasCode: Bool, notifies: Bool) -> String? {
        var parts: [String] = []
        if let s = secondsLeft { parts.append(String(format: "%d:%02d left.", max(s, 0) / 60, max(s, 0) % 60)) }
        if hasCode, notifies { parts.append("The code is in a notification too.") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Three parts: the check and the test of Linux are one for the person.
    private static func rows(machine m: ReadinessMachine, env: SetUpLinuxEnvironment, pairing: SetUpLinuxPairingView,
                             current: SetupStep?) -> [SetUpLinuxRow] {
        let last: SetupStep = m.state(of: .check) == .done ? .test : .check
        return [.allowPairing, .getVPN, last].map { step in
            let state = m.state(of: step)
            let isCurrent = step == current
            var row = SetUpLinuxRow(step: step, title: title(step), state: state,
                                    stateWord: stateWord(state, isCurrent: isCurrent), isCurrent: isCurrent, detail: [], code: nil, buttons: [])
            guard isCurrent else {
                if step == .allowPairing, state == .done, env.pairsOnDevice, m.facts.hasPairing {
                    row.buttons = [SetUpLinuxButton(action: .pairAgain, title: "Pair Again")]
                }
                if state != .done { row.hint = hint(step) }
                return row
            }
            switch step {
            case .allowPairing: fillPairing(&row, m, env, pairing)
            case .getVPN: fillVPN(&row, env)
            case .check: fillCheck(&row, m, env)
            case .test: fillTest(&row, m, env)
            }
            return row
        }
    }

    private static func fillPairing(_ row: inout SetUpLinuxRow, _ m: ReadinessMachine, _ env: SetUpLinuxEnvironment,
                                    _ p: SetUpLinuxPairingView) {
        switch row.state {
        case .working:
            row.code = p.code
            if p.code == nil { row.detail = ["Tap Pair with Tuxedo in Settings to get the code."] }
            row.buttons = [SetUpLinuxButton(action: .openSettings, title: "Open Settings"),
                           SetUpLinuxButton(action: .cancelPairing, title: "Cancel Pairing")]
        case .needsAttention(.pairing(let kind)):
            let text = pairingFailure(kind)
            row.detail = text.lines
            row.buttons = text.buttons
        default:
            row.detail = ["Turn on Wi-Fi.", "Tap Start Pairing.",
                          "Tap Allow when iOS asks for Local Network and notifications."]
        }
    }

    private static func fillVPN(_ row: inout SetUpLinuxRow, _ env: SetUpLinuxEnvironment) {
        row.detail = ["LocalDevVPN is a free app that lets Tuxedo reach this \(env.device).", "Tuxedo cannot install it for you."]
    }

    private static func fillCheck(_ row: inout SetUpLinuxRow, _ m: ReadinessMachine, _ env: SetUpLinuxEnvironment) {
        switch m.check {
        case .connecting(let stalled):
            if stalled {
                row.detail = ["Open LocalDevVPN and tap Connect."]
                row.buttons = [SetUpLinuxButton(action: .openLocalDevVPN, title: "Open LocalDevVPN")]
            } else {
                row.detail = ["Tuxedo is connecting LocalDevVPN.", "If iOS asks to add a VPN setting, tap Allow."]
            }
        case .preparing:
            row.detail = ["Tuxedo is preparing this \(env.device)."] + (m.prepareSlow ? [slowLine] : [])
        case .retrying(let next):
            row.detail = [JITRetryPolicy.statusText(nextAttempt: next)]
        case .resetting:
            row.detail = ["Tuxedo is deleting the support files."]
        case .failed(let failure):
            let text = failureText(failure, step: .check, device: env.device)
            row.detail = text.lines
            row.buttons = text.buttons
        case .idle:
            row.detail = ["Tuxedo connects LocalDevVPN, then prepares Apple's developer files in about 1 minute."]
            // Connected already: the check starts by itself.
            if !m.facts.vpnConnected { row.note = "If iOS asks to add a VPN setting, tap Allow." }
        }
    }

    private static func fillTest(_ row: inout SetUpLinuxRow, _ m: ReadinessMachine, _ env: SetUpLinuxEnvironment) {
        if case .needsAttention(.connect(let failure)) = row.state {
            let text = failureText(failure, step: .test, device: env.device)
            row.detail = text.lines
            var buttons = text.buttons
            if m.showsResetSupport {
                buttons.append(SetUpLinuxButton(action: .resetSupportFiles, title: "Reset Support Files"))
                row.note = "Tuxedo deletes the files it prepared, then prepares them again."
            }
            row.buttons = buttons
            return
        }
        if case .retrying(let next) = m.connect {
            row.detail = [JITRetryPolicy.statusText(nextAttempt: next)]
            return
        }
        if m.connect == .preparing {
            row.detail = ["Tuxedo is preparing this \(env.device)."] + (m.prepareSlow ? [slowLine] : [])
            return
        }
        row.detail = ["Tuxedo tests Linux support for up to 90 seconds. Keep Tuxedo open."]
    }

    /// Shown from 90 s of a check, with no failure.
    static let slowLine = "This can take a few minutes on a slow network."


    // MARK: Primary button

    static func primary(for step: SetupStep, machine m: ReadinessMachine, env: SetUpLinuxEnvironment) -> SetUpLinuxButton? {
        switch (step, m.state(of: step)) {
        case (.allowPairing, .waiting):
            return SetUpLinuxButton(action: .startPairing, title: "Start Pairing")
        case (.allowPairing, .needsAttention(.pairing(let kind))):
            // The table's first button of each failure is the one to press.
            return pairingFailure(kind).buttons.last { $0.action != .openSettings }
        case (.allowPairing, .working):
            return SetUpLinuxButton(action: .openSettings, title: "Open Settings")
        case (.allowPairing, _):
            return nil
        case (.getVPN, _):
            return SetUpLinuxButton(action: .getLocalDevVPN, title: "Get LocalDevVPN")
        case (.check, .waiting):
            return m.facts.vpnConnected ? nil
                : SetUpLinuxButton(action: .connectLocalDevVPN, title: "Connect LocalDevVPN")
        case (.check, .needsAttention(.connect(let failure))):
            if case .connecting(stalled: true) = m.check {
                return SetUpLinuxButton(action: .openLocalDevVPN, title: "Open LocalDevVPN")
            }
            return failureText(failure, step: .check, device: env.device).primary
        case (.test, .needsAttention(.connect(let failure))):
            return failureText(failure, step: .test, device: env.device).primary
        default:
            return nil
        }
    }

    // MARK: Failures

    struct FailureText: Equatable {
        var lines: [String]
        var buttons: [SetUpLinuxButton]
        /// The button that is prominent.
        var primary: SetUpLinuxButton?
    }

    /// Step 1 (design 3.1b).
    static func pairingFailure(_ kind: PairingFailure) -> (lines: [String], buttons: [SetUpLinuxButton]) {
        let start = SetUpLinuxButton(action: .startPairing, title: "Start Pairing")
        let again = SetUpLinuxButton(action: .startPairing, title: "Try Again")
        let settings = SetUpLinuxButton(action: .openSettings, title: "Open Settings")
        switch kind {
        case .localNetworkRefused:
            return (["Turn on Local Network for Tuxedo in Settings, Apps, Tuxedo."], [settings, again])
        case .cannotAnnounce:
            return (["Tuxedo could not announce itself. Turn on Wi-Fi."], [again])
        case .timedOut:
            return (["Pairing timed out. Tap Start Pairing and finish within 5 minutes."], [start])
        case .backgroundEnded:
            return (["iOS stopped Tuxedo before pairing finished. Tap Start Pairing, then open Settings at once."], [start])
        case .failed:
            return (["Pairing failed. Tap Start Pairing."], [start])
        case .fileNotSaved:
            return (["Tuxedo could not save the pairing. Tap Start Pairing."], [start])
        }
    }

    /// Steps 3 and 4 (design 3.1d), plain words.
    static func failureText(_ failure: ConnectFailure, step: SetupStep, device: String) -> FailureText {
        let connect = SetUpLinuxButton(action: .connectLocalDevVPN, title: "Connect LocalDevVPN")
        let open = SetUpLinuxButton(action: .openLocalDevVPN, title: "Open LocalDevVPN")
        let get = SetUpLinuxButton(action: .getLocalDevVPN, title: "Get LocalDevVPN")
        let pairAgain = SetUpLinuxButton(action: .pairAgain, title: "Pair Again")
        let retry = step == .test
            ? SetUpLinuxButton(action: .retryTest, title: "Try Again")
            : SetUpLinuxButton(action: .retryCheck(connectVPN: false), title: "Try Again")
        // At step 3 a VPN button starts the check again with the VPN connected first.
        let connectHere = step == .test ? connect : SetUpLinuxButton(action: .retryCheck(connectVPN: true), title: "Connect LocalDevVPN")
        func make(_ lines: [String], _ buttons: [SetUpLinuxButton], primary: SetUpLinuxButton? = nil) -> FailureText {
            FailureText(lines: lines, buttons: buttons, primary: primary ?? buttons.last)
        }
        switch failure {
        case .unreachable:
            return make(["Tuxedo could not reach this \(device).", "Connect LocalDevVPN, then try again."], [connectHere, retry])
        case .pairingRefused:
            return make(["This \(device) no longer accepts the pairing. Pair again.", "Check that LocalDevVPN is connected."],
                        [connectHere, pairAgain], primary: pairAgain)
        case .cellularOnly:
            return make(["LocalDevVPN can show Connected while iOS uses cellular. Join any Wi-Fi once, "
                         + "or turn Cellular Data off and on, and turn off other VPNs."], [connectHere, retry])
        case .vpnNotConnected:
            return make(["Open LocalDevVPN and tap Connect."], [open], primary: open)
        case .vpnMissing:
            return make(["LocalDevVPN is not installed.", "Get it from the App Store."], [get], primary: get)
        case .noPairing:
            return make(["Linux support needs pairing again."], [pairAgain], primary: pairAgain)
        case .helperTimeout:
            return make(["Linux support did not turn on. Connect LocalDevVPN and try again."], [retry])
        case .helperNotStarted:
            return make(["Tuxedo's helper did not start. Close Tuxedo and open it again."], [retry])
        case .prepareTimeout:
            return make(["Preparing this \(device) took too long. Connect LocalDevVPN and try again."], [retry])
        case .scriptMissing:
            return make(["Install Tuxedo again, because a file is missing."], [])
        case .helperUnavailable(let reason):
            return make([reason], [])
        case .regionNotHeld(let reason):
            var lines = ["Tuxedo could not reserve memory for Linux."]
            if let reason { lines.append(reason) }
            return make(lines, [retry])
        case .other(let message):
            return make(["Linux support did not turn on.", message], [retry])
        case .externalTimeout(.stikDebug):
            return make(["StikDebug did not attach. Check that it is installed."], [retry])
        case .externalTimeout(.trollStore):
            return make(["TrollStore did not turn Linux support on.", "Turn on URL Scheme in TrollStore's Settings."], [retry])
        case .externalMissing(.stikDebug):
            return make(["StikDebug is not installed."], [])
        case .externalMissing(.trollStore):
            return make(["Tuxedo could not open TrollStore."], [])
        case .jailbreakNotAllowed:
            return make(["Turn on Allow JIT in Apps in Dopamine, then open Tuxedo again."], [])
        }
    }

    // MARK: Modes

    static func notSupportedText(_ kind: SetUpLinuxNotSupported, device: String) -> (lines: [String], button: SetUpLinuxButton) {
        let close = SetUpLinuxButton(action: .close, title: "Close")
        let other = SetUpLinuxButton(action: .otherWays, title: "Other Ways to Allow Linux")
        switch kind {
        case .chipTooOld:
            return (["Linux does not run on this \(device).", "Linux needs an A14 or M1 chip or newer."], close)
        case .pairsOnlyFromIOS27:
            return (["This \(device) cannot pair with itself on iOS 26.", "On iOS 26, use a pairing file or another way."], other)
        case .oldSystem:
            return (["To run Linux on this iOS version, use StikDebug, TrollStore or a jailbreak."], other)
        case .liveContainer:
            return (["Tuxedo cannot use its helper inside LiveContainer.", "Inside LiveContainer, use StikDebug."], other)
        case .helperMissing:
            return (["This copy of Tuxedo has no helper.", "Install Tuxedo again and keep its app extensions."], close)
        case .simulator:
            return (["The simulator cannot allow Linux.", "Use a real \(device)."], close)
        }
    }

    static func otherMethodLine(_ method: ConnectMethod) -> String {
        switch method {
        case .builtIn: return ""
        case .stikDebug: return "Tuxedo uses StikDebug."
        case .trollStore: return "Tuxedo uses TrollStore."
        case .jailbreak: return "Tuxedo uses the jailbreak."
        }
    }

    // MARK: Kill and return

    /// What a new process knows of this machine: the pairing file and the saved check survive; everything else is measured again.
    /// A pairing or a connect that was running is gone, and so is the held region.
    static func afterKill(_ m: ReadinessMachine) -> ReadinessMachine {
        var f = ReadinessFacts()
        f.hasPairing = m.facts.hasPairing
        f.checked = m.facts.hasPairing && m.facts.checked
        f.distrusted = m.facts.hasPairing && m.facts.distrusted
        f.vpnInstalled = m.facts.vpnInstalled
        f.vpnConnected = m.facts.vpnConnected
        f.method = m.facts.method
        f.helperUnavailable = m.facts.helperUnavailable
        f.network = m.facts.network
        f.canGrantOwnJIT = m.facts.canGrantOwnJIT
        return ReadinessMachine(facts: f)
    }

    /// The step the page lands on after a kill in `step`, from the machine as it was.
    static func resumeStep(afterKillIn m: ReadinessMachine) -> SetupStep? {
        currentStep(afterKill(m))
    }

    // MARK: Other ways

    struct OtherWay: Equatable {
        enum Kind: Equatable { case pairOnDevice, pairingFile, stikDebug, trollStore, jailbreak }
        var kind: Kind
        var title: String
        var detail: String
        var done: Bool
        var enabled: Bool
    }

    struct OtherWaysFacts: Equatable {
        var device = "iPhone"
        var pairsOnDevice = true
        var pairedOnDevice = false
        var pairingFileImported = false
        var method = JITMethodKind.automatic
        var stikDebugInstalled = false
        var trollStoreInstalled = false
        var jailbroken = false
        var debuggedAtLaunch = false
        var helper = SetUpLinuxHelperState.available
    }

    /// The method the person chose, without the app's own type (this file has no UIKit).
    enum JITMethodKind: Equatable { case automatic, stikDebug, trollStore, jailbreak, builtIn }

    static let otherWaysIntro = "Tuxedo needs special permission to run Linux. Choose how to give it to your device."

    static func otherWays(_ f: OtherWaysFacts) -> [OtherWay] {
        let helperOK = f.helper == .available
        let pairHere: String
        if f.pairedOnDevice { pairHere = "Paired on this \(f.device)." }
        else if !f.pairsOnDevice { pairHere = "Requires iOS 27 or later." }
        else { pairHere = "No computer needed." }
        return [
            OtherWay(kind: .pairOnDevice, title: "Pair on this \(f.device)", detail: pairHere,
                     done: f.pairedOnDevice, enabled: helperOK && f.pairsOnDevice),
            OtherWay(kind: .pairingFile, title: "Use a Pairing File",
                     detail: f.pairingFileImported ? "Pairing file imported." : "Import a pairing file made on a computer.",
                     done: f.pairingFileImported, enabled: helperOK),
            OtherWay(kind: .stikDebug, title: "Use StikDebug",
                     detail: f.stikDebugInstalled ? "StikDebug is installed." : "StikDebug is a separate app that attaches to Tuxedo.",
                     done: f.method == .stikDebug, enabled: true),
            OtherWay(kind: .trollStore, title: "Use TrollStore",
                     detail: f.trollStoreInstalled ? "TrollStore is installed." : "For a Tuxedo installed with TrollStore.",
                     done: f.method == .trollStore, enabled: true),
            OtherWay(kind: .jailbreak, title: "Use a Jailbreak",
                     detail: f.debuggedAtLaunch ? "Linux support was already on when Tuxedo opened."
                        : f.jailbroken ? "A jailbreak was found. Turn on Allow JIT in Apps."
                        : "Turn on Allow JIT in Apps in Dopamine.",
                     done: f.method == .jailbreak || f.debuggedAtLaunch, enabled: true),
        ]
    }

    static func pairingFileSteps(device: String) -> [String] {
        ["On a computer, make the pairing file for this \(device).", "Save it to Files or AirDrop it to this \(device).",
         "Tap Choose Pairing File."]
    }
    static let pairingFileFooter = "The file stays in Tuxedo and goes only to its helper."

    static func stikDebugSteps(device: String) -> [String] {
        ["Install StikDebug.", "Import this \(device)'s pairing file into StikDebug.", "Install and connect LocalDevVPN.",
         "At each Start, Tuxedo opens StikDebug, which attaches and comes back."]
    }

    static let trollStoreSteps = [
        "Install Tuxedo through TrollStore.", "Turn on URL Scheme in TrollStore's Settings.",
        "At each Start, Tuxedo asks TrollStore to turn on Linux support."]
    static func trollStoreNote(device: String) -> String { "TrollStore was not found on this \(device). It works on iOS 14.0 to 17.0." }

    static let jailbreakSteps = ["Open Dopamine, then Settings.", "Turn on Allow JIT in Apps.", "Close Tuxedo and open it again."]
    static func jailbreakNote(jailbroken: Bool, debuggedAtLaunch: Bool, device: String) -> String? {
        if debuggedAtLaunch { return "Linux support was already on when Tuxedo opened." }
        return jailbroken ? nil : "No jailbreak was found on this \(device)."
    }

    // MARK: Per Start (design 3.1e): the texts and the order; the start cover belongs to a later stage

    /// The cover's sentence for a connect phase, or nil when the cover shows nothing for it.
    static func startSentence(_ phase: ConnectPhase, device: String = "iPhone") -> String? {
        switch phase {
        case .idle, .ready, .cancelled: return nil
        case .checking: return "Checking Linux support."
        case .connectingVPN(let stalled): return stalled ? "LocalDevVPN did not come back." : "Connecting LocalDevVPN."
        case .preparing: return "Preparing this \(device)."
        case .startingHelper, .waitingHelper, .claimingRegion: return "Turning on Linux support."
        case .waitingExternal(.stikDebug): return "Waiting for StikDebug."
        case .waitingExternal(.trollStore): return "Waiting for TrollStore."
        case .retrying(let next): return JITRetryPolicy.statusText(nextAttempt: next)
        case .failed: return nil
        }
    }

    /// The line under the sentence.
    static func startDetail(_ phase: ConnectPhase) -> String? {
        switch phase {
        case .startingHelper, .waitingHelper: return "This takes up to 90 seconds."
        default: return nil
        }
    }

    /// A failure at Start: the texts of the page, with "Try Again" and "Machines" (the cover's own buttons).
    static func startFailure(_ failure: ConnectFailure, device: String) -> FailureText {
        failureText(failure, step: .test, device: device)
    }

    static let startCancelledText = "Stopped."
}
