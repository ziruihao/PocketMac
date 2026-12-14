import ApplicationServices
import Foundation

/// One contiguous edit from the phone. Never select all or undo a Mac action.
/// If the app can't confirm the field, caret and exact text, leave it untouched.
struct RecentText {
    let element: AXUIElement
    let start: Int
    var text = ""

    init?(_ element: AXUIElement) {
        guard let selection = Self.selection(element) else { return nil }
        self.element = element
        start = selection.location
    }

    static func focusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.15)
        return element
    }

    private static func selection(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        var range = CFRange()
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range),
              range.location >= 0 else { return nil }
        return range
    }

    func clear() {
        guard !text.isEmpty, let current = Self.focusedElement(), CFEqual(current, element),
              var caret = Self.selection(element), caret.length == 0, caret.location == start + text.utf16.count else { return }
        var range = CFRange(location: start, length: text.utf16.count)
        guard let target = AXValueCreate(.cfRange, &range) else { return }
        guard let original = AXValueCreate(.cfRange, &caret),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, target) == .success
        else { return }

        // Read only the selected span. Some apps clamp selections or change
        // them asynchronously, so verify the range again before replacing it.
        var contents: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &contents) == .success,
              let actual = contents as? String, actual.utf16.elementsEqual(text.utf16),
              let selected = Self.selection(element), selected.location == start, selected.length == range.length,
              let focused = Self.focusedElement(), CFEqual(focused, element),
              AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, "" as CFString) == .success
        else {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, original)
            return
        }
    }
}
