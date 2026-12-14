import Foundation

/// Estimate release speed on the phone, before network timing can skew it.
/// Integrate exponential decay over elapsed time, independent of refresh rate.
public struct ScrollMomentum {
    private var velocity = SIMD2<Double>.zero
    private var last: Double?
    private var remainder = SIMD2<Double>.zero
    private var began = false
    public private(set) var running = false

    public init() {}

    public mutating func sample(dx: Float, dy: Float, time: Double) {
        let dt = time - (last ?? time)
        last = time
        // The first sample includes the gesture recognition threshold.
        guard dt > 0, dt < 0.08 else { velocity = .zero; return }
        let speed = SIMD2(Double(dx), Double(dy)) / max(dt, 0.004)
        velocity += (speed - velocity) * (1 - exp(-dt / 0.022))
    }

    public mutating func release(time: Double) {
        guard let last, time >= last, time - last < 0.065 else { return }
        velocity *= exp(-max(0, time - last - 0.016) / 0.024)
        let speed = hypot(velocity.x, velocity.y)
        guard speed >= 90 else { return }
        velocity *= min(1, 6000 / speed)
        self.last = time
        running = true
    }

    public mutating func frame(time: Double) -> InputEvent? {
        guard running, let last, time > last else { return nil }
        let dt = time - last
        guard dt < 0.12, hypot(velocity.x, velocity.y) > 12 else { return stop() }
        self.last = time
        let decay = exp(-5.5 * dt)
        remainder += velocity * ((1 - decay) / 5.5)
        velocity *= decay
        let pixels = remainder.rounded(.toNearestOrAwayFromZero)
        remainder -= pixels
        guard pixels != .zero else { return nil }
        defer { began = true }
        return .scroll(dx: Float(pixels.x), dy: Float(pixels.y), phase: began ? .momentumChanged : .momentumBegan)
    }

    public mutating func stop() -> InputEvent? {
        defer { self = Self() }
        return began ? .scroll(dx: 0, dy: 0, phase: .momentumEnded) : nil
    }
}
