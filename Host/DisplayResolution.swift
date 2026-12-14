import CoreGraphics
import Foundation

/// The logical desktop can change independently of the encoder's output size.
/// Keep only modes that fit the current phone viewport without stretching.
struct DisplayResolution {
    let displayID: CGDirectDisplayID
    let modes: [CGDisplayMode]
    let preferenceKey: String

    init?(displayID: CGDirectDisplayID, width: Int, height: Int) {
        guard width > 0, height > 0,
              CGDisplayVendorNumber(displayID) == 0x504D, CGDisplayModelNumber(displayID) == 1,
              let available = CGDisplayCopyAllDisplayModes(displayID,
                  [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
        else { return nil }

        var byWidth: [Int: CGDisplayMode] = [:]
        for mode in available {
            guard mode.width <= width, mode.height <= height,
                  mode.width >= min(800, width / 2), mode.height >= min(450, height / 2),
                  abs(Double(mode.width * height) / Double(mode.height * width) - 1) < 0.005
            else { continue }
            // At the same logical width prefer Retina backing when available.
            if let old = byWidth[mode.width], old.pixelWidth >= mode.pixelWidth { continue }
            byWidth[mode.width] = mode
        }
        guard !byWidth.isEmpty else { return nil }
        self.displayID = displayID
        modes = byWidth.values.sorted { $0.width < $1.width }
        preferenceKey = "virtualDisplayWidth-\(width)x\(height)"
    }

    static func label(_ mode: CGDisplayMode) -> String {
        "\(mode.width) × \(mode.height)" + (mode.pixelWidth > mode.width ? " HiDPI" : "")
    }

    var currentIndex: Int? {
        guard let current = CGDisplayCopyDisplayMode(displayID) else { return nil }
        return modes.firstIndex { $0.width == current.width && $0.height == current.height &&
            $0.pixelWidth == current.pixelWidth }
    }

    /// Restrict changes to the virtual display, even if it is currently primary.
    func apply(_ index: Int) -> Bool {
        guard modes.indices.contains(index), CGDisplayVendorNumber(displayID) == 0x504D,
              CGDisplayModelNumber(displayID) == 1 else { return false }
        if currentIndex == index { return true }
        return CGDisplaySetDisplayMode(displayID, modes[index], nil) == .success
    }
}
