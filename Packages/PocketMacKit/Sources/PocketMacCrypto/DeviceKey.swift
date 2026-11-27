#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A device's long-term X25519 identity. The private half never leaves the
/// device; the public half is published to the paired-device registry.
public struct DeviceKeyPair {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() {
        privateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    public init(rawPrivateKey: Data) throws {
        do {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivateKey)
        } catch {
            throw NoiseError.invalidKey
        }
    }

    public var rawPrivateKey: Data { privateKey.rawRepresentation }

    public var publicKey: DevicePublicKey {
        DevicePublicKey(validatedRaw: privateKey.publicKey.rawRepresentation)
    }
}

public struct DevicePublicKey: Hashable, Codable, CustomStringConvertible {
    public let rawRepresentation: Data

    public init(rawRepresentation: Data) throws {
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: rawRepresentation)) != nil else {
            throw NoiseError.invalidKey
        }
        self.rawRepresentation = Data(rawRepresentation)
    }

    init(validatedRaw: Data) {
        rawRepresentation = validatedRaw
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(rawRepresentation: try container.decode(Data.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawRepresentation)
    }

    func agreementKey() throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: rawRepresentation)
        } catch {
            throw NoiseError.invalidKey
        }
    }

    /// Short human-comparable code, e.g. `3F2A-91C0-7B4E`, shown on both
    /// devices so the user can confirm they are paired with the right key.
    public var fingerprint: String {
        let digest = Array(SHA256.hash(data: rawRepresentation).prefix(6))
        return stride(from: 0, to: digest.count, by: 2)
            .map { String(format: "%02X%02X", digest[$0], digest[$0 + 1]) }
            .joined(separator: "-")
    }

    public var description: String { fingerprint }
}
