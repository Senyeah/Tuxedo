// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation
import CoreMedia
import QuartzCore
import UIKit

/// What the picture path counted. The delays cover the time since the last `takeStats`.
struct VideoStats {
    var received = 0, keyFrames = 0, enqueued = 0, gateDropped = 0, notReady = 0, flushes = 0, layerFailures = 0, sampleFailures = 0
    var bytes: UInt64 = 0
    /// Arrival minus the previous arrival, on the connection's queue.
    var gap = DelayStats()
    /// The pts step between those two frames.
    var ptsGap = DelayStats()
    /// How far the arrival step is from the pts step, in absolute value: network and queue jitter.
    var jitter = DelayStats()
    /// From arrival on the connection's queue to the layer's enqueue: the hop to the main thread and the sample buffer.
    /// With the decoder: to the hand-off of the decoded picture to the layer.
    var toEnqueue = DelayStats()
    /// The decoder's own counts and its decode time. Empty in the direct path.
    var decoder = DecodeStats()
    /// Delta frames dropped because the decoder was behind, and key frames that skipped the queue.
    var backlogOverflows = 0, backlogSkips = 0
}

/// The HEVC picture. By default each access unit goes through an explicit decoder (VideoDecoder) and the decoded
/// picture to an AVSampleBufferDisplayLayer. With UserDefaults `screen.directDecode` (launch argument
/// `-screen.directDecode YES`) the access units go straight into the layer, as in round 1. Main thread only.
@MainActor
final class VideoOutput {
    let layer = AVSampleBufferDisplayLayer()
    /// Ask the phone for a key frame. The text says why, for the log.
    var onNeedKeyframe: ((String) -> Void)?
    /// A frame is handled: decoded and handed to the layer, or dropped. Any thread. The owner answers the phone with it.
    var onHandled: ((UInt64) -> Void)? {
        didSet { decoder.onHandled = onHandled }
    }

    let usesDecoder = !UserDefaults.standard.bool(forKey: "screen.directDecode")
    /// The stream is 4:2:2 and this iPad cannot decode it. Main thread. The owner's setting goes back to standard colour.
    var onChromaFailure: ((Int32) -> Void)?
    /// What the current format says about the stream, or nil.
    private(set) var facts: HEVCStreamFacts?
    private let decoder: VideoDecoder

    private var format: CMVideoFormatDescription?
    private var gate = KeyframeGate()
    private(set) var stats = VideoStats()
    private var lastArrival: TimeInterval?
    private var lastPts: UInt64?

