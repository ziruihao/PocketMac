/// macOS virtual key codes (`kVK_*` from Carbon's Events.h), ANSI layout.
public enum MacKeyCode {
    public static let a: UInt16 = 0x00
    public static let s: UInt16 = 0x01
    public static let d: UInt16 = 0x02
    public static let f: UInt16 = 0x03
    public static let h: UInt16 = 0x04
    public static let g: UInt16 = 0x05
    public static let z: UInt16 = 0x06
    public static let x: UInt16 = 0x07
    public static let c: UInt16 = 0x08
    public static let v: UInt16 = 0x09
    public static let b: UInt16 = 0x0B
    public static let q: UInt16 = 0x0C
    public static let w: UInt16 = 0x0D
    public static let e: UInt16 = 0x0E
    public static let r: UInt16 = 0x0F
    public static let y: UInt16 = 0x10
    public static let t: UInt16 = 0x11
    public static let one: UInt16 = 0x12
    public static let two: UInt16 = 0x13
    public static let three: UInt16 = 0x14
    public static let four: UInt16 = 0x15
    public static let six: UInt16 = 0x16
    public static let five: UInt16 = 0x17
    public static let equal: UInt16 = 0x18
    public static let nine: UInt16 = 0x19
    public static let seven: UInt16 = 0x1A
    public static let minus: UInt16 = 0x1B
    public static let eight: UInt16 = 0x1C
    public static let zero: UInt16 = 0x1D
    public static let rightBracket: UInt16 = 0x1E
    public static let o: UInt16 = 0x1F
    public static let u: UInt16 = 0x20
    public static let leftBracket: UInt16 = 0x21
    public static let i: UInt16 = 0x22
    public static let p: UInt16 = 0x23
    public static let returnKey: UInt16 = 0x24
    public static let l: UInt16 = 0x25
    public static let j: UInt16 = 0x26
    public static let quote: UInt16 = 0x27
    public static let k: UInt16 = 0x28
    public static let semicolon: UInt16 = 0x29
    public static let backslash: UInt16 = 0x2A
    public static let comma: UInt16 = 0x2B
    public static let slash: UInt16 = 0x2C
    public static let n: UInt16 = 0x2D
    public static let m: UInt16 = 0x2E
    public static let period: UInt16 = 0x2F
    public static let tab: UInt16 = 0x30
    public static let space: UInt16 = 0x31
    public static let grave: UInt16 = 0x32
    public static let delete: UInt16 = 0x33
    public static let escape: UInt16 = 0x35
    public static let rightCommand: UInt16 = 0x36
    public static let command: UInt16 = 0x37
    public static let shift: UInt16 = 0x38
    public static let capsLock: UInt16 = 0x39
    public static let option: UInt16 = 0x3A
    public static let control: UInt16 = 0x3B
    public static let rightShift: UInt16 = 0x3C
    public static let rightOption: UInt16 = 0x3D
    public static let rightControl: UInt16 = 0x3E
    public static let function: UInt16 = 0x3F
    public static let forwardDelete: UInt16 = 0x75
    public static let leftArrow: UInt16 = 0x7B
    public static let rightArrow: UInt16 = 0x7C
    public static let downArrow: UInt16 = 0x7D
    public static let upArrow: UInt16 = 0x7E

    /// The modifier flag a modifier key toggles, or nil for ordinary keys.
    public static func modifier(for code: UInt16) -> ModifierFlags? {
        switch code {
        case command, rightCommand: return .command
        case shift, rightShift: return .shift
        case option, rightOption: return .option
        case control, rightControl: return .control
        case capsLock: return .capsLock
        case function: return .function
        default: return nil
        }
    }
}
