import CoreGraphics
import CoreMedia
import Foundation
import PocketMacProtocol
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display available to capture."
        }
    }
}

/// Captures one display with ScreenCaptureKit as NV12 pixel buffers.
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Started {
        let displayID: CGDirectDisplayID
        let pixelWidth: Int
        let pixelHeight: Int
    }

    var onFrame: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "pocketmac.capture", qos: .userInteractive)

    func start(maxWidth: Int, maxHeight: Int, frameRate: Int) async throws -> Started {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw CaptureError.noDisplay
        }

        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let nativeWidth = mode?.pixelWidth ?? display.width * 2
        let nativeHeight = mode?.pixelHeight ?? display.height * 2
        let size = StreamGeometry.fit(width: nativeWidth, height: nativeHeight, maxWidth: maxWidth, maxHeight: maxHeight)

        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.queueDepth = 4
        configuration.showsCursor = true
        configuration.capturesAudio = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        self.stream = stream

        return Started(displayID: display.displayID, pixelWidth: size.width, pixelHeight: size.height)
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        // Idle/blank frames carry no new pixels; only forward complete frames.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }
        onFrame?(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStop?(error)
    }
}
