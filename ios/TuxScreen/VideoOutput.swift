// SPDX-License-Identifier: GPL-2.0-or-later
import AVFoundation
import CoreMedia
import QuartzCore
import UIKit

/// The HEVC picture: the phone's access units go straight into an AVSampleBufferDisplayLayer. Main thread only.
@MainActor
final class VideoOutput {
    let layer = AVSampleBufferDisplayLayer()
    /// Ask the phone for a key frame.
    var onNeedKeyframe: (() -> Void)?

    private var format: CMVideoFormatDescription?
    private var gate = KeyframeGate()

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    /// False when the parameter sets do not make a format.
    @discardableResult
    func setFormat(parameterSets sets: [Data]) -> Bool {
        layer.flush()
        gate.reset()
        format = nil
        guard sets.count >= 3 else { return false }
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
        guard status == noErr, let made else { return false }
        format = made
        return true
    }

    func enqueue(ptsNanos: UInt64, keyframe: Bool, data: Data) {
        guard let format, !data.isEmpty else { return }
        // A failed layer or one that lost its decoder needs a flush and a key frame.
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            gate.reset()
        }
        switch gate.frame(keyframe: keyframe, now: CACurrentMediaTime()) {
        case let .drop(request):
            if request { onNeedKeyframe?() }
            return
        case .enqueue:
            break
        }
        guard let sample = Self.sampleBuffer(format: format, ptsNanos: ptsNanos, keyframe: keyframe, data: data) else {
            gate.reset()
            onNeedKeyframe?()
            return
        }
        layer.enqueue(sample)
    }

    /// Back to black, with no format.
    func clear() {
        layer.flushAndRemoveImage()
        format = nil
        gate.reset()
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
