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

    func reset() {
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
            if isDown { buttonsDown.insert(button) } else { buttonsDown.remove(button) }
            postButton(button, isDown: isDown, clickCount: clickCount)
        case let .scroll(dx, dy, phase):
            postScroll(dx: dx, dy: dy, phase: phase)
        case let .key(code, isDown, eventModifiers):
            modifiers = eventModifiers
            postKey(code: code, isDown: isDown, modifiers: eventModifiers)
        case let .text(string):
            postText(string)
        }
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

    private func postScroll(dx: Float, dy: Float, phase: ScrollPhase) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(dy.rounded()),
            wheel2: Int32(dx.rounded()),
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // NSEvent phase values: began = 1, changed = 4, ended = 8.
        let phaseValue: Int64
        switch phase {
        case .none: phaseValue = 0
        case .began: phaseValue = 1
        case .changed: phaseValue = 4
        case .ended: phaseValue = 8
        }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phaseValue)
        event.flags = cgFlags(modifiers)
        event.post(tap: .cghidEventTap)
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
