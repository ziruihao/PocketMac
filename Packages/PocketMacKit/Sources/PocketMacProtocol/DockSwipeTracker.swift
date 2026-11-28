import Foundation

/// Which dock-swipe a Mac trackpad would be performing.
public enum DockSwipeAxis: Int, Equatable {
    /// Spaces. Progress is negative when the fingers move right, so the desktop follows them.
    case horizontal = 1
    /// Fingers moving up produce negative progress. That sign is Mission Control on this Mac; positive is App Exposé.
    case vertical = 2
    /// Fingers closing produce positive progress, matching pinch-in on this Mac.
    case pinch = 3
}

/// One dock-swipe sample after the direction is known.
public struct DockSwipeStep: Equatable {
    public var axis: DockSwipeAxis
    /// Progress to add. About 1.0–1.5 commits the gesture.
    public var delta: Double
    /// The first sample. The host posts this with the began phase.
    public var isFirst: Bool

    public init(axis: DockSwipeAxis, delta: Double, isFirst: Bool) {
        self.axis = axis
        self.delta = delta
        self.isFirst = isFirst
    }
}

/// Turns finger motion into the dock-swipe progress a Mac trackpad produces.
///
/// Horizontal travel stays at the scale that already switches spaces. Vertical
/// travel is shorter so a swipe up on a phone-sized pad still reaches Mission
/// Control. The axis waits until the swipe is clearly one direction, so the
/// first sideways sample of an upward swipe does not become a space switch.
public struct DockSwipeTracker {
    public static let horizontalTravel = 350.0
    public static let verticalTravel = 180.0
    /// Change in finger span, in points, for one unit of pinch progress.
    public static let pinchTravel = 120.0

    public private(set) var axis: DockSwipeAxis?
    private var accumulatedX = 0.0
    private var accumulatedY = 0.0
    private var posted = false

    public init() {}

    public mutating func reset() {
        axis = nil
        accumulatedX = 0
        accumulatedY = 0
        posted = false
    }

    /// `dx` and `dy` are points since the previous sample. `y` grows downward.
    public mutating func feed(dx: Double, dy: Double) -> DockSwipeStep? {
        guard dx.isFinite, dy.isFinite else { return nil }
        accumulatedX += dx
        accumulatedY += dy
        if axis == nil {
            let horizontal = abs(accumulatedX)
            let vertical = abs(accumulatedY)
            let dominant = max(horizontal, vertical)
            guard dominant >= 8 else { return nil }
            let other = min(horizontal, vertical)
            guard dominant >= other * 1.5 || dominant >= 28 else { return nil }
            axis = horizontal >= vertical ? .horizontal : .vertical
        }
        guard let axis else { return nil }
        let travel = axis == .horizontal ? Self.horizontalTravel : Self.verticalTravel
        if !posted {
            posted = true
            // Horizontal stays mirrored. Vertical is the opposite sign: finger-up
            // was opening App Exposé, and this Mac wants that direction negated.
            let signed = axis == .horizontal ? -accumulatedX : accumulatedY
            return DockSwipeStep(axis: axis, delta: signed / travel, isFirst: true)
        }
        let sample = axis == .horizontal ? -dx : dy
        guard sample != 0 else { return nil }
        return DockSwipeStep(axis: axis, delta: sample / travel, isFirst: false)
    }

    /// Pinch-in (`separationChange` negative, fingers closing) is posted positive.
    /// The raw span change was opening the opposite of a Mac pinch-in.
    public static func pinch(separationChange: Double) -> Double {
        guard separationChange.isFinite else { return 0 }
        return -separationChange / pinchTravel
    }
}
