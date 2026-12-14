import Foundation

/// Mirrors the subset of macOS `CGEventFlags` that the client can produce.
public struct ModifierFlags: OptionSet, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let shift = ModifierFlags(rawValue: 1 << 0)
    public static let control = ModifierFlags(rawValue: 1 << 1)
    public static let option = ModifierFlags(rawValue: 1 << 2)
    public static let command = ModifierFlags(rawValue: 1 << 3)
    public static let capsLock = ModifierFlags(rawValue: 1 << 4)
    public static let function = ModifierFlags(rawValue: 1 << 5)
}

public enum MouseButton: UInt8, CaseIterable {
    case left = 0
    case right = 1
    case middle = 2
}

public enum ScrollPhase: UInt8, CaseIterable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    // Only scroll wheel events carry momentum.
    case momentumBegan = 4
    case momentumChanged = 5
    case momentumEnded = 6
}

public enum InputEvent: Equatable {
    /// Relative pointer motion in host points.
    case mouseMove(dx: Float, dy: Float)
    /// Absolute pointer position, normalized to 0...1 across the streamed display.
    case mouseMoveAbsolute(x: Float, y: Float)
    case mouseButton(MouseButton, isDown: Bool, clickCount: UInt8)
    /// Pixel scroll deltas; positive `dy` scrolls content down (finger moves down).
    /// A horizontal scroll is also what AppKit uses to track a two-finger page swipe.
    case scroll(dx: Float, dy: Float, phase: ScrollPhase)
    /// Pinch zoom. `magnification` is the incremental factor a trackpad magnify
    /// event carries: 0 is no change, positive zooms in.
    case magnify(magnification: Float, phase: ScrollPhase)
    /// Three-or-more-finger swipe, in trackpad points since the previous event.
    /// Positive `dy` is toward the bottom of the phone. The host posts the
    /// system dock swipe (spaces, Mission Control, App Exposé).
    case swipe(dx: Float, dy: Float, phase: ScrollPhase)
    /// Four-finger pinch, as a change in finger span in trackpad points.
    /// Negative `delta` is pinch-in. The host posts it on the dock-swipe pinch
    /// axis, and macOS maps that to Launchpad or Show Desktop.
    case dockPinch(delta: Float, phase: ScrollPhase)
    /// macOS virtual key code (`kVK_*`), with the modifiers held at the time.
    case key(code: UInt16, isDown: Bool, modifiers: ModifierFlags)
    /// Literal text, injected as a Unicode string independent of keyboard layout.
    case text(String)
    /// Final dictation only. Guard against a focus change during transcription.
    case dictation(String, generation: UInt32, first: Bool, submit: Bool)
    case clearRecentText(generation: UInt32)

    /// Whether the event must arrive, in order. Pointer motion and continuous
    /// gestures are superseded by the next event, so they are sent fire-and-forget.
    public var requiresReliableDelivery: Bool {
        switch self {
        case .mouseMove, .mouseMoveAbsolute, .scroll, .magnify, .swipe, .dockPinch: return false
        case .mouseButton, .key, .text, .dictation, .clearRecentText: return true
        }
    }

    private enum Kind: UInt8 {
        case mouseMove = 1, mouseMoveAbsolute, mouseButton, scroll, key, text, magnify, swipe, dockPinch, dictation, clearRecentText
    }

