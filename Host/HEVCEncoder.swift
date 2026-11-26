import CoreMedia
import CoreVideo
import Foundation
import PocketMacProtocol
import VideoToolbox

/// Real-time HEVC encoder. Emits length-prefixed access units with the
/// parameter sets prepended to every keyframe so the client can (re)build its
/// format description from any keyframe.
final class HEVCEncoder {
    struct Output {
        let data: Data
        let isKeyframe: Bool
        let timestampMicros: UInt64
    }

    var onOutput: ((Output) -> Void)?

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0
    private var bitrate: Int
    private let frameRate: Int
    private var forceKeyframe = true
    private var lastPixelBuffer: CVPixelBuffer?

    init(bitrate: Int, frameRate: Int) {
        self.bitrate = bitrate
        self.frameRate = frameRate
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        lastPixelBuffer = nil
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    /// Encodes the most recent frame again as a keyframe. ScreenCaptureKit only
    /// delivers frames when the screen changes, so without this a client that
    /// lost packets on a static screen would wait indefinitely.
    func reencodeLastFrameAsKeyframe() {
        lock.lock()
        let buffer = lastPixelBuffer
        forceKeyframe = true
        lock.unlock()
        if let buffer { encode(pixelBuffer: buffer) }
    }

    func setBitrate(_ newBitrate: Int) {
        lock.lock()
        bitrate = newBitrate
        let session = self.session
        lock.unlock()
        if let session { applyBitrate(newBitrate, to: session) }
    }

    func encode(sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        encode(pixelBuffer: pixelBuffer)
    }

    /// Serialized by `lock` so capture-queue frames and keyframe re-encodes from
    /// the network queue never submit to the session concurrently. The output
    /// handler does not take the lock, so a synchronous callback cannot deadlock.
    private func encode(pixelBuffer: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        if session == nil || w != width || h != height {
            if let old = session { VTCompressionSessionInvalidate(old) }
            session = makeSession(width: w, height: h)
            width = w
            height = h
            forceKeyframe = true
        }
        guard let session else { return }
        let keyframe = forceKeyframe
        forceKeyframe = false
        lastPixelBuffer = pixelBuffer

        // Host-clock timestamps stay monotonic even when re-encoding an old buffer.
        let pts = CMTime(value: CMTimeValue(MonotonicClock.nowMicros()), timescale: 1_000_000)
        let properties: CFDictionary? = keyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            self?.handleEncoded(sampleBuffer)
        }
        if status != noErr {
            NSLog("PocketMac: VTCompressionSessionEncodeFrame failed: \(status)")
            forceKeyframe = true
        }
    }

    private func makeSession(width: Int, height: Int) -> VTCompressionSession? {
        let lowLatencySpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let hardwareSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]

        // Low-latency rate control is not supported for HEVC on every OS/GPU;
        // fall back to a regular hardware session, then to any encoder.
        for spec in [lowLatencySpec, hardwareSpec, nil] as [[CFString: Any]?] {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: spec.map { $0 as CFDictionary },
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
            guard status == noErr, let session else {
                NSLog("PocketMac: VTCompressionSessionCreate failed (\(status)) with spec \(String(describing: spec))")
                continue
            }
            configure(session)
            return session
        }
        return nil
    }

    private func configure(_ session: VTCompressionSession) {
        func set(_ key: CFString, _ value: CFTypeRef) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { NSLog("PocketMac: VTSessionSetProperty \(key) failed: \(status)") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, frameRate as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 5 as CFNumber)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        applyBitrate(bitrate, to: session)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    private func applyBitrate(_ bitrate: Int, to session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        // Cap bursts at 1.5x the average over one second (bytes, seconds).
        let limits = [Double(bitrate) * 1.5 / 8.0, 1.0] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func handleEncoded(_ sampleBuffer: CMSampleBuffer) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = attachments.first?[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let length = CMBlockBufferGetDataLength(blockBuffer)
        var body = Data(count: length)
        let copyStatus = body.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else { return }

        var parameterSetCount = 0
        var nalHeaderLength: Int32 = 4
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: &nalHeaderLength
        )

        guard var nalUnits = try? HEVC.split(lengthPrefixed: body, lengthSize: Int(nalHeaderLength)) else {
            NSLog("PocketMac: encoder produced an unparsable NAL stream")
            return
        }

        if isKeyframe {
            var parameterSets: [Data] = []
            for index in 0..<parameterSetCount {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let pointer { parameterSets.append(Data(bytes: pointer, count: size)) }
            }
            nalUnits = parameterSets + nalUnits.filter { !HEVC.isParameterSet($0) }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let micros = pts.isValid ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : MonotonicClock.nowMicros()
        onOutput?(Output(data: HEVC.lengthPrefixed(nalUnits), isKeyframe: isKeyframe, timestampMicros: micros))
    }
}
