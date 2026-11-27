import CoreGraphics
import CoreMedia
import Foundation
import PocketMacProtocol
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case noDisplay
    case displayNotFound(CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "No display available to capture."
        case let .displayNotFound(id): return "Display \(id) never became available to ScreenCaptureKit."
        }
    }
}

/// Captures one display with ScreenCaptureKit as NV12 pixel buffers.
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    enum Target {
        case mainDisplay
        /// A display that was just created or resized, so ScreenCaptureKit may
        /// not list it, or list its new size, for a moment.
        case virtualDisplay(CGDirectDisplayID, VirtualDisplayGeometry.Size)
    }

    struct Started {
        let displayID: CGDirectDisplayID
        let pixelWidth: Int
        let pixelHeight: Int
    }

    var onFrame: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "pocketmac.capture", qos: .userInteractive)

    func start(_ target: Target, maxWidth: Int, maxHeight: Int, frameRate: Int) async throws -> Started {
        await stop()

        let display: SCDisplay
        let nativeWidth: Int
        let nativeHeight: Int
        switch target {
        case .mainDisplay:
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                throw CaptureError.noDisplay
            }
            display = main
            let mode = CGDisplayCopyDisplayMode(main.displayID)
            nativeWidth = mode?.pixelWidth ?? main.width * 2
            nativeHeight = mode?.pixelHeight ?? main.height * 2
        case let .virtualDisplay(id, size):
            display = try await waitForDisplay(id, pointWidth: size.pointWidth, pointHeight: size.pointHeight)
            nativeWidth = size.pixelWidth
            nativeHeight = size.pixelHeight
        }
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

    /// Polls until ScreenCaptureKit lists the display at the expected size.
    /// After the timeout a display at the wrong size is still used, since
    /// capture scales to the configured output size anyway.
    private func waitForDisplay(
        _ id: CGDirectDisplayID,
        pointWidth: Int,
        pointHeight: Int,
        timeout: Duration = .seconds(3)
    ) async throws -> SCDisplay {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var lastSeen: SCDisplay?
        while true {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == id }) {
                if display.width == pointWidth, display.height == pointHeight { return display }
                lastSeen = display
            }
            if clock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if let lastSeen { return lastSeen }
        throw CaptureError.displayNotFound(id)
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