    func encode(into writer: inout ByteWriter) {
        switch self {
        case let .mouseMove(dx, dy):
            writer.write(Kind.mouseMove.rawValue)
            writer.write(dx)
            writer.write(dy)
        case let .mouseMoveAbsolute(x, y):
            writer.write(Kind.mouseMoveAbsolute.rawValue)
            writer.write(x)
            writer.write(y)
        case let .mouseButton(button, isDown, clickCount):
            writer.write(Kind.mouseButton.rawValue)
            writer.write(button.rawValue)
            writer.write(isDown)
            writer.write(clickCount)
        case let .scroll(dx, dy, phase):
            writer.write(Kind.scroll.rawValue)
            writer.write(dx)
            writer.write(dy)
            writer.write(phase.rawValue)
        case let .magnify(magnification, phase):
            writer.write(Kind.magnify.rawValue)
            writer.write(magnification)
            writer.write(phase.rawValue)
        case let .swipe(dx, dy, phase):
            writer.write(Kind.swipe.rawValue)
            writer.write(dx)
            writer.write(dy)
            writer.write(phase.rawValue)
        case let .dockPinch(delta, phase):
            writer.write(Kind.dockPinch.rawValue)
            writer.write(delta)
            writer.write(phase.rawValue)
        case let .key(code, isDown, modifiers):
            writer.write(Kind.key.rawValue)
            writer.write(code)
            writer.write(isDown)
            writer.write(modifiers.rawValue)
        case let .dictation(string, generation, first, submit):
            writer.write(Kind.dictation.rawValue)
            writer.write(generation)
            writer.write(first)
            writer.write(submit)
            writer.writeString(string)
        case let .clearRecentText(generation):
            writer.write(Kind.clearRecentText.rawValue)
            writer.write(generation)
        case let .text(string):
            writer.write(Kind.text.rawValue)
            writer.writeString(string)
        }
    }

    static func decode(from reader: inout ByteReader) throws -> InputEvent {
        let rawKind = try reader.readUInt8()
        guard let kind = Kind(rawValue: rawKind) else { throw WireError.unknownInputKind(rawKind) }
        switch kind {
        case .mouseMove:
            return .mouseMove(dx: try reader.readFloat(), dy: try reader.readFloat())
        case .mouseMoveAbsolute:
            return .mouseMoveAbsolute(x: try reader.readFloat(), y: try reader.readFloat())
        case .mouseButton:
            guard let button = MouseButton(rawValue: try reader.readUInt8()) else { throw WireError.invalidValue }
            return .mouseButton(button, isDown: try reader.readBool(), clickCount: try reader.readUInt8())
        case .scroll:
            let dx = try reader.readFloat()
            let dy = try reader.readFloat()
            guard let phase = ScrollPhase(rawValue: try reader.readUInt8()) else { throw WireError.invalidValue }
            return .scroll(dx: dx, dy: dy, phase: phase)
        case .magnify:
            let magnification = try reader.readFloat()
            guard let phase = ScrollPhase(rawValue: try reader.readUInt8()) else { throw WireError.invalidValue }
            return .magnify(magnification: magnification, phase: phase)
        case .swipe:
            let dx = try reader.readFloat()
            let dy = try reader.readFloat()
            guard let phase = ScrollPhase(rawValue: try reader.readUInt8()) else { throw WireError.invalidValue }
            return .swipe(dx: dx, dy: dy, phase: phase)
        case .dockPinch:
            let delta = try reader.readFloat()
            guard let phase = ScrollPhase(rawValue: try reader.readUInt8()) else { throw WireError.invalidValue }
            return .dockPinch(delta: delta, phase: phase)
        case .key:
            return .key(
                code: try reader.readUInt16(),
                isDown: try reader.readBool(),
                modifiers: ModifierFlags(rawValue: try reader.readUInt32())
            )
        case .dictation:
            let generation = try reader.readUInt32()
            let first = try reader.readBool()
            let submit = try reader.readBool()
            return .dictation(try reader.readString(), generation: generation, first: first, submit: submit)
        case .clearRecentText:
            return .clearRecentText(generation: try reader.readUInt32())
        case .text:
            return .text(try reader.readString())
        }
    }
}

public struct InputEnvelope: Equatable {
    public enum Delivery: Equatable {
        case unreliable
        case reliable(sequence: UInt32)
    }

    public var delivery: Delivery
    public var event: InputEvent

    public init(delivery: Delivery, event: InputEvent) {
        self.delivery = delivery
        self.event = event
    }
}
