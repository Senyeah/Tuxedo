// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation
import CoreMedia
import VideoToolbox

/// What the decoder counted. The delays cover the time since the last `takeStats`.
struct DecodeStats {
    var decoded = 0, errors = 0, sessionsMade = 0, staleDropped = 0, waitingDropped = 0, layerFlushes = 0, notReady = 0
    /// Time in the decode call.
    var decode = DelayStats()
    /// From the frame's arrival on the connection's queue to the hand-off to the layer.
    var toHandoff = DelayStats()
}

/// An explicit VTDecompressionSession on its own serial queue. Each decoded picture goes to the layer at once.
/// The caller never waits for a decode. Frames that are dropped here are still handed back through `onHandled`.
final class VideoDecoder {
    let queue = DispatchQueue(label: "tuxedo.screen.decode", qos: .userInteractive)

    /// A frame is decoded and handed to the layer, or dropped. Runs on the decode queue. Set from any thread.
    var onHandled: ((UInt64) -> Void)? {
        get { locked { handledCallback } }
        set { locked { handledCallback = newValue } }
    }
    /// Decoding failed. The owner asks for a key frame. Runs on the decode queue.
    var onFailure: ((String) -> Void)? {
        get { locked { failureCallback } }
        set { locked { failureCallback = newValue } }
    }
    /// The stream is 4:2:2 and this iPad failed to decode it: the status of the failure. Once for each format. Runs on the decode queue.
    var onChromaFailure: ((Int32) -> Void)? {
        get { locked { chromaFailureCallback } }
        set { locked { chromaFailureCallback = newValue } }
    }
    private var chromaFailureCallback: ((Int32) -> Void)?
    private var handledCallback: ((UInt64) -> Void)?
    private var failureCallback: ((String) -> Void)?

    private let layer: AVSampleBufferDisplayLayer
    private let lock = NSLock()
    private var pending = 0
    private var epoch = 0
    private var stats = DecodeStats()

    // The decode queue only.
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var outFormat: CMVideoFormatDescription?
    private var awaitingKey = true
    private var is422 = false
    private var chromaReported = false
    private var factsText = "unknown"

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    /// Frames given to `submit` that the queue has not yet taken.
    var pendingCount: Int { locked { pending } }

    private func locked<R>(_ body: () -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func takeStats() -> DecodeStats {
        locked {
            let s = stats
            stats.decode = DelayStats()
            stats.toHandoff = DelayStats()
            return s
        }
    }

    /// A new format (or none). The queued frames of the old one are dropped, and the session is made again.
    func setFormat(_ f: CMVideoFormatDescription?, facts: HEVCStreamFacts? = nil) {
        locked { epoch += 1; pending = 0 }
        queue.async { [self] in
            invalidate()
            format = f
            awaitingKey = true
            is422 = facts?.is422 ?? false
            chromaReported = false
            factsText = facts.map { "profile=\($0.profile) chroma=\($0.chromaText) bitDepth=\($0.bitDepth)" } ?? "unknown"
        }
    }

    /// Drop every queued frame. The next decoded frame must be a key frame.
    func discardQueued() {
        locked { epoch += 1; pending = 0 }
        queue.async { [self] in awaitingKey = true }
    }

    /// The old session is invalid (the app came back from the background, say). The next key frame makes a new one.
    func invalidateSession() {
        queue.async { [self] in
            invalidate()
            awaitingKey = true
        }
    }

    /// `skipOlder`: a key frame while behind. The frames queued before it are stale.
    func submit(ptsNanos: UInt64, keyframe: Bool, data: Data, arrivedAt: TimeInterval, skipOlder: Bool) {
        let mine: Int = locked {
            if skipOlder { epoch += 1; pending = 0 }
            pending += 1
            return epoch
        }
        queue.async { [self] in decode(ptsNanos, keyframe, data, arrivedAt, mine) }
    }

    // MARK: on the decode queue

    private func handled(_ pts: UInt64) { onHandled?(pts) }

    private func fail(_ why: String) {
        locked { stats.errors += 1 }
        ScreenLog.log("decode", "FAILED \(why)")
        onFailure?(why)
    }

    /// A failure of a 4:2:2 stream goes to the owner's fallback, once. Any other failure is an ordinary one.
    private func failStream(_ why: String, status: OSStatus) {
        guard is422 else { fail(why); return }
        locked { stats.errors += 1 }
        ScreenLog.log("decode", "FAILED (4:2:2 stream) \(why)")
        guard !chromaReported else { return }
        chromaReported = true
        onChromaFailure?(status)
    }

    private func invalidate() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
    }

