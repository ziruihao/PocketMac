import PocketMacProtocol
import XCTest

final class NativeTypingTests: XCTestCase {
    func testDictationOnlySubmitsWhenExplicit() {
        XCTAssertEqual(NativeTyping.dictation("", generation: 1, submit: true), [])
        XCTAssertEqual(NativeTyping.dictation("Hello\nworld\t😄", generation: 2, submit: false),
                       [.dictation("Hello world 😄", generation: 2, first: true, submit: false)])
        let first = String(repeating: "a", count: 20)
        let events = NativeTyping.dictation(first + "🎉", generation: 3, submit: true)
        XCTAssertEqual(events, [.dictation(first, generation: 3, first: true, submit: false),
                                .dictation("🎉", generation: 3, first: false, submit: true)])
        XCTAssertTrue(events.allSatisfy { $0.requiresReliableDelivery })
        XCTAssertTrue(InputEvent.clearRecentText(generation: 3).requiresReliableDelivery)
    }

    func testEditingKeys() {
        XCTAssertEqual(NativeTyping.press(MacKeyCode.delete), [
            .key(code: MacKeyCode.delete, isDown: true, modifiers: []),
            .key(code: MacKeyCode.delete, isDown: false, modifiers: [])
        ])
        let expected: [InputEvent] = [.text("a")] + NativeTyping.press(MacKeyCode.tab)
            + [.text("你")] + NativeTyping.press(MacKeyCode.returnKey)
        XCTAssertEqual(NativeTyping.events(for: "a\t你\r\n"), expected)
        XCTAssertEqual(NativeTyping.events(for: ""), [])
    }

    func testUnicodeAcrossEventBoundary() {
        let prefix = String(repeating: "a", count: 19)
        let suffix = "😄👩🏽‍💻e\u{301}"
        XCTAssertEqual(NativeTyping.events(for: prefix + suffix), [.text(prefix), .text(suffix)])
        let long = "a" + String(repeating: "\u{301}", count: 48)
        let chunks = NativeTyping.events(for: long).compactMap { event -> String? in
            guard case .text(let value) = event else { return nil }
            return value
        }
        XCTAssertTrue(chunks.allSatisfy { $0.utf16.count <= 20 })
        XCTAssertEqual(chunks.joined(), long)
    }

    func testClipboardChords() {
        for code in [MacKeyCode.c, MacKeyCode.v] {
            XCTAssertEqual(NativeTyping.press(code, modifiers: .command), [
                .key(code: MacKeyCode.command, isDown: true, modifiers: .command),
                .key(code: code, isDown: true, modifiers: .command),
                .key(code: code, isDown: false, modifiers: .command),
                .key(code: MacKeyCode.command, isDown: false, modifiers: [])
            ])
        }
    }

    func testShortcutPressAndRelease() {
        XCTAssertEqual(NativeTyping.shortcut("c", modifiers: .command),
                       NativeTyping.press(MacKeyCode.c, modifiers: .command))
        let chord = NativeTyping.shortcut("Z", modifiers: [.control, .option])
        XCTAssertEqual(chord?[3], .key(code: MacKeyCode.z, isDown: true, modifiers: [.control, .option, .shift]))
        XCTAssertEqual(chord?.last, .key(code: MacKeyCode.option, isDown: false, modifiers: []))
        XCTAssertNil(NativeTyping.shortcut("c", modifiers: []))
        XCTAssertNil(NativeTyping.shortcut("你好", modifiers: .command))
    }
}
