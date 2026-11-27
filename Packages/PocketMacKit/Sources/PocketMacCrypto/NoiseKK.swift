#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum NoiseError: Error, Equatable {
    case invalidMessage
    case decryptionFailed
    case wrongState
    case invalidKey
    case nonceExhausted
}

/// A Noise cipher state: a ChaCha20-Poly1305 key plus the next nonce.
public struct CipherState {
    public private(set) var nonce: UInt64 = 0
    let key: SymmetricKey?

    init(key: SymmetricKey? = nil) {
        self.key = key
    }

    public var hasKey: Bool { key != nil }

    /// Noise nonce encoding: 32 zero bits followed by the counter, little-endian.
    static func chachaNonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 {
            bytes[4 + i] = UInt8(truncatingIfNeeded: counter >> (8 * UInt64(i)))
        }
        // 12 bytes is always a valid ChaCha20-Poly1305 nonce length.
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    /// Encrypts with an explicit nonce; does not touch the internal counter.
    public func encrypt(nonce counter: UInt64, ad: Data, plaintext: Data) throws -> Data {
        guard let key else { throw NoiseError.wrongState }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.chachaNonce(counter), authenticating: ad)
        var out = Data(box.ciphertext)
        out.append(contentsOf: box.tag)
        return out
    }

    /// Decrypts with an explicit nonce; does not touch the internal counter.
    public func decrypt(nonce counter: UInt64, ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { throw NoiseError.wrongState }
        guard ciphertext.count >= 16 else { throw NoiseError.decryptionFailed }
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.chachaNonce(counter), ciphertext: body, tag: tag)
            return try ChaChaPoly.open(box, using: key, authenticating: ad)
        } catch {
            throw NoiseError.decryptionFailed
        }
    }

    public mutating func encryptWithAd(_ ad: Data, _ plaintext: Data) throws -> Data {
        guard key != nil else { return plaintext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        let out = try encrypt(nonce: nonce, ad: ad, plaintext: plaintext)
        nonce += 1
        return out
    }

    public mutating func decryptWithAd(_ ad: Data, _ ciphertext: Data) throws -> Data {
        guard key != nil else { return ciphertext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        let out = try decrypt(nonce: nonce, ad: ad, ciphertext: ciphertext)
        nonce += 1
        return out
    }
}

struct SymmetricState {
    private(set) var chainingKey: Data
    private(set) var handshakeHash: Data
    private(set) var cipher = CipherState()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        if name.count <= 32 {
            handshakeHash = name + Data(count: 32 - name.count)
        } else {
            handshakeHash = Data(SHA256.hash(data: name))
        }
        chainingKey = handshakeHash
    }

    mutating func mixHash(_ data: Data) {
        var hasher = SHA256()
        hasher.update(data: handshakeHash)
        hasher.update(data: data)
        handshakeHash = Data(hasher.finalize())
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (ck, key) = Self.hkdf(chainingKey, inputKeyMaterial)
        chainingKey = ck
        cipher = CipherState(key: SymmetricKey(data: key))
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encryptWithAd(handshakeHash, plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decryptWithAd(handshakeHash, ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    func split() -> (CipherState, CipherState) {
        let (k1, k2) = Self.hkdf(chainingKey, Data())
        return (CipherState(key: SymmetricKey(data: k1)), CipherState(key: SymmetricKey(data: k2)))
    }

    private static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise HKDF with two outputs.
    static func hkdf(_ chainingKey: Data, _ inputKeyMaterial: Data) -> (Data, Data) {
        let temp = hmac(chainingKey, inputKeyMaterial)
        let out1 = hmac(temp, Data([0x01]))
        let out2 = hmac(temp, out1 + Data([0x02]))
        return (out1, out2)
    }
}

/// Keys and handshake hash produced by a completed handshake.
public struct NoiseTransportKeys {
    public var send: CipherState
    public var receive: CipherState
    public let handshakeHash: Data
}

/// `Noise_KK_25519_ChaChaPoly_SHA256`: both sides already know each other's
/// static public key (from the paired device registry), so the handshake is
/// one round trip and mutually authenticated.
///
///     KK:
///       -> s
///       <- s
///       ...
///       -> e, es, ss
///       <- e, ee, se
public struct NoiseKKHandshake {
    public enum Role {
        case initiator
        case responder
    }

    public static let protocolName = "Noise_KK_25519_ChaChaPoly_SHA256"
    static let keyLength = 32
    static let tagLength = 16

    public let role: Role
    private let localStatic: Curve25519.KeyAgreement.PrivateKey
    private let remoteStatic: Curve25519.KeyAgreement.PublicKey
    private var localEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Curve25519.KeyAgreement.PublicKey?
    private var symmetric: SymmetricState
    private var step = 0

    public init(role: Role, localStatic: DeviceKeyPair, remoteStatic: DevicePublicKey, prologue: Data) throws {
        try self.init(role: role, localStatic: localStatic, remoteStatic: remoteStatic, prologue: prologue, ephemeral: nil)
    }

    /// `ephemeral` is only for deterministic test vectors.
    init(role: Role, localStatic: DeviceKeyPair, remoteStatic: DevicePublicKey, prologue: Data, ephemeral: DeviceKeyPair?) throws {
        self.role = role
        self.localStatic = localStatic.privateKey
        self.remoteStatic = try remoteStatic.agreementKey()
        self.localEphemeral = ephemeral?.privateKey
        symmetric = SymmetricState(protocolName: Self.protocolName)
        symmetric.mixHash(prologue)
        let localPublic = localStatic.publicKey.rawRepresentation
        let remotePublic = remoteStatic.rawRepresentation
        switch role {
        case .initiator:
            symmetric.mixHash(localPublic)
            symmetric.mixHash(remotePublic)
        case .responder:
            symmetric.mixHash(remotePublic)
            symmetric.mixHash(localPublic)
        }
    }

    public var isComplete: Bool { step == 2 }
    public var handshakeHash: Data { symmetric.handshakeHash }

    private var isWriteTurn: Bool {
        (role == .initiator && step == 0) || (role == .responder && step == 1)
    }

    public mutating func writeMessage(payload: Data = Data()) throws -> Data {
        guard step < 2, isWriteTurn else { throw NoiseError.wrongState }
        let ephemeral = localEphemeral ?? Curve25519.KeyAgreement.PrivateKey()
        localEphemeral = ephemeral
        var message = ephemeral.publicKey.rawRepresentation
        symmetric.mixHash(ephemeral.publicKey.rawRepresentation)
        if step == 0 {
            symmetric.mixKey(try Self.dh(ephemeral, remoteStatic))   // es
            symmetric.mixKey(try Self.dh(localStatic, remoteStatic)) // ss
        } else {
            guard let remoteEphemeral else { throw NoiseError.wrongState }
            symmetric.mixKey(try Self.dh(ephemeral, remoteEphemeral)) // ee
            symmetric.mixKey(try Self.dh(ephemeral, remoteStatic))    // se
        }
        message.append(try symmetric.encryptAndHash(payload))
        step += 1
        return message
    }

    public mutating func readMessage(_ message: Data) throws -> Data {
        guard step < 2, !isWriteTurn else { throw NoiseError.wrongState }
        guard message.count >= Self.keyLength + Self.tagLength else { throw NoiseError.invalidMessage }
        let bytes = Data(message)
        let ephemeralBytes = bytes.prefix(Self.keyLength)
        guard let ephemeral = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralBytes) else {
            throw NoiseError.invalidMessage
        }
        remoteEphemeral = ephemeral
        symmetric.mixHash(Data(ephemeralBytes))
        if step == 0 {
            symmetric.mixKey(try Self.dh(localStatic, ephemeral))    // es
            symmetric.mixKey(try Self.dh(localStatic, remoteStatic)) // ss
        } else {
            guard let localEphemeral else { throw NoiseError.wrongState }
            symmetric.mixKey(try Self.dh(localEphemeral, ephemeral)) // ee
            symmetric.mixKey(try Self.dh(localStatic, ephemeral))    // se
        }
        let payload = try symmetric.decryptAndHash(Data(bytes.dropFirst(Self.keyLength)))
        step += 1
        return payload
    }

    public func transportKeys() throws -> NoiseTransportKeys {
        guard isComplete else { throw NoiseError.wrongState }
        let (initiatorToResponder, responderToInitiator) = symmetric.split()
        switch role {
        case .initiator:
            return NoiseTransportKeys(send: initiatorToResponder, receive: responderToInitiator, handshakeHash: symmetric.handshakeHash)
        case .responder:
            return NoiseTransportKeys(send: responderToInitiator, receive: initiatorToResponder, handshakeHash: symmetric.handshakeHash)
        }
    }

    private static func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey, _ publicKey: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        do {
            return try privateKey.sharedSecretFromKeyAgreement(with: publicKey).withUnsafeBytes { Data($0) }
        } catch {
            throw NoiseError.invalidKey
        }
    }
}