    private func makeSession() -> Bool {
        guard let format else { return false }
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true]
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else {
            failStream("session create status=\(status)", status: status)
            return false
        }
        // Real time: the decoder favours delay over throughput. 1x playback is not set, it lets the decoder run slower to save power.
        VTSessionSetProperty(made, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var raw: UnsafeRawPointer?
        VTSessionCopyProperty(made, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: kCFAllocatorDefault, valueOut: &raw)
        let hardware = raw.map { CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque($0).takeRetainedValue()) }
        session = made
        locked { stats.sessionsMade += 1 }
        ScreenLog.log("decode", "session made hardware=\(hardware.map(String.init) ?? "unknown") \(factsText) sessions=\(locked { stats.sessionsMade })")
        if is422, hardware == false { ScreenLog.log("decode", "4:2:2 is decoded in software on this iPad") }
        return true
    }

    private func decode(_ pts: UInt64, _ key: Bool, _ data: Data, _ arrivedAt: TimeInterval, _ mine: Int) {
        let current: Bool = locked {
            if mine == epoch { pending -= 1; return true }
            return false
        }
        guard current else {
            locked { stats.staleDropped += 1 }
            handled(pts)
            return
        }
        if awaitingKey {
            guard key else {
                locked { stats.waitingDropped += 1 }
                handled(pts)
                return
            }
            awaitingKey = false
        }
        guard format != nil, !data.isEmpty else { handled(pts); return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            ScreenLog.log("decode", "layer flush: status=\(layer.status.rawValue) requiresFlush=\(layer.requiresFlushToResumeDecoding) error=\(layer.error.map { "\($0)" } ?? "none")")
            if is422, layer.status == .failed {
                let code = Int32(truncatingIfNeeded: (layer.error as NSError?)?.code ?? -1)
                layer.flush()
                locked { stats.layerFlushes += 1 }
                awaitingKey = true
                failStream("layer failed: \(layer.error.map { "\($0)" } ?? "unknown")", status: code)
                handled(pts)
                return
            }
            layer.flush()
            locked { stats.layerFlushes += 1 }
        }
        if session == nil, !makeSession() {
            awaitingKey = true
            handled(pts)
            return
        }
        guard let session, let sample = Self.sampleBuffer(format: format!, ptsNanos: pts, data: data) else {
            awaitingKey = true
            fail("sample buffer for \(data.count) bytes")
            handled(pts)
            return
        }
        let began = LinkConnection.clock()
        let result = Result()
        var infoOut = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &infoOut) { st, _, image, _, _ in
            result.set(st, image)
        }
        // A synchronous decode has called the handler already. This waits only if it has not.
        if status == noErr, !result.done { VTDecompressionSessionWaitForAsynchronousFrames(session) }
        let took = LinkConnection.clock() - began
        let (outStatus, image) = result.get()
        guard status == noErr, outStatus == noErr, let image else {
            // -12903 is an invalid session (background and back). Any error: new session, wait for a key frame.
            invalidate()
            awaitingKey = true
            failStream("decode status=\(status) output=\(outStatus) image=\(image == nil ? "none" : "ok") key=\(key)",
                       status: status != noErr ? status : (outStatus != noErr ? outStatus : -1))
            handled(pts)
            return
        }
        guard let out = outputSample(image, ptsNanos: pts) else {
            awaitingKey = true
            fail("output sample buffer")
            handled(pts)
            return
        }
        let ready = layer.isReadyForMoreMediaData
        layer.enqueue(out)
        let end = LinkConnection.clock()
        locked {
            stats.decoded += 1
            if !ready { stats.notReady += 1 }
            stats.decode.add(took, at: end)
            stats.toHandoff.add(end - arrivedAt, at: end)
        }
        handled(pts)
    }

    /// The handler's answer, for the synchronous call.
    private final class Result {
        private let lock = NSLock()
        private var status: OSStatus = -1
        private var image: CVImageBuffer?
        private var finished = false
        var done: Bool { lock.lock(); defer { lock.unlock() }; return finished }
        func set(_ s: OSStatus, _ i: CVImageBuffer?) { lock.lock(); status = s; image = i; finished = true; lock.unlock() }
        func get() -> (OSStatus, CVImageBuffer?) { lock.lock(); defer { lock.unlock() }; return (status, image) }
    }

    private func outputSample(_ image: CVImageBuffer, ptsNanos: UInt64) -> CMSampleBuffer? {
        if outFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(outFormat!, imageBuffer: image) {
            var made: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &made) == noErr else { return nil }
            outFormat = made
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(clamping: ptsNanos), timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: outFormat!,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample,
              let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 else { return nil }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }

    /// The compressed access unit as a sample buffer, for the decoder.
    private static func sampleBuffer(format: CMVideoFormatDescription, ptsNanos: UInt64, data: Data) -> CMSampleBuffer? {
        let n = data.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: n,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block else { return nil }
        let copied = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(clamping: ptsNanos), timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var size = n
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
