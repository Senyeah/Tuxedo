// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What ScreenLink does on each event, from the state alone. No network, no engine, no clock of its own.
/// Each event returns commands, which the caller runs in order and at once.
struct ScreenLinkPolicy {
    /// At least this long between an unplug and the next plug: the guest mishandles a fast replug.
    static let replugGap: TimeInterval = 0.5
    /// A phone that stays inactive this long closes the link.
    static let inactiveLimit: TimeInterval = 30
    /// The encoder's bitrate for a link until the iPad asks for another. The iPad's value is clamped to the range.
    static let defaultBitrate: UInt32 = 12_000_000
    static let bitrateRange: ClosedRange<UInt32> = 1_000_000...60_000_000

    enum Input: Equatable {
        case touch(slot: UInt8, phase: UInt8, x: UInt16, y: UInt16)
        case touchFrame
        case touchCancel
        case mouse(dx: Int16, dy: Int16, buttons: UInt8, wheel: Int16, pan: Int16)
        case key(usage: UInt8, down: Bool)

        /// The input a link message carries, if it is one.
        init?(_ m: LinkMessage) {
            switch m {
            case let .touch(slot, phase, x, y): self = .touch(slot: slot, phase: phase, x: x, y: y)
            case .touchFrame: self = .touchFrame
            case .touchCancel: self = .touchCancel
            case let .mouse(dx, dy, buttons, wheel, pan): self = .mouse(dx: dx, dy: dy, buttons: buttons, wheel: wheel, pan: pan)
            case let .key(usage, down): self = .key(usage: usage, down: down)
            default: return nil
            }
        }
    }

    enum Command: Equatable {
        case listen(Bool)
        /// scale: the guest's UI scale the iPad asked for. 0: the phone's own rule.
        case addTarget(width: UInt32, height: UInt32, scale: Float)
        case updateTarget(width: UInt32, height: UInt32, scale: Float)
        case removeTarget
        case plug(Bool)
        /// Make the encoder and set both sinks.
        case startMedia
        /// Clear both sinks, then destroy the encoder.
        case stopMedia
        /// Frames and sound pass, or are dropped.
        case sending(Bool)
        case keyframe
        /// Set the running encoder's bitrate, in bit/s.
        case setBitrate(UInt32)
        /// Set the running encoder's colour mode: 0 is 4:2:0, 1 is 4:2:2.
        case setChroma(UInt8)
        case send(LinkMessage)
        /// flush: let a message just sent leave first.
        case closeConnection(flush: Bool)
        case input(Input)
    }

    enum Phase: Equatable { case idle, waitingHello, active }

    private(set) var phase = Phase.idle
    private(set) var machineRunning = false
    private(set) var hasPeers = false
    private(set) var takenBack = false
    private(set) var guestHidden = false
    private(set) var appActive = true
    /// The router shows the remote target: no wired monitor has taken the picture.
    private(set) var routed = false
    private(set) var plugged = false
    private(set) var plugPending = false
    private(set) var mediaOn = false
    private(set) var listening = false
    private(set) var pixels: (width: UInt32, height: UInt32)?
    /// The guest's UI scale from the last hello. 0 until a valid one came.
    private(set) var scale: Float = 0
    private(set) var heldKeys = Set<UInt8>()
    private(set) var buttons: UInt8 = 0
    /// The bitrate for this link: what the iPad asked for, else the default. `startMedia` uses it.
    private(set) var bitrate = ScreenLinkPolicy.defaultBitrate
    /// The colour mode for this link: what the iPad asked for, else 0 (4:2:0).
    private(set) var chroma: UInt8 = 0
    private(set) var contacts = Set<UInt8>()
    private var targetAdded = false
    private var sentState: LinkState?
    private var lastUnplug: TimeInterval?
    private var inactiveSince: TimeInterval?

    /// An iPad has the picture: the phone shows the pad and the tool to take it back.
    var hasPicture: Bool { phase == .active && routed }

    /// The next time `tick` has work, if any.
    var nextWake: TimeInterval? {
        var wake: TimeInterval?
        if plugPending, let l = lastUnplug { wake = l + Self.replugGap }
        if phase != .idle, let s = inactiveSince {
            let t = s + Self.inactiveLimit
            wake = min(wake ?? t, t)
        }
        return wake
    }

    /// No listener while a link is up: the radio rests (Apple advises it for Wi-Fi Aware).
    private var wantsListen: Bool { machineRunning && hasPeers && !takenBack && phase == .idle }
    private var inputAllowed: Bool { phase == .active && machineRunning && !guestHidden }

