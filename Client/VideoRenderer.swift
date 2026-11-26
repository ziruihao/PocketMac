import AVFoundation
import CoreMedia
import Foundation
import PocketMacProtocol
import UIKit

/// Hardware-decodes and displays HEVC access units. `AVSampleBufferDisplayLayer`
/// runs the VideoToolbox decoder internally; frames are shown immediately
/// rather than scheduled against a timebase, which keeps latency minimal.
final class VideoRenderer {
    let displayLayer = AVSampleBufferDisplayLayer()

    private var formatDescription: CMVideoFormatDescription?
    private var parameterSets: [Data] = []

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    /// Main thread only. Returns false when the frame could not be shown and
    /// the stream needs a keyframe to recover.
    @discardableResult
    func render(_ frame: EncodedFrame) -> Bool {
        if displayLayer.status == .failed {
            NSLog("PocketMac: display layer failed: \(String(describing: displayLayer.error))")
            displayLayer.flush()
            formatDescription = nil
            parameterSets = []
            return false
        }

        guard let nalUnits = try? HEVC.split(lengthPrefixed: frame.data) else { return false }
        let (sets, slices) = HEVC.partition(nalUnits)

        if !sets.isEmpty, sets != parameterSets {
            guard HEVC.isCompleteParameterSetGroup(sets), let format = Self.makeFormatDescription(sets) else {
                return false
            }
            formatDescription = format
            parameterSets = sets
        }

        guard let formatDescription, !slices.isEmpty,
              let sampleBuffer = Self.makeSampleBuffer(HEVC.lengthPrefixed(slices), format: formatDescription) else {
            return false
        }
        displayLayer.enqueue(sampleBuffer)
        return true
    }

    func reset() {
        displayLayer.flushAndRemoveImage()
        formatDescription = nil
        parameterSets = []
    }

    private static func makeFormatDescription(_ sets: [Data]) -> CMVideoFormatDescription? {
        let buffers: [UnsafeMutablePointer<UInt8>] = sets.map { data in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
            data.copyBytes(to: pointer, count: data.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }

        let pointers: [UnsafePointer<UInt8>] = buffers.map { UnsafePointer($0) }
        let sizes: [Int] = sets.map(\.count)
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: sets.count,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &format
        )
        guard status == noErr else {
            NSLog("PocketMac: CMVideoFormatDescriptionCreateFromHEVCParameterSets failed: \(status)")
            return nil
        }
        return format
    }

    private static func makeSampleBuffer(_ payload: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let blockBuffer else { return nil }

        status = payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: payload.count
            )
        }
        guard status == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = payload.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }
}
