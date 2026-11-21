// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation

/// The guest's sound: signed 16-bit PCM from the phone, played with AVAudioEngine.
/// About 60 ms waits in the player. AudioBacklog drops the oldest sound past about 200 ms. Main thread only.
@MainActor
final class AudioOutput {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var backlog = AudioBacklog(rate: 48000, channels: 2)
    private var channels = 2
    private var configObserver: NSObjectProtocol?
    private(set) var chunks = 0
    private(set) var drops = 0

    /// Sound held in the player and the waiting queue, in ms.
    var queuedMillis: Int {
        (backlog.scheduledFrames + backlog.waitingFrames) * 1000 / backlog.rate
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
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch {
            NSLog("screen audio: engine %@", "\(error)")
            return false
        }
        player.play()
        ScreenLog.log("audio", "started rate=\(rate) channels=\(channels)")
        self.engine = engine
        self.player = player
        self.format = format
        self.channels = channels
        backlog = AudioBacklog(rate: rate, channels: channels)
        // A route change stops the engine. Start it again.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restart() }
        }
        return true
    }

    func push(_ data: Data) {
        guard player != nil else { return }
        chunks += 1
        drops += backlog.push(data)
        fill()
    }

    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        format = nil
        backlog.reset()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func restart() {
        guard let engine, let player, !engine.isRunning else { return }
        do {
            try engine.start()
            player.play()
        } catch {
            NSLog("screen audio: restart %@", "\(error)")
        }
    }

    private func fill() {
        guard let player, let format else { return }
        while let chunk = backlog.next() {
            guard let buffer = Self.buffer(chunk, format: format, channels: channels) else {
                backlog.played(chunk.frames)
                continue
            }
            let frames = chunk.frames
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.backlog.played(frames)
                        self?.fill()
                    }
                }
            }
        }
    }

    /// Interleaved s16le to the engine's planar floats.
    private static func buffer(_ chunk: AudioBacklog.Chunk, format: AVAudioFormat, channels: Int) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.frames)),
              let out = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(chunk.frames)
        chunk.data.withUnsafeBytes { raw in
            for f in 0..<chunk.frames {
                for c in 0..<channels {
                    let i = (f * channels + c) * 2
                    let v = Int16(bitPattern: UInt16(raw[i]) | UInt16(raw[i + 1]) << 8)
                    out[c][f] = Float(v) / 32768
                }
            }
        }
        return buffer
    }
}