    /// Input from the iPad reaches the engine. It does not depend on the phone's own input mode (touch or trackpad).
    var acceptsInput: Bool { inputAllowed }

    /// Why input is dropped now, for the log. Nil when it is accepted.
    var inputGateReason: String? {
        if inputAllowed { return nil }
        if phase != .active { return "link not active (\(phase))" }
        if !machineRunning { return "machine not running" }
        return "guest hidden"
    }

    /// Why a new connection is refused now, for the log. Nil when it would be taken.
    var refusalReason: String? {
        if phase != .idle { return "a link is already \(phase)" }
        if !machineRunning { return "machine not running" }
        if !hasPeers { return "no paired iPad" }
        if takenBack { return "picture taken back" }
        return nil
    }

    // MARK: session events

    mutating func machine(running: Bool, now: TimeInterval) -> [Command] {
        guard machineRunning != running else { return [] }
        machineRunning = running
        var c = running ? [] : disconnect(machineStopped: true, now: now)
        c += listenChange()
        return c
    }

    mutating func peers(count: Int) -> [Command] {
        hasPeers = count > 0
        return listenChange()
    }

    /// The owner took the picture back (true) or sent it to the iPad again (false).
    mutating func takeBack(_ on: Bool, now: TimeInterval) -> [Command] {
        guard takenBack != on else { return [] }
        takenBack = on
        var c = on ? disconnect(machineStopped: false, now: now) : []
        c += listenChange()
        return c
    }

    mutating func guestHidden(_ hidden: Bool, now: TimeInterval) -> [Command] {
        guard guestHidden != hidden else { return [] }
        guestHidden = hidden
        return sync()
    }

    mutating func appActive(_ active: Bool, now: TimeInterval) -> [Command] {
        guard appActive != active else { return [] }
        appActive = active
        inactiveSince = active ? nil : now
        return sync()
    }

    /// The router selected the remote target (true) or another screen (false).
    mutating func routed(_ on: Bool, now: TimeInterval) -> [Command] {
        guard routed != on else { return [] }
        guard phase == .active else { return [] }
        routed = on
        return sync()
    }

    mutating func tick(now: TimeInterval) -> [Command] {
        var c: [Command] = []
        if plugPending, phase == .active, let l = lastUnplug, now - l >= Self.replugGap {
            plugPending = false
            plugged = true
            c.append(.plug(true))
        }
        if phase != .idle, let s = inactiveSince, now - s >= Self.inactiveLimit {
            c += disconnect(machineStopped: false, now: now)
        }
        return c
    }

    // MARK: connection events

    /// A connection came in. True: take it, and call `listenCommands` next. False: close it at once.
    mutating func incoming() -> Bool {
        guard phase == .idle, machineRunning, hasPeers, !takenBack else { return false }
        phase = .waitingHello
        return true
    }

    /// Brings the listeners in line with the state. After `incoming` it stops them.
    mutating func listenCommands() -> [Command] { listenChange() }

    /// The iPad asks for a video bitrate, in bit/s. Out of range values are clamped.
    mutating func videoBitrate(_ bps: UInt32) -> [Command] {
        guard phase != .idle else { return [] }
        let v = min(max(bps, Self.bitrateRange.lowerBound), Self.bitrateRange.upperBound)
        guard v != bitrate else { return [] }
        bitrate = v
        return [.setBitrate(v)]
    }

    /// The iPad asks for a colour mode: 0 is 4:2:0, anything else is 4:2:2.
    mutating func videoChroma(_ mode: UInt8) -> [Command] {
        guard phase != .idle else { return [] }
        let v: UInt8 = mode == 0 ? 0 : 1
        guard v != chroma else { return [] }
        chroma = v
        return [.setChroma(v)]
    }

    /// A scale outside 1...4, or not a number, counts as none: the phone's own rule holds.
    static func validScale(_ v: Float) -> Float { v.isFinite && v >= 1 && v <= 4 ? v : 0 }

