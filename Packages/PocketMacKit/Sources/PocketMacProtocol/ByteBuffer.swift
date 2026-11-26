import Foundation

public enum WireError: Error, Equatable {
    case truncated
    case badMagic
    case unsupportedVersion(UInt8)
    case unknownMessageType(UInt8)
    case unknownInputKind(UInt8)
    case invalidValue
    case invalidNALStream
}

/// Big-endian binary writer.
public struct ByteWriter {
    public private(set) var data = Data()

    public init(capacity: Int = 64) {
        data.reserveCapacity(capacity)
    }

    public mutating func write(_ value: UInt8) {
        data.append(value)
    }

    public mutating func write(_ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    public mutating func write(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    public mutating func write(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    public mutating func write(_ value: Float) {
        write(value.bitPattern)
    }

    public mutating func write(_ value: Bool) {
        write(value ? UInt8(1) : UInt8(0))
    }

    /// Writes a UTF-8 string prefixed by a UInt16 byte length, truncated at 65535 bytes.
    public mutating func writeString(_ value: String) {
        let bytes = Array(value.utf8.prefix(Int(UInt16.max)))
        write(UInt16(bytes.count))
        data.append(contentsOf: bytes)
    }

    public mutating func writeBytes(_ bytes: Data) {
        data.append(bytes)
    }
}

/// Big-endian binary reader.
public struct ByteReader {
    private let bytes: [UInt8]
    public private(set) var offset = 0

    public init(_ data: Data) {
        bytes = [UInt8](data)
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw WireError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard remaining >= 2 else { throw WireError.truncated }
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw WireError.truncated }
        var value: UInt32 = 0
        for i in 0..<4 { value = value << 8 | UInt32(bytes[offset + i]) }
        offset += 4
        return value
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard remaining >= 8 else { throw WireError.truncated }
        var value: UInt64 = 0
        for i in 0..<8 { value = value << 8 | UInt64(bytes[offset + i]) }
        offset += 8
        return value
    }

    public mutating func readFloat() throws -> Float {
        let value = Float(bitPattern: try readUInt32())
        guard value.isFinite else { throw WireError.invalidValue }
        return value
    }

    public mutating func readBool() throws -> Bool {
        try readUInt8() != 0
    }

    public mutating func readString() throws -> String {
        let length = Int(try readUInt16())
        guard remaining >= length else { throw WireError.truncated }
        defer { offset += length }
        return String(decoding: bytes[offset..<offset + length], as: UTF8.self)
    }

    public mutating func readRemaining() -> Data {
        defer { offset = bytes.count }
        return Data(bytes[offset...])
    }
}
