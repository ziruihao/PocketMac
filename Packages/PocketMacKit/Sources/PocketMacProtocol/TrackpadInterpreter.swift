import Foundation

/// One finger on the trackpad surface. `y` increases toward the bottom.
public struct TrackpadContact: Equatable {
    public var id: Int
    public var x: Double
    public var y: Double

    public init(id: Int, x: Double, y: Double) {
        self.id = id
        self.x = x
        self.y = y
    }
}

/// Events produced by one touch sample, plus when to ask again so a still
/// finger can become a drag without a further move.
public struct TrackpadOutcome: Equatable {
    public var events: [InputEvent]
    public var wakeAt: Double?

    public init(events: [InputEvent], wakeAt: Double? = nil) {
        self.events = events
        self.wakeAt = wakeAt
    }
}

/// Turns a stream of touch samples into the gestures a Mac trackpad produces:
/// pointer motion, click, right-click, drag, scroll, pinch-zoom, swipe and a four-finger pinch.
/// The host posts those as the system's own events.
public struct TrackpadInterpreter {
    public struct Configuration {
        public var pointerScale: Double = 1.6
        public var scrollGain: Double = 2
        /// Travel, in points, before a touch stops being a tap.
        public var movementSlop: Double = 10
        public var tapTimeout: Double = 0.35
        public var doubleClickInterval: Double = 0.35
        public var longPressDelay: Double = 0.28
        /// Relative finger-span change that commits two fingers to a pinch.
        public var pinchThreshold: Double = 0.08
        public var acceleration = PointerAcceleration()

        public init() {}
    }

    public var configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    private struct Finger {
        var x: Double
        var y: Double
    }

    private enum Mode {
        case idle
        /// Fingers are down, but the gesture is not committed yet.
        case pending(start: Double, origin: [Int: Finger])
        case pointer(last: Finger, lastTime: Double)
        case drag(last: Finger)
        case scroll(lastCentroid: Finger)
        case pinch(lastDistance: Double)
        case swipe(lastCentroid: Finger, count: Int)
        /// Four or more fingers changing span. macOS maps this pinch to Launchpad or Show Desktop.
        case dockPinch(lastDistance: Double, count: Int)
        /// A finger lifted out of a gesture. Ignore the ones still down so
        /// they don't become a pointer jump.
        case ignoring
    }

    private var mode: Mode = .idle
    private var lastLeftClickTime = -Double.infinity
    private var leftClickCount: UInt8 = 0

    /// `time` is seconds on a monotonic clock. `cancelled` aborts a tap.
    public mutating func handle(contacts: [TrackpadContact], time: Double, cancelled: Bool = false) -> TrackpadOutcome {
        guard contacts.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return TrackpadOutcome(events: [])
        }
        let fingers = Self.fingers(from: contacts)
        if cancelled {
            return TrackpadOutcome(events: endGesture(allowTap: false))
        }
        if fingers.isEmpty {
            return TrackpadOutcome(events: endGesture(allowTap: true, time: time))
        }

