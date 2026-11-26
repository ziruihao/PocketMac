import Foundation

/// Loss-driven AIMD bitrate control: back off quickly on frame loss, probe
/// upward slowly after several clean reports.
public struct BitrateController {
    public let minBitrate: Int
    public let maxBitrate: Int
    public private(set) var current: Int

    public var lossThreshold: Double = 0.02
    public var decreaseFactor: Double = 0.75
    public var increaseFactor: Double = 1.1
    public var cleanReportsBeforeIncrease = 3

    private var cleanReports = 0

    public init(minBitrate: Int, maxBitrate: Int, initial: Int) {
        precondition(minBitrate <= maxBitrate)
        self.minBitrate = minBitrate
        self.maxBitrate = maxBitrate
        self.current = min(max(initial, minBitrate), maxBitrate)
    }

    /// Returns the new bitrate when it changed.
    public mutating func ingest(framesReceived: Int, framesDropped: Int) -> Int? {
        let total = framesReceived + framesDropped
        guard total > 0 else { return nil }
        let loss = Double(framesDropped) / Double(total)

        let proposed: Int
        if loss > lossThreshold {
            cleanReports = 0
            proposed = Int(Double(current) * decreaseFactor)
        } else if framesDropped == 0 {
            cleanReports += 1
            guard cleanReports >= cleanReportsBeforeIncrease else { return nil }
            cleanReports = 0
            proposed = Int(Double(current) * increaseFactor)
        } else {
            return nil
        }

        let clamped = min(max(proposed, minBitrate), maxBitrate)
        guard clamped != current else { return nil }
        current = clamped
        return clamped
    }
}

/// Simple velocity-based pointer acceleration for the touch trackpad.
public struct PointerAcceleration {
    public var baseGain: Double = 1.2
    /// Extra gain per point/second of finger speed.
    public var gainPerSpeed: Double = 0.0015
    public var maxGain: Double = 4.0

    public init() {}

    public func apply(dx: Double, dy: Double, elapsedSeconds: Double) -> (dx: Double, dy: Double) {
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance > 0 else { return (0, 0) }
        let speed = distance / max(elapsedSeconds, 1.0 / 240.0)
        let gain = min(baseGain + gainPerSpeed * speed, maxGain)
        return (dx * gain, dy * gain)
    }
}

public enum MonotonicClock {
    public static func nowMicros() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000
    }
}

public enum StreamGeometry {
    /// Fits a display of `width`x`height` pixels inside `maxWidth`x`maxHeight`
    /// preserving aspect ratio, rounded down to even dimensions (required by
    /// 4:2:0 chroma subsampling). Never upscales.
    public static func fit(width: Int, height: Int, maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let scale = min(1.0, min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height)))
        let w = Int(Double(width) * scale) & ~1
        let h = Int(Double(height) * scale) & ~1
        return (max(w, 2), max(h, 2))
    }
}