    /// The first hello starts the link. A later one changes the size or the scale of the running link.
    mutating func hello(version: UInt16, width: UInt32, height: UInt32, scale: Float = 0, hevc: Bool, now: TimeInterval) -> [Command] {
        switch phase {
        case .idle:
            return []
        case _ where version != LinkMessage.protocolVersion || !hevc || width == 0 || height == 0:
            return disconnect(machineStopped: false, now: now)
        case .waitingHello:
            phase = .active
            pixels = (width, height)
            self.scale = Self.validScale(scale)
            routed = true // the caller reports the router's real answer next
            if !appActive { inactiveSince = now }
            targetAdded = true
            var c: [Command] = [.addTarget(width: width, height: height, scale: self.scale)]
            if let l = lastUnplug, now - l < Self.replugGap {
                plugPending = true
            } else {
                plugged = true
                c.append(.plug(true))
            }
            return c + sync()
        case .active:
            let next = Self.validScale(scale)
            guard pixels?.width != width || pixels?.height != height || self.scale != next else { return [] }
            pixels = (width, height)
            self.scale = next
            return [.updateTarget(width: width, height: height, scale: next)]
        }
    }

    /// The connection ended: closed, failed, or no ping.
    mutating func closed(now: TimeInterval) -> [Command] {
        disconnect(machineStopped: false, now: now)
    }

    // MARK: input from the iPad

    /// Tracks what is held, for the release at the end of a link. Returns false when input is not allowed.
    /// The engine call for this input was made already, on the connection's queue.
    @discardableResult
    mutating func track(_ i: Input) -> Bool {
        guard inputAllowed else { return false }
        switch i {
        case let .key(usage, down):
            if down { heldKeys.insert(usage) } else { heldKeys.remove(usage) }
        case let .mouse(_, _, b, _, _):
            buttons = b
        case let .touch(slot, phase, _, _):
            if phase == 2 { contacts.remove(slot) } else { contacts.insert(slot) }
        case .touchCancel:
            contacts.removeAll()
        case .touchFrame:
            break
        }
        return true
    }

    mutating func input(_ i: Input) -> [Command] {
        track(i) ? [.input(i)] : []
    }

    // MARK: pieces

    private mutating func listenChange() -> [Command] {
        guard listening != wantsListen else { return [] }
        listening = wantsListen
        return [.listen(listening)]
    }

    private var desiredState: LinkState {
        if !machineRunning { return .stopped }
        if guestHidden { return .hidden }
        if !appActive || !routed { return .paused }
        return .running
    }

    /// Brings media, gate and the iPad's state in line with the flags. Only while a link is active.
    private mutating func sync() -> [Command] {
        guard phase == .active else { return [] }
        var c: [Command] = []
        if routed, !mediaOn {
            mediaOn = true
            c.append(.startMedia)
        } else if !routed, mediaOn {
            mediaOn = false
            c.append(.stopMedia)
        }
        let want = desiredState
        guard want != sentState else { return c }
        sentState = want
        switch want {
        case .running:
            c += [.sending(true), .send(.state(.running)), .keyframe]
        case .hidden:
            c += [.sending(false), .send(.state(.hidden))] + releaseInput()
        case .paused:
            c += [.sending(false), .send(.state(.paused))]
            if !routed { c += releaseInput() }
        case .stopped:
            c += [.sending(false), .send(.state(.stopped))]
        }
        return c
    }

    /// Keys up, buttons off, contacts cancelled: nothing the iPad pressed stays down in the guest.
    private mutating func releaseInput() -> [Command] {
        var c: [Command] = heldKeys.sorted().map { .input(.key(usage: $0, down: false)) }
        if buttons != 0 { c.append(.input(.mouse(dx: 0, dy: 0, buttons: 0, wheel: 0, pan: 0))) }
        if !contacts.isEmpty { c.append(.input(.touchCancel)) }
        heldKeys.removeAll()
        buttons = 0
        contacts.removeAll()
        return c
    }

    /// Ends a link, in this order: input released, USB unplugged, sinks cleared, encoder destroyed, target removed.
    private mutating func disconnect(machineStopped: Bool, now: TimeInterval) -> [Command] {
        guard phase != .idle else { return [] }
        var c: [Command] = []
        let told = phase == .active
        if machineStopped, told { c.append(.send(.state(.stopped))) }
        c += releaseInput()
        if plugged {
            c.append(.plug(false))
            lastUnplug = now
        }
        if mediaOn { c.append(.stopMedia) }
        if targetAdded { c.append(.removeTarget) }
        c.append(.closeConnection(flush: machineStopped && told))
        phase = .idle
        routed = false
        plugged = false
        plugPending = false
        mediaOn = false
        targetAdded = false
        pixels = nil
        scale = 0
        sentState = nil
        inactiveSince = nil
        bitrate = Self.defaultBitrate
        chroma = 0
        return c + listenChange()
    }
}
