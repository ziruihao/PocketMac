import Foundation

/// First byte of every encrypted-channel datagram. Chosen outside the ranges
/// RFC 7983 assigns to STUN (0–3), DTLS (20–63), TURN channels (64–79) and RTP
/// (128–191), and outside the plaintext protocol's `P` magic, so all of them
/// can share one UDP socket.
public enum SecurePacketType: UInt8 {
    case handshakeInitiation = 0xF0
    case handshakeResponse = 0xF1
    case transport = 0xF2

    public static func of(_ packet: Data) -> SecurePacketType? {
        packet.first.flatMap(SecurePacketType.init(rawValue:))
    }
}

/// Sliding-window replay filter for explicit datagram counters (as in WireGuard).
public struct ReplayWindow {
    public static let size: UInt64 = 1024
    private static let wordCount = Int(size / 64)

    private var highest: UInt64 = 0
    private var hasReceived = false
    private var words = [UInt64](repeating: 0, count: ReplayWindow.wordCount)

    public init() {}

    public func isFresh(_ counter: UInt64) -> Bool {
        guard hasReceived, counter <= highest else { return true }
        guard highest - counter < Self.size else { return false }
        return !bit(counter)
    }

    /// Call only after the datagram authenticated.
    public mutating func mark(_ counter: UInt64) {
        if !hasReceived || counter > highest {
            if !hasReceived || counter - highest >= Self.size {
                words = [UInt64](repeating: 0, count: Self.wordCount)
            } else {
                var c = highest + 1
                while c < counter {
                    clear(c)
                    c += 1
                }
            }
            highest = counter
            hasReceived = true
        }
        set(counter)
    }

    private func position(_ counter: UInt64) -> (Int, UInt64) {
        let index = counter % Self.size
        return (Int(index / 64), UInt64(1) << (index % 64))
    }

    private func bit(_ counter: UInt64) -> Bool {
        let (word, mask) = position(counter)
        return words[word] & mask != 0
    }

    private mutating func set(_ counter: UInt64) {
        let (word, mask) = position(counter)
        words[word] |= mask
    }

    private mutating func clear(_ counter: UInt64) {
        let (word, mask) = position(counter)
        words[word] &= ~mask
    }
}

/// Encrypts and decrypts transport datagrams after a completed handshake.
///
/// Wire format: `0xF2 | counter (8 bytes, big-endian) | ciphertext | tag (16)`.
/// The type byte and counter are authenticated as associated data. Datagrams
/// may be lost or reordered, so each carries its own nonce and the receiver
/// filters replays with a sliding window.
public struct SecureSession {
    public static let overhead = 1 + 8 + 16
    static let headerSize = 9

    private let sendCipher: CipherState
    private let receiveCipher: CipherState
    private var nextSendCounter: UInt64 = 0
    private var replay = ReplayWindow()
    public let handshakeHash: Data

    init(keys: NoiseTransportKeys) {
        sendCipher = keys.send
        receiveCipher = keys.receive
        handshakeHash = keys.handshakeHash
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard nextSendCounter < UInt64.max else { throw NoiseError.nonceExhausted }
        let counter = nextSendCounter
        nextSendCounter += 1
        var header = Data(capacity: Self.headerSize + plaintext.count + 16)
        header.append(SecurePacketType.transport.rawValue)
        for shift in stride(from: 56, through: 0, by: -8) {
            header.append(UInt8(truncatingIfNeeded: counter >> UInt64(shift)))
        }
        let ciphertext = try sendCipher.encrypt(nonce: counter, ad: header, plaintext: plaintext)
        return header + ciphertext
    }

    public mutating func open(_ packet: Data) throws -> Data {
        let bytes = Data(packet)
        guard bytes.count >= Self.headerSize + 16, bytes.first == SecurePacketType.transport.rawValue else {
            throw NoiseError.invalidMessage
        }
        var counter: UInt64 = 0
        for i in 1..<Self.headerSize {
            counter = counter << 8 | UInt64(bytes[i])
        }
        guard replay.isFresh(counter) else { throw NoiseError.invalidMessage }
        let header = bytes.prefix(Self.headerSize)
        let plaintext = try receiveCipher.decrypt(nonce: counter, ad: header, ciphertext: Data(bytes.dropFirst(Self.headerSize)))
        replay.mark(counter)
        return plaintext
    }
}

/// Initiator side of the datagram handshake. The initiation packet is built
/// once and resent unchanged until a response arrives, so the responder can
/// recognise retransmissions.
public final class SecureLinkInitiator {
    public let initiationPacket: Data
    private var handshake: NoiseKKHandshake

    public init(localKey: DeviceKeyPair, remoteKey: DevicePublicKey, prologue: Data) throws {
        var handshake = try NoiseKKHandshake(role: .initiator, localStatic: localKey, remoteStatic: remoteKey, prologue: prologue)
        initiationPacket = Data([SecurePacketType.handshakeInitiation.rawValue]) + (try handshake.writeMessage())
        self.handshake = handshake
    }

    public func handleResponse(_ packet: Data) throws -> SecureSession {
        guard SecurePacketType.of(packet) == .handshakeResponse else { throw NoiseError.invalidMessage }
        var attempt = handshake
        _ = try attempt.readMessage(Data(packet.dropFirst()))
        return SecureSession(keys: try attempt.transportKeys())
    }
}

/// Responder side. A retransmitted initiation gets the identical cached
/// response and must not reset the established session.
public final class SecureLinkResponder {
    public struct Accepted {
        public let response: Data
        /// Nil when the initiation was a retransmission of the one already accepted.
        public let newSession: SecureSession?
    }

    private let localKey: DeviceKeyPair
    private let remoteKey: DevicePublicKey
    private let prologue: Data
    private var lastInitiation: Data?
    private var lastResponse: Data?

    public init(localKey: DeviceKeyPair, remoteKey: DevicePublicKey, prologue: Data) {
        self.localKey = localKey
        self.remoteKey = remoteKey
        self.prologue = prologue
    }

    public func handleInitiation(_ packet: Data) throws -> Accepted {
        guard SecurePacketType.of(packet) == .handshakeInitiation else { throw NoiseError.invalidMessage }
        if let lastInitiation, let lastResponse, lastInitiation == packet {
            return Accepted(response: lastResponse, newSession: nil)
        }
        var handshake = try NoiseKKHandshake(role: .responder, localStatic: localKey, remoteStatic: remoteKey, prologue: prologue)
        _ = try handshake.readMessage(Data(packet.dropFirst()))
        let response = Data([SecurePacketType.handshakeResponse.rawValue]) + (try handshake.writeMessage())
        lastInitiation = Data(packet)
        lastResponse = response
        return Accepted(response: response, newSession: SecureSession(keys: try handshake.transportKeys()))
    }
}
