import ApplicationServices
import CoreGraphics
import Foundation
import PocketMacProtocol

/// Turns protocol input events into synthetic CGEvents. Requires the
/// Accessibility permission; without it macOS silently drops posted events.
final class InputInjector {
    var displayID: CGDirectDisplayID = CGMainDisplayID()

    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonsDown: Set<MouseButton> = []
    private var modifiers: ModifierFlags = []
    private var magnifyOpen = false
    private var swipeOpen = false
    private var lastGestureMicros: UInt64 = 0
    private var dockOrigin = 0.0
    private var dockLastDelta = 0.0
    /// 1 = horizontal (spaces), 2 = vertical (Mission Control / App Exposé), 3 = pinch.
    private var dockAxis = 0
    private var swipeTracker = DockSwipeTracker()

    private(set) var editable: AXUIElement?
    private(set) var recent: RecentText?
    private var generation: UInt32 = 0
    private var dictating = false

    func updateFocus(_ element: AXUIElement?, generation: UInt32) {
        editable = element
        self.generation = generation
        recent = nil
        dictating = false
    }

    func reset() {
        recent = nil
        dictating = false
        closeScroll()
        closeMagnify()
        closeSwipe()
        swipeTracker.reset()
        for button in buttonsDown {
            postButton(button, isDown: false, clickCount: 1)
        }
        buttonsDown.removeAll()
        for code in [MacKeyCode.command, MacKeyCode.shift, MacKeyCode.option, MacKeyCode.control]
        where modifiers.contains(MacKeyCode.modifier(for: code)!) {
            postKey(code: code, isDown: false, modifiers: [])
        }
        modifiers = []
    }

    /// Ends a pinch or swipe the client stopped updating, so a lost final
    /// packet cannot leave Mission Control or a magnify stuck open.
    func closeStaleGestures(nowMicros: UInt64) {
        if nowMicros &- lastScrollMicros > 400_000 { closeScroll() }
        guard magnifyOpen || swipeOpen else { return }
        guard nowMicros &- lastGestureMicros > 400_000 else { return }
        closeMagnify()
        closeSwipe()
    }

    func handle(_ event: InputEvent) {
        switch event {
        case let .mouseMove(dx, dy):
            let current = cursorLocation()
            moveCursor(to: CGPoint(x: current.x + CGFloat(dx), y: current.y + CGFloat(dy)), delta: (dx, dy))
        case let .mouseMoveAbsolute(x, y):
            let bounds = CGDisplayBounds(displayID)
            moveCursor(
                to: CGPoint(x: bounds.minX + CGFloat(x) * bounds.width, y: bounds.minY + CGFloat(y) * bounds.height),
                delta: (0, 0)
            )
        case let .mouseButton(button, isDown, clickCount):
            recent = nil
            if isDown { buttonsDown.insert(button) } else { buttonsDown.remove(button) }
            postButton(button, isDown: isDown, clickCount: clickCount)
        case let .scroll(dx, dy, phase):
            postScroll(dx: dx, dy: dy, phase: phase)
        case let .magnify(magnification, phase):
            postMagnify(magnification, phase: phase)
        case let .swipe(dx, dy, phase):
            postSwipe(dx: dx, dy: dy, phase: phase)
        case let .dockPinch(delta, phase):
            postDockPinch(delta, phase: phase)
        case let .key(code, isDown, eventModifiers):
            if isDown {
                if code == MacKeyCode.delete && eventModifiers.isEmpty, recent?.text.isEmpty == false {
                    recent?.text.removeLast()
                    if recent?.text.isEmpty == true { recent = nil }
                } else { recent = nil }
            }
            modifiers = eventModifiers
            postKey(code: code, isDown: isDown, modifiers: eventModifiers)
        case let .text(string):
            if dictating { recent = nil }
            dictating = false
            insert(string)
        case let .dictation(string, expected, first, submit):
            guard expected == generation, let editable else { return }
            guard first || dictating else { return }
            guard let actual = RecentText.focusedElement(), CFEqual(actual, editable) else {
                dictating = false
                return
            }
            if first {
                recent = nil
                dictating = true
            }
            insert(string)
            if submit {
                recent = nil
                dictating = false
                postKey(code: MacKeyCode.returnKey, isDown: true, modifiers: [])
                postKey(code: MacKeyCode.returnKey, isDown: false, modifiers: [])
            }
        case let .clearRecentText(expected):
            guard expected == generation else { return }
            recent?.clear()
            recent = nil
            dictating = false
        }
    }

