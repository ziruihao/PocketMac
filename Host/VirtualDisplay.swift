import CoreGraphics
import Foundation
import PocketMacProtocol

enum VirtualDisplayError: LocalizedError {
    case unsupported
    case creationFailed(VirtualDisplayGeometry.Size)

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return "Virtual displays are not available on this version of macOS."
        case let .creationFailed(size):
            return "macOS refused to create a \(size.pointWidth)×\(size.pointHeight) pt virtual display."
        }
    }
}

/// Owns the one virtual display shown on the phone. Main thread only: the
/// private API delivers its callbacks on the main queue.
final class VirtualDisplayController {
    /// Runs on the main thread when macOS removes the display on its own.
    var onTerminated: (() -> Void)?

    private var display: PMVirtualDisplay?

    static var isSupported: Bool { PMVirtualDisplay.isSupported }

    var displayID: CGDirectDisplayID? { display?.displayID }

    /// Resizes the current display in place when it fits, so windows stay put
    /// across rotations; otherwise replaces it. `capacity` is the largest edge,
    /// in pixels, the display should be able to grow to without being replaced.
    func configure(_ size: VirtualDisplayGeometry.Size, capacity: Int, refreshRate: Int) throws -> CGDirectDisplayID {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Self.isSupported else { throw VirtualDisplayError.unsupported }

        if let display, display.apply(
            pointWidth: size.pointWidth,
            pointHeight: size.pointHeight,
            hiDPI: true,
            refreshRate: Double(refreshRate)
        ) {
            return display.displayID
        }

        display = nil
        let maxPixels = max(capacity, size.pixelWidth, size.pixelHeight)
        guard let created = PMVirtualDisplay(
            name: "PocketMac",
            pointWidth: size.pointWidth,
            pointHeight: size.pointHeight,
            maxPixelWidth: maxPixels,
            maxPixelHeight: maxPixels,
            hiDPI: true,
            refreshRate: Double(refreshRate),
            sizeInMillimeters: Self.physicalSize(of: size),
            terminationHandler: { [weak self] in
                self?.display = nil
                self?.onTerminated?()
            }
        ) else {
            throw VirtualDisplayError.creationFailed(size)
        }
        display = created
        return created.displayID
    }

    func tearDown() {
        dispatchPrecondition(condition: .onQueue(.main))
        display = nil
    }

    /// macOS derives the display's DPI from its physical size; claim a
    /// Retina-like 220 ppi so it treats the display as HiDPI.
    private static func physicalSize(of size: VirtualDisplayGeometry.Size) -> CGSize {
        let millimetersPerPixel = 25.4 / 220
        return CGSize(
            width: Double(size.pixelWidth) * millimetersPerPixel,
            height: Double(size.pixelHeight) * millimetersPerPixel
        )
    }
}
