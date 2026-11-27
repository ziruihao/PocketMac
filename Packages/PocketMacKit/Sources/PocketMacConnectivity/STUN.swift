#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// STUN (RFC 8489) with the TURN (RFC 8656) and ICE (RFC 8445) extensions
/// PocketMac uses.
public struct StunMessage: Equatable {
    public static let magicCookie: UInt32 = 0x2112_A442
    public static let headerSize = 20

    public enum MessageType {
        public static let bindingRequest: UInt16 = 0x0001
        public static let bindingSuccess: UInt16 = 0x0101
        public static let bindingError: UInt16 = 0x0111
        public static let allocateRequest: UInt16 = 0x0003
        public static let refreshRequest: UInt16 = 0x0004
        public static let createPermissionRequest: UInt16 = 0x0008
        public static let channelBindRequest: UInt16 = 0x0009
        public static let sendIndication: UInt16 = 0x0016
        public static let dataIndication: UInt16 = 0x0017

        public static func success(_ request: UInt16) -> UInt16 { request | 0x0100 }
        public static func error(_ request: UInt16) -> UInt16 { request | 0x0110 }
        public static func requestMethod(of type: UInt16) -> UInt16 { type & ~0x0110 }
        public static func isSuccess(_ type: UInt16) -> Bool { type & 0x0110 == 0x0100 }
        public static func isError(_ type: UInt16) -> Bool { type & 0x0110 == 0x0110 }
        public static func isResponse(_ type: UInt16) -> Bool { type & 0x0100 != 0 }
    }

    public enum Attribute {
        public static let mappedAddress: UInt16 = 0x0001
        public static let username: UInt16 = 0x0006
        public static let messageIntegrity: UInt16 = 0x0008
        public static let errorCode: UInt16 = 0x0009
        public static let channelNumber: UInt16 = 0x000C
        public static let lifetime: UInt16 = 0x000D
        public static let xorPeerAddress: UInt16 = 0x0012
        public static let data: UInt16 = 0x0013
        public static let realm: UInt16 = 0x0014
        public static let nonce: UInt16 = 0x0015
        public static let xorRelayedAddress: UInt16 = 0x0016
        public static let requestedTransport: UInt16 = 0x0019
        public static let xorMappedAddress: UInt16 = 0x0020
        public static let priority: UInt16 = 0x0024
        public static let useCandidate: UInt16 = 0x0025
        public static let software: UInt16 = 0x8022
        public static let fingerprint: UInt16 = 0x8028
        public static let iceControlled: UInt16 = 0x8029
        public static let iceControlling: UInt16 = 0x802A
    }

    public var type: UInt16
    public var transactionID: Data
    public var attributes: [(type: UInt16, value: Data)]

    public init(type: UInt16, transactionID: Data = StunMessage.newTransactionID(), attributes: [(type: UInt16, value: Data)] = []) {
        precondition(transactionID.count == 12)
        self.type = type
        self.transactionID = transactionID
        self.attributes = attributes
    }

    public static func newTransactionID() -> Data {
        Data((0..<12).map { _ in UInt8.random(in: 0...255) })
    }

    public static func == (lhs: StunMessage, rhs: StunMessage) -> Bool {
        lhs.type == rhs.type && lhs.transactionID == rhs.transactionID
            && lhs.attributes.map(\.type) == rhs.attributes.map(\.type)
            && lhs.attributes.map(\.value) == rhs.attributes.map(\.value)
    }