    private func insert(_ text: String) {
        if recent == nil, let editable { recent = RecentText(editable) }
        recent?.text.append(text)
        if (recent?.text.utf16.count ?? 0) > 4096 { recent = nil }
        postText(text)
    }

    // MARK: - Mouse

    /// Brings the pointer onto `displayID`, e.g. a virtual display that just appeared.
    func centerCursor() {
        let bounds = CGDisplayBounds(displayID)
        guard !bounds.isEmpty else { return }
        moveCursor(to: CGPoint(x: bounds.midX, y: bounds.midY), delta: (0, 0))
    }

    private func cursorLocation() -> CGPoint {
        // Re-read every time so a physical mouse on the Mac stays in sync.
        CGEvent(source: nil)?.location ?? .zero
    }

    private func clampToDisplay(_ point: CGPoint) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX - 1),
            y: min(max(point.y, bounds.minY), bounds.maxY - 1)
        )
    }

    private func moveCursor(to target: CGPoint, delta: (Float, Float)) {
        let point = clampToDisplay(target)
        let type: CGEventType
        let button: CGMouseButton
        if buttonsDown.contains(.left) {
            (type, button) = (.leftMouseDragged, .left)
        } else if buttonsDown.contains(.right) {
            (type, button) = (.rightMouseDragged, .right)
        } else if buttonsDown.contains(.middle) {
            (type, button) = (.otherMouseDragged, .center)
        } else {
            (type, button) = (.mouseMoved, .left)
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.0.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.1.rounded()))
        event.flags = cgFlags(modifiers)
        event.post(tap: .cghidEventTap)
    }

    private func postButton(_ button: MouseButton, isDown: Bool, clickCount: UInt8) {
        let type: CGEventType
        let cgButton: CGMouseButton
        switch button {
        case .left: (type, cgButton) = (isDown ? .leftMouseDown : .leftMouseUp, .left)
        case .right: (type, cgButton) = (isDown ? .rightMouseDown : .rightMouseUp, .right)
        case .middle: (type, cgButton) = (isDown ? .otherMouseDown : .otherMouseUp, .center)
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: cursorLocation(), mouseButton: cgButton) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        event.flags = cgFlags(modifiers)
        event.post(tap: .cghidEventTap)
    }

    private var scrollOpen = false
    private var momentumOpen = false
    private var lastScrollMicros: UInt64 = 0
    private var scrollRemainder = SIMD2<Float>.zero

    private func closeScroll() {
        if scrollOpen { postScroll(dx: 0, dy: 0, phase: .ended) }
        if momentumOpen { postScroll(dx: 0, dy: 0, phase: .momentumEnded) }
    }

    private func postScroll(dx: Float, dy: Float, phase: ScrollPhase) {
        guard dx.isFinite, dy.isFinite, abs(dx) < 1_000_000, abs(dy) < 1_000_000 else { return }
        // Core Graphics uses different values from NSEvent. Keep direct
        // and inertial phases separate and recover missing UDP boundaries.
        var direct: CGScrollPhase?
        var momentum: UInt32 = 0
        switch phase {
        case .none: closeScroll()
        case .began, .changed:
            if phase == .began || momentumOpen { closeScroll() }
            direct = scrollOpen ? .changed : .began
            scrollOpen = true
        case .ended:
            guard scrollOpen else { return }
            direct = .ended
            scrollOpen = false
        case .momentumBegan, .momentumChanged:
            if scrollOpen || phase == .momentumBegan { closeScroll() }
            momentum = momentumOpen ? 2 : CGMomentumScrollPhase.begin.rawValue
            momentumOpen = true
        case .momentumEnded:
            guard momentumOpen else { return }
            momentum = CGMomentumScrollPhase.end.rawValue
            momentumOpen = false
        }
        lastScrollMicros = MonotonicClock.nowMicros()
        if !scrollOpen { scrollRemainder = .zero }
        let delta = SIMD2(dx, dy) + scrollRemainder
        let pixels = delta.rounded(.toNearestOrAwayFromZero)
        if scrollOpen { scrollRemainder = delta - pixels }
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(pixels.y),
            wheel2: Int32(pixels.x),
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(direct?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
        event.flags = cgFlags(modifiers)
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Trackpad gestures
    //
    // Pinch and three-finger swipe are not public CGEvent constructors. The
    // field numbers are the ones WindowServer already reads for a real
    // trackpad (the same layout Mac Mouse Fix posts, which holds on macOS 26).
    // Scroll, click and drag above are the public events a trackpad produces
    // for those gestures.

    private func postMagnify(_ magnification: Float, phase: ScrollPhase) {
        var phase = phase
        if phase == .ended, !magnifyOpen { return }
        if phase == .began { closeSwipe() }
        if phase == .began, magnifyOpen {
            postMagnifyEvent(0, hidPhase: 4)
        }
        if phase == .changed, !magnifyOpen {
            postMagnifyEvent(0, hidPhase: 1)
            magnifyOpen = true
        }
        if phase == .none { phase = .ended }
        postMagnifyEvent(magnification, hidPhase: hidPhase(phase))
        magnifyOpen = phase == .began || phase == .changed
        lastGestureMicros = MonotonicClock.nowMicros()
    }

    private func postMagnifyEvent(_ magnification: Float, hidPhase: Int64) {
        guard let event = CGEvent(source: source) else { return }
        event.type = CGEventType(rawValue: 29)! // NSEventTypeGesture
        event.setIntegerValueField(gestureField(110), value: 8) // kIOHIDEventTypeZoom
        event.setIntegerValueField(gestureField(132), value: hidPhase)
        event.setDoubleValueField(gestureField(113), value: Double(magnification))
        event.location = cursorLocation()
        event.post(tap: .cghidEventTap)
    }

    private func postSwipe(dx: Float, dy: Float, phase: ScrollPhase) {
        var phase = phase
        if phase == .none { phase = .ended }
        if phase == .ended, !swipeOpen {
            swipeTracker.reset()
            return
        }
        if phase == .began {
            if swipeOpen { finishSwipe() }
            swipeTracker.reset()
            closeMagnify()
        }
        if phase == .began || phase == .changed {
            guard let step = swipeTracker.feed(dx: Double(dx), dy: Double(dy)) else {
                lastGestureMicros = MonotonicClock.nowMicros()
                return
            }
            postDockDelta(step.delta, axis: step.axis.rawValue, phase: step.isFirst ? .began : .changed)
            return
        }
        finishSwipe()
        swipeTracker.reset()
    }

    private func postDockPinch(_ separationChange: Float, phase: ScrollPhase) {
        var phase = phase
        if phase == .none { phase = .ended }
        if phase == .ended, !swipeOpen { return }
        if phase == .began, swipeOpen { finishSwipe() }
        if phase == .changed, !swipeOpen { phase = .began }
        if phase == .began {
            swipeTracker.reset()
            closeMagnify()
        }
        let progress = DockSwipeTracker.pinch(separationChange: Double(separationChange))
        if phase == .changed, progress == 0 {
            lastGestureMicros = MonotonicClock.nowMicros()
            return
        }
        postDockDelta(progress, axis: DockSwipeAxis.pinch.rawValue, phase: phase)
    }

    private func postDockDelta(_ delta: Double, axis: Int, phase: ScrollPhase) {
        if phase == .began {
            dockOrigin = 0
            dockLastDelta = 0
            dockAxis = axis
        }
        if phase == .began || phase == .changed {
            dockOrigin += delta
            dockLastDelta = delta
        }
        var hid = hidPhase(phase)
        var exitSpeed = 0.0
        if phase == .ended {
            exitSpeed = dockLastDelta * 100
            if dockLastDelta != 0, (dockLastDelta > 0) != (dockOrigin > 0) {
                hid = 8 // cancelled: the finger reversed
            }
        }
        postDockSwipe(origin: dockOrigin, axis: dockAxis == 0 ? axis : dockAxis, hidPhase: hid, exitSpeed: exitSpeed)
        swipeOpen = phase == .began || phase == .changed
        lastGestureMicros = MonotonicClock.nowMicros()
    }

    /// Posts the dock-swipe pair a trackpad's three-finger swipe produces.
    private func postDockSwipe(origin: Double, axis: Int, hidPhase: Int64, exitSpeed: Double) {
        let marker = CGEvent(source: source)
        marker?.type = CGEventType(rawValue: 29)!
        marker?.setDoubleValueField(gestureField(55), value: 29)
        marker?.setDoubleValueField(gestureField(41), value: 33231)

        guard let event = CGEvent(source: source) else { return }
        event.type = CGEventType(rawValue: 30)!
        event.setDoubleValueField(gestureField(55), value: 30)
        event.setDoubleValueField(gestureField(110), value: 23) // kIOHIDEventTypeDockSwipe
        event.setDoubleValueField(gestureField(132), value: Double(hidPhase))
        event.setDoubleValueField(gestureField(134), value: Double(hidPhase))
        event.setDoubleValueField(gestureField(124), value: origin)
        let bits = Float32(origin).bitPattern
        event.setIntegerValueField(gestureField(135), value: Int64(UInt64(bits)))
        event.setDoubleValueField(gestureField(41), value: 33231)
        // Float32 bit patterns 1, 2 and 3, widened to Double. Horizontal, vertical, pinch.
        let hint: Double
        switch axis {
        case 2: hint = 2.802596928649634e-45
        case 3: hint = 4.203895392974451e-45
        default: hint = 1.401298464324817e-45
        }
        event.setDoubleValueField(gestureField(119), value: hint)
        event.setDoubleValueField(gestureField(139), value: hint)
        event.setDoubleValueField(gestureField(123), value: Double(axis))
        event.setDoubleValueField(gestureField(165), value: Double(axis))
        event.setIntegerValueField(gestureField(136), value: naturalScrolling ? 1 : 0)
        if hidPhase == 4 || hidPhase == 8 {
            event.setDoubleValueField(gestureField(129), value: exitSpeed)
            event.setDoubleValueField(gestureField(130), value: exitSpeed)
        }
        event.location = cursorLocation()
        event.post(tap: .cgSessionEventTap)
        marker?.post(tap: .cgSessionEventTap)
    }

    private var naturalScrolling: Bool {
        // Missing key means the system default, which is natural scrolling on.
        guard let value = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool else {
            return true
        }
        return value
    }

    /// IOHID gesture phases: began 1, changed 2, ended 4.
    private func hidPhase(_ phase: ScrollPhase) -> Int64 {
        switch phase {
        case .none, .ended, .momentumBegan, .momentumChanged, .momentumEnded: return 4
        case .began: return 1
        case .changed: return 2
        }
    }

    private func gestureField(_ raw: UInt32) -> CGEventField {
        CGEventField(rawValue: raw)!
    }

    private func closeMagnify() {
        guard magnifyOpen else { return }
        postMagnifyEvent(0, hidPhase: 4)
        magnifyOpen = false
    }

    private func closeSwipe() {
        guard swipeOpen else { return }
        finishSwipe()
        swipeTracker.reset()
    }

    private func finishSwipe() {
        var hid: Int64 = 4
        if dockLastDelta != 0, (dockLastDelta > 0) != (dockOrigin > 0) { hid = 8 }
        postDockSwipe(origin: dockOrigin, axis: dockAxis == 0 ? 1 : dockAxis, hidPhase: hid, exitSpeed: dockLastDelta * 100)
        swipeOpen = false
    }

    // MARK: - Keyboard

    private func postKey(code: UInt16, isDown: Bool, modifiers: ModifierFlags) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: isDown) else { return }
        if MacKeyCode.modifier(for: code) != nil {
            event.type = .flagsChanged
        }
        event.flags = cgFlags(modifiers)
        event.post(tap: .cghidEventTap)
    }

    private func postText(_ string: String) {
        let units = Array(string.utf16)
        var start = 0
        // CGEvent carries at most ~20 UTF-16 units per event.
        while start < units.count {
            let chunk = Array(units[start..<min(start + 20, units.count)])
            start += chunk.count
            for isDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown) else { continue }
                chunk.withUnsafeBufferPointer { buffer in
                    event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                }
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private func cgFlags(_ flags: ModifierFlags) -> CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.shift) { result.insert(.maskShift) }
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.command) { result.insert(.maskCommand) }
        if flags.contains(.capsLock) { result.insert(.maskAlphaShift) }
        if flags.contains(.function) { result.insert(.maskSecondaryFn) }
        return result
    }
}
