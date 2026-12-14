/// Translate committed text to existing reliable input messages. Keep each
/// text event within the host's 20 UTF-16 unit CGEvent buffer.
public enum NativeTyping {
    /// Latch locally until a complete chord is known. Dismissing the keyboard
    /// before typing then leaves no modifier held on the remote machine.
    public static func press(_ code: UInt16, modifiers: ModifierFlags = []) -> [InputEvent] {
        let keys = [MacKeyCode.command, MacKeyCode.option, MacKeyCode.control, MacKeyCode.shift]
        var flags = ModifierFlags()
        var result: [InputEvent] = []
        for key in keys {
            guard let flag = MacKeyCode.modifier(for: key), modifiers.contains(flag) else { continue }
            flags.insert(flag)
            result.append(.key(code: key, isDown: true, modifiers: flags))
        }
        result.append(.key(code: code, isDown: true, modifiers: flags))
        result.append(.key(code: code, isDown: false, modifiers: flags))
        for key in keys.reversed() {
            guard let flag = MacKeyCode.modifier(for: key), flags.contains(flag) else { continue }
            flags.remove(flag)
            result.append(.key(code: key, isDown: false, modifiers: flags))
        }
        return result
    }

    public static func shortcut(_ text: String, modifiers: ModifierFlags) -> [InputEvent]? {
        guard !modifiers.isEmpty, text.count == 1 else { return nil }
        if text == " " { return press(MacKeyCode.space, modifiers: modifiers) }
        for key in KeyboardLayout.laptop.joined() where key.isCharacterKey {
            if key.label == text { return press(key.code, modifiers: modifiers) }
            if key.displayLabel(shift: true) == text {
                return press(key.code, modifiers: modifiers.union(.shift))
            }
        }
        return nil
    }

    /// A recognizer can emit punctuation and line breaks. Keep these literal
    /// so only the explicit Enter action can submit a form or message.
    public static func dictation(_ text: String, generation: UInt32, submit: Bool) -> [InputEvent] {
        let literal = text.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
        let chunks = events(for: literal)
        return chunks.enumerated().compactMap { index, event in
            guard case let .text(value) = event else { return nil }
            return .dictation(value, generation: generation, first: index == 0,
                              submit: submit && index == chunks.count - 1)
        }
    }

    public static func events(for text: String) -> [InputEvent] {
        var result: [InputEvent] = []
        var chunk = ""
        func flush() {
            if !chunk.isEmpty { result.append(.text(chunk)) }
            chunk = ""
        }
        for character in text {
            switch character {
            case "\r", "\n", "\r\n":
                flush()
                result += press(MacKeyCode.returnKey)
            case "\t":
                flush()
                result += press(MacKeyCode.tab)
            default:
                let value = String(character)
                if chunk.utf16.count + value.utf16.count > 20 { flush() }
                for scalar in value.unicodeScalars {
                    if chunk.utf16.count + scalar.utf16.count > 20 { flush() }
                    chunk.unicodeScalars.append(scalar)
                }
            }
        }
        flush()
        return result
    }
}