        switch mode {
        case .idle:
            mode = .pending(start: time, origin: fingers)
            return TrackpadOutcome(events: [], wakeAt: wake(from: time, count: fingers.count))
        case .ignoring:
            return TrackpadOutcome(events: [])
        case let .pending(start, origin):
            if Set(fingers.keys) != Set(origin.keys) {
                return retarget(fingers, time: time)
            }
            return updatePending(start: start, origin: origin, fingers: fingers, time: time)
        case .pointer, .drag, .scroll, .pinch, .swipe, .dockPinch:
            if fingers.count != fingerCount(mode) {
                return retarget(fingers, time: time)
            }
            return updateActive(fingers, time: time)
        }
    }

    /// Ends whatever gesture is open. Used when the surface leaves the screen.
    public mutating func reset() -> TrackpadOutcome {
        TrackpadOutcome(events: endGesture(allowTap: false))
    }

    // MARK: - Pending

    private mutating func updatePending(start: Double, origin: [Int: Finger], fingers: [Int: Finger], time: Double) -> TrackpadOutcome {
        let count = fingers.count
        if count == 2, let pinch = pinchDelta(from: origin, to: fingers), abs(pinch) >= configuration.pinchThreshold {
            mode = .pinch(lastDistance: separation(fingers))
            var events = [InputEvent.magnify(magnification: 0, phase: .began)]
            if pinch != 0 {
                events.append(.magnify(magnification: Float(pinch), phase: .changed))
            }
            return TrackpadOutcome(events: events)
        }
        if count >= 4, let pinch = pinchDelta(from: origin, to: fingers), abs(pinch) >= configuration.pinchThreshold {
            let span = separation(fingers)
            let delta = span - separation(origin)
            mode = .dockPinch(lastDistance: span, count: count)
            return TrackpadOutcome(events: [.dockPinch(delta: Float(delta), phase: .began)])
        }
        if let from = centroid(origin), let to = centroid(fingers), distance(from, to) >= configuration.movementSlop {
            return commitMove(from: from, to: to, count: count, start: start, time: time)
        }
        if count == 1, time - start >= configuration.longPressDelay, let finger = fingers.values.first {
            mode = .drag(last: finger)
            return TrackpadOutcome(events: [leftButton(down: true, time: time)])
        }
        return TrackpadOutcome(events: [], wakeAt: wake(from: start, count: count, now: time))
    }

    private mutating func commitMove(from: Finger, to: Finger, count: Int, start: Double, time: Double) -> TrackpadOutcome {
        let dx = to.x - from.x
        let dy = to.y - from.y
        switch count {
        case 1:
            mode = .pointer(last: to, lastTime: time)
            let accelerated = configuration.acceleration.apply(dx: dx, dy: dy, elapsedSeconds: time - start)
            return TrackpadOutcome(events: [move(accelerated.dx * configuration.pointerScale, accelerated.dy * configuration.pointerScale)])
        case 2:
            mode = .scroll(lastCentroid: to)
            return TrackpadOutcome(events: [scroll(dx * configuration.scrollGain, dy * configuration.scrollGain, .began)])
        default:
            mode = .swipe(lastCentroid: to, count: count)
            return TrackpadOutcome(events: [swipe(dx, dy, .began)])
        }
    }

    /// A finger landed or lifted. Close the open gesture first so a scroll
    /// can't turn into a click. More fingers may start a new gesture; fewer
    /// are ignored until everything lifts.
    private mutating func retarget(_ fingers: [Int: Finger], time: Double) -> TrackpadOutcome {
        let before = fingerCount(mode)
        let ended = endGesture(allowTap: false)
        if fingers.count > before {
            mode = .pending(start: time, origin: fingers)
            return TrackpadOutcome(events: ended, wakeAt: wake(from: time, count: fingers.count))
        }
        mode = .ignoring
        return TrackpadOutcome(events: ended)
    }

    // MARK: - Active

    private mutating func updateActive(_ fingers: [Int: Finger], time: Double) -> TrackpadOutcome {
        switch mode {
        case let .pointer(last, lastTime):
            guard let finger = fingers.values.first else { return TrackpadOutcome(events: []) }
            let dx = finger.x - last.x
            let dy = finger.y - last.y
            mode = .pointer(last: finger, lastTime: time)
            guard dx != 0 || dy != 0 else { return TrackpadOutcome(events: []) }
            let accelerated = configuration.acceleration.apply(dx: dx, dy: dy, elapsedSeconds: time - lastTime)
            return TrackpadOutcome(events: [move(accelerated.dx * configuration.pointerScale, accelerated.dy * configuration.pointerScale)])
        case let .drag(last):
            guard let finger = fingers.values.first else { return TrackpadOutcome(events: []) }
            let dx = (finger.x - last.x) * configuration.pointerScale
            let dy = (finger.y - last.y) * configuration.pointerScale
            mode = .drag(last: finger)
            guard dx != 0 || dy != 0 else { return TrackpadOutcome(events: []) }
            return TrackpadOutcome(events: [move(dx, dy)])
        case let .scroll(lastCentroid):
            guard let to = centroid(fingers) else { return TrackpadOutcome(events: []) }
            let dx = (to.x - lastCentroid.x) * configuration.scrollGain
            let dy = (to.y - lastCentroid.y) * configuration.scrollGain
            mode = .scroll(lastCentroid: to)
            guard dx != 0 || dy != 0 else { return TrackpadOutcome(events: []) }
            return TrackpadOutcome(events: [scroll(dx, dy, .changed)])
        case let .pinch(lastDistance):
            let span = separation(fingers)
            mode = .pinch(lastDistance: span)
            guard lastDistance > 1, span > 1 else { return TrackpadOutcome(events: []) }
            let magnification = span / lastDistance - 1
            guard magnification != 0 else { return TrackpadOutcome(events: []) }
            return TrackpadOutcome(events: [.magnify(magnification: Float(magnification), phase: .changed)])
        case let .swipe(lastCentroid, count):
            guard let to = centroid(fingers) else { return TrackpadOutcome(events: []) }
            let dx = to.x - lastCentroid.x
            let dy = to.y - lastCentroid.y
            mode = .swipe(lastCentroid: to, count: count)
            guard dx != 0 || dy != 0 else { return TrackpadOutcome(events: []) }
            return TrackpadOutcome(events: [swipe(dx, dy, .changed)])
        case let .dockPinch(lastDistance, count):
            let span = separation(fingers)
            mode = .dockPinch(lastDistance: span, count: count)
            let delta = span - lastDistance
            guard delta != 0 else { return TrackpadOutcome(events: []) }
            return TrackpadOutcome(events: [.dockPinch(delta: Float(delta), phase: .changed)])
        case .idle, .pending, .ignoring:
            return TrackpadOutcome(events: [])
        }
    }

    // MARK: - Ending

    private mutating func endGesture(allowTap: Bool, time: Double = 0) -> [InputEvent] {
        let events: [InputEvent]
        switch mode {
        case let .pending(start, origin):
            events = allowTap ? tap(start: start, origin: origin, time: time) : []
        case .pointer:
            events = []
        case .drag:
            events = [leftButton(down: false, time: time)]
        case .scroll:
            events = [scroll(0, 0, .ended)]
        case .pinch:
            events = [.magnify(magnification: 0, phase: .ended)]
        case .swipe:
            events = [swipe(0, 0, .ended)]
        case .dockPinch:
            events = [.dockPinch(delta: 0, phase: .ended)]
        case .idle, .ignoring:
            events = []
        }
        mode = .idle
        return events
    }

    private mutating func tap(start: Double, origin: [Int: Finger], time: Double) -> [InputEvent] {
        guard time - start <= configuration.tapTimeout else { return [] }
        switch origin.count {
        case 1:
            return [leftButton(down: true, time: time), leftButton(down: false, time: time)]
        case 2:
            lastLeftClickTime = -.infinity
            return [
                .mouseButton(.right, isDown: true, clickCount: 1),
                .mouseButton(.right, isDown: false, clickCount: 1),
            ]
        default:
            return []
        }
    }

    private func fingerCount(_ mode: Mode) -> Int {
        switch mode {
        case .idle, .ignoring: return 0
        case let .pending(_, origin): return origin.count
        case .pointer, .drag: return 1
        case .scroll, .pinch: return 2
        case let .swipe(_, count): return count
        case let .dockPinch(_, count): return count
        }
    }

    private func wake(from start: Double, count: Int, now: Double = -.infinity) -> Double? {
        guard count == 1 else { return nil }
        let at = start + configuration.longPressDelay
        return now >= at ? nil : at
    }

    // MARK: - Events

    private mutating func leftButton(down: Bool, time: Double) -> InputEvent {
        if down {
            if time - lastLeftClickTime < configuration.doubleClickInterval, leftClickCount < 3 {
                leftClickCount += 1
            } else {
                leftClickCount = 1
            }
            lastLeftClickTime = time
        }
        return .mouseButton(.left, isDown: down, clickCount: max(leftClickCount, 1))
    }

    private func move(_ dx: Double, _ dy: Double) -> InputEvent {
        .mouseMove(dx: Float(dx), dy: Float(dy))
    }

    private func scroll(_ dx: Double, _ dy: Double, _ phase: ScrollPhase) -> InputEvent {
        .scroll(dx: Float(dx), dy: Float(dy), phase: phase)
    }

    private func swipe(_ dx: Double, _ dy: Double, _ phase: ScrollPhase) -> InputEvent {
        .swipe(dx: Float(dx), dy: Float(dy), phase: phase)
    }

    // MARK: - Geometry

    private func pinchDelta(from origin: [Int: Finger], to fingers: [Int: Finger]) -> Double? {
        let initial = separation(origin)
        let current = separation(fingers)
        guard initial > 1, current > 1 else { return nil }
        return current / initial - 1
    }

    private func centroid(_ fingers: [Int: Finger]) -> Finger? {
        guard !fingers.isEmpty else { return nil }
        let n = Double(fingers.count)
        return Finger(
            x: fingers.values.reduce(0) { $0 + $1.x } / n,
            y: fingers.values.reduce(0) { $0 + $1.y } / n
        )
    }

    private func separation(_ fingers: [Int: Finger]) -> Double {
        let points = Array(fingers.values)
        guard points.count >= 2 else { return 0 }
        var maxDistance = 0.0
        for i in 0..<points.count {
            for j in (i + 1)..<points.count {
                maxDistance = max(maxDistance, distance(points[i], points[j]))
            }
        }
        return maxDistance
    }

    private func distance(_ a: Finger, _ b: Finger) -> Double {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func fingers(from contacts: [TrackpadContact]) -> [Int: Finger] {
        var fingers: [Int: Finger] = [:]
        for contact in contacts {
            fingers[contact.id] = Finger(x: contact.x, y: contact.y)
        }
        return fingers
    }
}
