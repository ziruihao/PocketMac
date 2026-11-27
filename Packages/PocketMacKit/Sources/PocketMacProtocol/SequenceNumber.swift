/// RFC 1982-style serial number comparison so 32-bit counters can wrap.
public enum SequenceNumber {
    /// True when `a` comes after `b`.
    @inlinable
    public static func isNewer(_ a: UInt32, than b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }
}
