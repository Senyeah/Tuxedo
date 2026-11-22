// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation
import os

/// The guest's sound: signed 16-bit PCM from the phone, through a jitter buffer (AudioJitterCore) into one
/// AVAudioSourceNode. The render callback pulls from the ring: no allocation, no logging, and a try-lock that gives silence.
@MainActor
final class AudioOutput {
    /// What the audio thread and the link thread share. Not main-actor: the render block runs elsewhere.
    private final class Shared: @unchecked Sendable {
        static let sliceFrames = 4096
        let core: UnsafeMutablePointer<AudioJitterCore>
        let lock: UnsafeMutablePointer<os_unfair_lock>
        let scratch: AudioSamples
        let channels: Int

        init(rate: Int, channels: Int) {
            self.channels = channels
            core = .allocate(capacity: 1)
            core.initialize(to: AudioJitterCore(rate: rate, channels: channels))
            lock = .allocate(capacity: 1)
            lock.initialize(to: os_unfair_lock())
            scratch = AudioSamples(count: Self.sliceFrames * channels)
        }

        deinit {
            core.deinitialize(count: 1)
            core.deallocate()
            lock.deallocate()
        }

        func push(_ data: Data, now: TimeInterval) {
            os_unfair_lock_lock(lock)
            data.withUnsafeBytes { core.pointee.pushS16($0, now: now) }
            os_unfair_lock_unlock(lock)
        }

        struct Stats {
            var targetMs = 0.0, fillMs = 0.0, droppedMs = 0.0
            var underruns = 0, overruns = 0
        }

        func stats() -> Stats {
            os_unfair_lock_lock(lock)
            defer { os_unfair_lock_unlock(lock) }
            let c = core.pointee
            return Stats(targetMs: c.targetMs, fillMs: c.fillMs, droppedMs: c.droppedMs, underruns: c.underruns, overruns: c.overruns)
        }

        /// The audio thread. Planar floats out. A held lock gives silence for this call.
        func render(frames: Int, _ list: UnsafeMutablePointer<AudioBufferList>) {
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            let got = os_unfair_lock_trylock(lock)
            var done = 0
            while done < frames {
                let n = min(frames - done, Self.sliceFrames)
                if got { core.pointee.render(scratch.p, frames: n) } else { scratch.p.update(repeating: 0, count: n * channels) }
                for c in 0..<min(channels, buffers.count) {
                    guard let dst = buffers[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    for f in 0..<n { dst[done + f] = scratch.p[f * channels + c] }
                }
                done += n
            }
            if got { os_unfair_lock_unlock(lock) }
        }
    }

    private var engine: AVAudioEngine?
    private var node: AVAudioSourceNode?
    private var shared: Shared?
    private var configObserver: NSObjectProtocol?
    private(set) var chunks = 0
    /// The owner's volume, 0 when muted. Kept across sessions of the engine.
    private(set) var gain: Float = 1

    /// The stats line's fields.
    var statsText: String {
        guard let s = shared?.stats() else { return "audio off" }
        return String(format: "audio target=%dms fill=%dms underruns=%d overruns=%d dropped=%dms", Int(s.targetMs.rounded()), Int(s.fillMs.rounded()), s.underruns, s.overruns, Int(s.droppedMs.rounded()))
    }

    /// The mixer's output volume: sound off is 0. Applies to the running engine and to the next one.
    func setGain(_ value: Float) {
        gain = SoundSettings.clampVolume(value)
        engine?.mainMixerNode.outputVolume = gain
    }

    /// False when the engine cannot start. The picture goes on without sound.
    @discardableResult
    func start(rate: Int, channels: Int) -> Bool {
        stop()
        guard rate >= 8000, rate <= 192_000, (1...8).contains(channels),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)) else { return false }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            NSLog("screen audio: session %@", "\(error)")
            return false
        }
        let shared = Shared(rate: rate, channels: channels)
        let engine = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { _, _, frames, list -> OSStatus in
            shared.render(frames: Int(frames), list)
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format) // the mixer resamples to the output rate
        engine.mainMixerNode.outputVolume = gain
        do { try engine.start() } catch {
            NSLog("screen audio: engine %@", "\(error)")
            return false
        }
        ScreenLog.log("audio", "started rate=\(rate) channels=\(channels) jitter buffer start=\(Int(AudioJitterTarget.startMs))ms")
        self.engine = engine
        self.node = node
        self.shared = shared
        chunks = 0
        // A route change stops the engine. Start it again.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }
        }
        return true
    }

    /// `arrived` is when the chunk came off the link, on the link's clock.
    func push(_ data: Data, arrived: TimeInterval) {
        guard let shared else { return }
        chunks += 1
        shared.push(data, now: arrived)
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.stop()
        if let node { engine?.detach(node) }
        node = nil
        engine = nil
        shared = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func restart() {
        guard let engine, !engine.isRunning else { return }
        do { try engine.start() } catch { NSLog("screen audio: restart %@", "\(error)") }
    }
}

/// The system's audio route in the log. iPadOS moves the sound to a display's speakers by itself; nothing here changes it.
enum AudioRouteLog {
    private static var observer: NSObjectProtocol?

    @MainActor
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { n in
            let raw = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            ScreenLog.log("audio", "route changed (\(raw.map(reasonText) ?? "unknown")): \(routeText())")
        }
        ScreenLog.log("audio", "route at start: \(routeText())")
    }

    /// The route now, and again after a pause (the system moves it a moment after a display is plugged in).
    @MainActor
    static func logNow(_ why: String, thenAfter seconds: Double) {
        ScreenLog.log("audio", "route (\(why)): \(routeText())")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { ScreenLog.log("audio", "route \(Int(seconds)) s after \(why): \(routeText())") }
    }

    static func routeText() -> String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.isEmpty ? "no output" : outputs.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: ", ")
    }

    private static func reasonText(_ r: AVAudioSession.RouteChangeReason) -> String {
        switch r {
        case .newDeviceAvailable: return "new device"
        case .oldDeviceUnavailable: return "old device gone"
        case .categoryChange: return "category change"
        case .override: return "override"
        case .wakeFromSleep: return "wake from sleep"
        case .noSuitableRouteForCategory: return "no suitable route"
        case .routeConfigurationChange: return "route configuration change"
        default: return "unknown"
        }
    }
}