    init() {
        decoder = VideoDecoder(layer: layer)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        decoder.onFailure = { [weak self] why in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.decoderFailed(why) } }
        }
        decoder.onChromaFailure = { [weak self] status in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onChromaFailure?(status) } }
        }
        ScreenLog.log("video", "path=\(usesDecoder ? "VTDecompressionSession" : "direct (screen.directDecode)")")
    }

    private func decoderFailed(_ why: String) {
        gate.reset()
        onNeedKeyframe?("the decoder failed: \(why)")
    }

    /// The layer went to another view (and so maybe to another screen). A layer that lost its decoder needs a flush and a key frame.
    func layerMoved() {
        ScreenLog.log("video", "layer moved: status=\(layer.status.rawValue) requiresFlush=\(layer.requiresFlushToResumeDecoding)")
        guard layer.status == .failed || layer.requiresFlushToResumeDecoding else { return }
        layer.flush()
        gate.reset()
        onNeedKeyframe?("the layer moved to another screen and needed a flush")
    }

    /// The app came back, or the owner changed something that kills sessions.
    func invalidateDecoder() { decoder.invalidateSession() }

    /// False when the parameter sets do not make a format.
    @discardableResult
    func setFormat(parameterSets sets: [Data]) -> Bool {
        layer.flush()
        gate.reset()
        format = nil
        lastArrival = nil
        lastPts = nil
        decoder.setFormat(nil)
        facts = nil
        guard sets.count >= 3 else {
            ScreenLog.log("video", "format FAILED: \(sets.count) parameter sets, 3 needed")
            return false
        }
        let buffers = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(d.count, 1))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = sets.map { $0.count }
        var made: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers,
            parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &made)
        guard status == noErr, let made else {
            ScreenLog.log("video", "format FAILED status=\(status) sizes=\(sizes)")
            return false
        }
        format = made
        facts = HEVCStreamFacts.find(in: sets)
        if usesDecoder { decoder.setFormat(made, facts: facts) }
        let factText = facts.map { "profile=\($0.profile) chroma=\($0.chromaText) bitDepth=\($0.bitDepth)" } ?? "unreadable SPS"
        ScreenLog.log("video", "format ok parameterSets=\(sets.count) \(factText) controlTimebase=\(layer.controlTimebase == nil ? "none" : "set")")
        return true
    }

    /// The counters. The delay statistics start again.
    func takeStats() -> VideoStats {
        stats.decoder = decoder.takeStats()
        defer {
            stats.gap = DelayStats()
            stats.ptsGap = DelayStats()
            stats.jitter = DelayStats()
            stats.toEnqueue = DelayStats()
            stats.decoder = DecodeStats()
        }
        return stats
    }

    /// `arrivedAt` is `LinkConnection.clock()` when the frame came in on the connection's queue.
    func enqueue(ptsNanos: UInt64, keyframe: Bool, data: Data, arrivedAt: TimeInterval) {
        stats.received += 1
        stats.bytes += UInt64(data.count)
        if keyframe { stats.keyFrames += 1 }
        if let last = lastArrival, let lp = lastPts, ptsNanos > lp {
            let gap = arrivedAt - last, ptsGap = Double(ptsNanos - lp) / 1e9
            stats.gap.add(gap)
            stats.ptsGap.add(ptsGap)
            stats.jitter.add(abs(gap - ptsGap))
        }
        lastArrival = arrivedAt
        lastPts = ptsNanos
        guard let format, !data.isEmpty else { onHandled?(ptsNanos); return }
        if usesDecoder {
            submitToDecoder(ptsNanos: ptsNanos, keyframe: keyframe, data: data, arrivedAt: arrivedAt)
            return
        }
        defer { onHandled?(ptsNanos) }
        // A failed layer or one that lost its decoder needs a flush and a key frame.
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            stats.layerFailures += 1
            ScreenLog.log("video", "layer flush: status=\(layer.status.rawValue) requiresFlush=\(layer.requiresFlushToResumeDecoding) error=\(layer.error.map { "\($0)" } ?? "none")")
            layer.flush()
            stats.flushes += 1
            gate.reset()
        }
        switch gate.frame(keyframe: keyframe, now: CACurrentMediaTime()) {
        case let .drop(request):
            stats.gateDropped += 1
            if request { onNeedKeyframe?("a delta frame came and the decoder has no reference") }
            return
        case .enqueue:
            break
        }
        guard let sample = Self.sampleBuffer(format: format, ptsNanos: ptsNanos, keyframe: keyframe, data: data) else {
            stats.sampleFailures += 1
            ScreenLog.log("video", "sample buffer FAILED for a frame of \(data.count) bytes")
            gate.reset()
            onNeedKeyframe?("the sample buffer could not be made")
            return
        }
        if !layer.isReadyForMoreMediaData { stats.notReady += 1 }
        layer.enqueue(sample)
        stats.enqueued += 1
        stats.toEnqueue.add(LinkConnection.clock() - arrivedAt)
    }

    /// Gate first (a format, an error), then the backlog. The decode itself runs on the decoder's queue.
    private func submitToDecoder(ptsNanos: UInt64, keyframe: Bool, data: Data, arrivedAt: TimeInterval) {
        switch gate.frame(keyframe: keyframe, now: CACurrentMediaTime()) {
        case let .drop(request):
            stats.gateDropped += 1
            if request { onNeedKeyframe?("a delta frame came and the decoder has no reference") }
            onHandled?(ptsNanos)
            return
        case .enqueue:
            break
        }
        switch DecodeBacklog.decide(keyframe: keyframe, pending: decoder.pendingCount) {
        case .accept:
            decoder.submit(ptsNanos: ptsNanos, keyframe: keyframe, data: data, arrivedAt: arrivedAt, skipOlder: false)
        case .acceptSkippingOlder:
            stats.backlogSkips += 1
            decoder.submit(ptsNanos: ptsNanos, keyframe: keyframe, data: data, arrivedAt: arrivedAt, skipOlder: true)
        case .overflow:
            // A delta frame cannot be skipped alone. Drop the queue, wait for a key frame.
            stats.backlogOverflows += 1
            let queued = decoder.pendingCount
            decoder.discardQueued()
            gate.reset()
            _ = gate.frame(keyframe: false, now: CACurrentMediaTime())
            onNeedKeyframe?("the decoder is behind (\(queued) queued)")
            onHandled?(ptsNanos)
        }
    }

    /// Back to black, with no format.
    func clear() {
        layer.flushAndRemoveImage()
        decoder.setFormat(nil)
        format = nil
        facts = nil
        gate.reset()
        lastArrival = nil
        lastPts = nil
    }

    private static func sampleBuffer(format: CMVideoFormatDescription, ptsNanos: UInt64, keyframe: Bool, data: Data) -> CMSampleBuffer? {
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
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(clamping: ptsNanos), timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var size = n
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample,
              let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 else { return nil }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                             Unmanaged.passUnretained(keyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque())
        return sample
    }
}