    /// Cheap check used to demultiplex a shared socket (RFC 7983).
    public static func looksLikeStun(_ data: Data) -> Bool {
        guard data.count >= headerSize else { return false }
        let b = Array(data.prefix(8))
        guard b[0] & 0xC0 == 0 else { return false }
        let cookie = UInt32(b[4]) << 24 | UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7])
        return cookie == magicCookie
    }

    // MARK: Encoding

    public func encode(integrityKey: Data? = nil, fingerprint: Bool = false) -> Data {
        var body = Data()
        for attribute in attributes where attribute.type != Attribute.messageIntegrity && attribute.type != Attribute.fingerprint {
            Self.append(attribute.type, attribute.value, to: &body)
        }
        var message = header(length: body.count) + body
        if let integrityKey {
            Self.setLength(&message, message.count - Self.headerSize + 24)
            let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: integrityKey)))
            Self.append(Attribute.messageIntegrity, mac, to: &message)
        }
        if fingerprint {
            Self.setLength(&message, message.count - Self.headerSize + 8)
            var crc = Data(count: 4)
            let value = CRC32.checksum(message) ^ 0x5354_554E
            for i in 0..<4 { crc[i] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * i)) }
            Self.append(Attribute.fingerprint, crc, to: &message)
        }
        return message
    }

    private func header(length: Int) -> Data {
        var data = Data(capacity: Self.headerSize)
        data.append(UInt8(type >> 8))
        data.append(UInt8(type & 0xFF))
        data.append(UInt8(length >> 8))
        data.append(UInt8(length & 0xFF))
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: Self.magicCookie >> UInt32(shift)))
        }
        data.append(transactionID)
        return data
    }

    private static func setLength(_ message: inout Data, _ length: Int) {
        let start = message.startIndex
        message[start + 2] = UInt8(length >> 8)
        message[start + 3] = UInt8(length & 0xFF)
    }

    private static func append(_ type: UInt16, _ value: Data, to data: inout Data) {
        data.append(UInt8(type >> 8))
        data.append(UInt8(type & 0xFF))
        data.append(UInt8(value.count >> 8))
        data.append(UInt8(value.count & 0xFF))
        data.append(value)
        let padding = (4 - value.count % 4) % 4
        if padding > 0 { data.append(Data(count: padding)) }
    }

    // MARK: Decoding

    public enum DecodeError: Error {
        case notStun
        case truncated
    }

    public static func decode(_ data: Data) throws -> StunMessage {
        let bytes = [UInt8](data)
        guard looksLikeStun(data) else { throw DecodeError.notStun }
        let length = Int(bytes[2]) << 8 | Int(bytes[3])
        guard length % 4 == 0, headerSize + length <= bytes.count else { throw DecodeError.truncated }
        let type = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        var attributes: [(type: UInt16, value: Data)] = []
        var offset = headerSize
        let end = headerSize + length
        while offset + 4 <= end {
            let attrType = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            let attrLength = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            guard offset + 4 + attrLength <= end else { throw DecodeError.truncated }
            attributes.append((attrType, Data(bytes[(offset + 4)..<(offset + 4 + attrLength)])))
            offset += 4 + attrLength + (4 - attrLength % 4) % 4
        }
        return StunMessage(type: type, transactionID: Data(bytes[8..<20]), attributes: attributes)
    }

    /// Checks MESSAGE-INTEGRITY of a raw received message. Returns false when absent.
    public static func verifyIntegrity(_ raw: Data, key: Data) -> Bool {
        guard let (offset, value) = locate(Attribute.messageIntegrity, in: raw), value.count == 20 else { return false }
        var prefix = Data(raw.prefix(offset))
        setLength(&prefix, offset - headerSize + 24)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: prefix, using: SymmetricKey(data: key)))
        return mac == value
    }

    public static func hasIntegrity(_ raw: Data) -> Bool {
        locate(Attribute.messageIntegrity, in: raw) != nil
    }

    public static func verifyFingerprint(_ raw: Data) -> Bool {
        guard let (offset, value) = locate(Attribute.fingerprint, in: raw), value.count == 4 else { return false }
        let expected = CRC32.checksum(raw.prefix(offset)) ^ 0x5354_554E
        let actual = value.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return expected == actual
    }

    private static func locate(_ wanted: UInt16, in raw: Data) -> (Int, Data)? {
        let bytes = [UInt8](raw)
        guard bytes.count >= headerSize else { return nil }
        var offset = headerSize
        while offset + 4 <= bytes.count {
            let type = UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            let length = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            guard offset + 4 + length <= bytes.count else { return nil }
            if type == wanted {
                return (offset, Data(bytes[(offset + 4)..<(offset + 4 + length)]))
            }
            offset += 4 + length + (4 - length % 4) % 4
        }
        return nil
    }

    // MARK: Attribute helpers

    public func attribute(_ type: UInt16) -> Data? {
        attributes.first { $0.type == type }?.value
    }

    public func string(_ type: UInt16) -> String? {
        attribute(type).map { String(decoding: $0, as: UTF8.self) }
    }

    public func uint32(_ type: UInt16) -> UInt32? {
        guard let value = attribute(type), value.count >= 4 else { return nil }
        return value.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    public var errorCode: Int? {
        guard let value = attribute(Attribute.errorCode), value.count >= 4 else { return nil }
        let bytes = [UInt8](value)
        return Int(bytes[2] & 0x07) * 100 + Int(bytes[3])
    }

    public func xorAddress(_ type: UInt16) -> SocketAddress? {
        guard let value = attribute(type), value.count >= 8 else { return nil }
        let bytes = [UInt8](value)
        let port = (UInt16(bytes[2]) << 8 | UInt16(bytes[3])) ^ UInt16(Self.magicCookie >> 16)
        let mask = xorMask
        switch bytes[1] {
        case 0x01:
            return SocketAddress(family: .ipv4, bytes: (0..<4).map { bytes[4 + $0] ^ mask[$0] }, port: port)
        case 0x02 where bytes.count >= 20:
            return SocketAddress(family: .ipv6, bytes: (0..<16).map { bytes[4 + $0] ^ mask[$0] }, port: port)
        default:
            return nil
        }
    }

    public mutating func add(_ type: UInt16, _ value: Data) {
        attributes.append((type, value))
    }

    public mutating func add(_ type: UInt16, string: String) {
        add(type, Data(string.utf8))
    }

    public mutating func add(_ type: UInt16, uint32 value: UInt32) {
        add(type, Data((0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * $0)) }))
    }

    public mutating func add(_ type: UInt16, uint64 value: UInt64) {
        add(type, Data((0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * $0)) }))
    }

    public mutating func addXorAddress(_ type: UInt16, _ address: SocketAddress) {
        let mask = xorMask
        let port = address.port ^ UInt16(Self.magicCookie >> 16)
        var value = Data([0, address.family == .ipv4 ? 0x01 : 0x02, UInt8(port >> 8), UInt8(port & 0xFF)])
        value.append(contentsOf: address.bytes.enumerated().map { $0.element ^ mask[$0.offset] })
        add(type, value)
    }

    public mutating func addErrorCode(_ code: Int, reason: String) {
        var value = Data([0, 0, UInt8(code / 100), UInt8(code % 100)])
        value.append(contentsOf: reason.utf8)
        add(Attribute.errorCode, value)
    }

    private var xorMask: [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: Self.magicCookie >> UInt32(24 - 8 * $0)) } + [UInt8](transactionID)
    }

    /// TURN long-term credential key: MD5(username:realm:password).
    public static func longTermKey(username: String, realm: String, password: String) -> Data {
        Data(Insecure.MD5.hash(data: Data("\(username):\(realm):\(password)".utf8)))
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        var c = UInt32(index)
        for _ in 0..<8 {
            c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1
        }
        return c
    }

    static func checksum<D: DataProtocol>(_ data: D) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
