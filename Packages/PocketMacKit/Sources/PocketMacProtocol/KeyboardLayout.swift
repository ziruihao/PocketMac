/// Data model for the client's on-screen Mac keyboard. Kept here, not in the
/// iOS target, so the layout can be unit-tested on any platform.
public struct KeySpec: Equatable, Identifiable {
    public var id: String
    public var label: String
    public var shiftedLabel: String?
    public var code: UInt16
    /// Width in key units; a letter key is 1.
    public var width: Double

    public init(_ label: String, _ code: UInt16, shifted: String? = nil, width: Double = 1, id: String? = nil) {
        self.id = id ?? label
        self.label = label
        self.shiftedLabel = shifted
        self.code = code
        self.width = width
    }

    public var modifier: ModifierFlags? { MacKeyCode.modifier(for: code) }

    /// Keys that type a visible character and so get an iOS-style popup
    /// preview. Named keys (esc, arrows, return, ...) carry an explicit id.
    public var isCharacterKey: Bool {
        modifier == nil && label.count == 1 && id == label
    }

    public func displayLabel(shift: Bool) -> String {
        guard shift else { return label }
        if let shiftedLabel { return shiftedLabel }
        return label.count == 1 ? label.uppercased() : label
    }
}

public enum KeyboardLayout {
    public static let rowWidth: Double = 14.5

    /// Height at which a letter key is about as tall as it is wide, so the
    /// keyboard keeps a normal aspect ratio instead of stretching to fill
    /// whatever space it is given.
    public static func naturalHeight(width: Double, spacing: Double) -> Double {
        let row = laptop.max { $0.count < $1.count } ?? []
        let gaps = Double(max(row.count - 1, 0))
        let units = row.reduce(0.0) { $0 + $1.width }
        let key = max((width - spacing * gaps) / max(units, 1), 1)
        let rowCount = Double(max(laptop.count, 1))
        return rowCount * key + spacing * max(rowCount - 1, 0)
    }

    private static func letters(_ pairs: [(String, UInt16)]) -> [KeySpec] {
        pairs.map { KeySpec($0.0, $0.1) }
    }

    public static let laptop: [[KeySpec]] = {
        typealias K = MacKeyCode
        let numberRow: [KeySpec] = [
            KeySpec("esc", K.escape),
            KeySpec("1", K.one, shifted: "!"),
            KeySpec("2", K.two, shifted: "@"),
            KeySpec("3", K.three, shifted: "#"),
            KeySpec("4", K.four, shifted: "$"),
            KeySpec("5", K.five, shifted: "%"),
            KeySpec("6", K.six, shifted: "^"),
            KeySpec("7", K.seven, shifted: "&"),
            KeySpec("8", K.eight, shifted: "*"),
            KeySpec("9", K.nine, shifted: "("),
            KeySpec("0", K.zero, shifted: ")"),
            KeySpec("-", K.minus, shifted: "_"),
            KeySpec("=", K.equal, shifted: "+"),
            KeySpec("⌫", K.delete, width: 1.5, id: "delete"),
        ]
        let topRow: [KeySpec] = [KeySpec("⇥", K.tab, width: 1.5, id: "tab")]
            + letters([("q", K.q), ("w", K.w), ("e", K.e), ("r", K.r), ("t", K.t),
                       ("y", K.y), ("u", K.u), ("i", K.i), ("o", K.o), ("p", K.p)])
            + [
                KeySpec("[", K.leftBracket, shifted: "{"),
                KeySpec("]", K.rightBracket, shifted: "}"),
                KeySpec("\\", K.backslash, shifted: "|"),
            ]
        let homeRow: [KeySpec] = [KeySpec("⇪", K.capsLock, width: 1.75, id: "caps")]
            + letters([("a", K.a), ("s", K.s), ("d", K.d), ("f", K.f), ("g", K.g),
                       ("h", K.h), ("j", K.j), ("k", K.k), ("l", K.l)])
            + [
                KeySpec(";", K.semicolon, shifted: ":"),
                KeySpec("'", K.quote, shifted: "\""),
                KeySpec("⏎", K.returnKey, width: 1.75, id: "return"),
            ]
        let bottomRow: [KeySpec] = [KeySpec("⇧", K.shift, width: 2.25, id: "shift-left")]
            + letters([("z", K.z), ("x", K.x), ("c", K.c), ("v", K.v), ("b", K.b), ("n", K.n), ("m", K.m)])
            + [
                KeySpec(",", K.comma, shifted: "<"),
                KeySpec(".", K.period, shifted: ">"),
                KeySpec("/", K.slash, shifted: "?"),
                KeySpec("⇧", K.rightShift, width: 2.25, id: "shift-right"),
            ]
        let spaceRow: [KeySpec] = [
            KeySpec("`", K.grave, shifted: "~"),
            KeySpec("⌃", K.control, width: 1.25, id: "control"),
            KeySpec("⌥", K.option, width: 1.25, id: "option"),
            KeySpec("⌘", K.command, width: 1.5, id: "command-left"),
            KeySpec("", K.space, width: 4.5, id: "space"),
            KeySpec("⌘", K.rightCommand, width: 1, id: "command-right"),
            KeySpec("←", K.leftArrow, id: "left"),
            KeySpec("↑", K.upArrow, id: "up"),
            KeySpec("↓", K.downArrow, id: "down"),
            KeySpec("→", K.rightArrow, id: "right"),
        ]
        return [numberRow, topRow, homeRow, bottomRow, spaceRow]
    }()
}
