import Foundation
import XCTest
@testable import PocketMacCrypto

extension Data {
    init(hex: String) {
        let chars = Array(hex.filter { !$0.isWhitespace })
        precondition(chars.count % 2 == 0)
        self.init(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(chars[$0...$0 + 1]), radix: 16)! })
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

final class NoiseKKTests: XCTestCase {
    /// `Noise_KK_25519_ChaChaPoly_SHA256` vector from the cacophony test suite.
    func testCacophonyVector() throws {
        let prologue = Data(hex: "4a6f686e2047616c74")
        let initStatic = try DeviceKeyPair(rawPrivateKey: Data(hex: "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1"))
        let initEphemeral = try DeviceKeyPair(rawPrivateKey: Data(hex: "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"))
        let respStatic = try DeviceKeyPair(rawPrivateKey: Data(hex: "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"))
        let respEphemeral = try DeviceKeyPair(rawPrivateKey: Data(hex: "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"))

        XCTAssertEqual(respStatic.publicKey.rawRepresentation.hex, "31e0303fd6418d2f8c0e78b91f22e8caed0fbe48656dcf4767e4834f701b8f62")
        XCTAssertEqual(initStatic.publicKey.rawRepresentation.hex, "6bc3822a2aa7f4e6981d6538692b3cdf3e6df9eea6ed269eb41d93c22757b75a")

        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: initStatic, remoteStatic: respStatic.publicKey, prologue: prologue, ephemeral: initEphemeral)
        var responder = try NoiseKKHandshake(role: .responder, localStatic: respStatic, remoteStatic: initStatic.publicKey, prologue: prologue, ephemeral: respEphemeral)

        let m1 = try initiator.writeMessage(payload: Data(hex: "4c756477696720766f6e204d69736573"))
        XCTAssertEqual(m1.hex, "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79440177015efc1fe7a37c629af7120a96274e6ab7afcc9261901d0e09ae32a5bb96")
        XCTAssertEqual(try responder.readMessage(m1).hex, "4c756477696720766f6e204d69736573")

        let m2 = try responder.writeMessage(payload: Data(hex: "4d757272617920526f746862617264"))
        XCTAssertEqual(m2.hex, "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843b274d3429adc47ca093ba63ef90f8da89fda108db471dccfa4894aa7b00003")
        XCTAssertEqual(try initiator.readMessage(m2).hex, "4d757272617920526f746862617264")

        XCTAssertTrue(initiator.isComplete)
        XCTAssertTrue(responder.isComplete)
        XCTAssertEqual(initiator.handshakeHash.hex, "24c6b51ecb76277140ca018b5985bc9f03de321dae2d34dcae433dafef0131d9")
        XCTAssertEqual(responder.handshakeHash, initiator.handshakeHash)

        var i = try initiator.transportKeys()
        var r = try responder.transportKeys()
        let transport: [(payload: String, ciphertext: String, fromInitiator: Bool)] = [
            ("462e20412e20486179656b", "966b05bc69ec01b8454d3160a214e6f24a3d884eb31ec2408af63f", true),
            ("4361726c204d656e676572", "0ad887fba4f611bbb4afe44ba3556b8164332ca7d5934634d63d80", false),
            ("4a65616e2d426170746973746520536179", "012b28ae646ae7830e2c5472cb023eab071c1db3d8413ec69b513b83832f974c2d", true),
            ("457567656e2042f6686d20766f6e2042617765726b", "bb3e6a48160d9c5971d37f975727294e0d868342db31832e54d07191ab0ca3c3703b5ed3d9", false),
        ]
        for message in transport {
            let payload = Data(hex: message.payload)
            if message.fromInitiator {
                XCTAssertEqual(try i.send.encryptWithAd(Data(), payload).hex, message.ciphertext)
                XCTAssertEqual(try r.receive.decryptWithAd(Data(), Data(hex: message.ciphertext)), payload)
            } else {
                XCTAssertEqual(try r.send.encryptWithAd(Data(), payload).hex, message.ciphertext)
                XCTAssertEqual(try i.receive.decryptWithAd(Data(), Data(hex: message.ciphertext)), payload)
            }
        }
    }

    func testWrongRemoteStaticFails() throws {
        let a = DeviceKeyPair(), b = DeviceKeyPair(), impostor = DeviceKeyPair()
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: impostor, remoteStatic: b.publicKey, prologue: Data())
        var responder = try NoiseKKHandshake(role: .responder, localStatic: b, remoteStatic: a.publicKey, prologue: Data())
        XCTAssertThrowsError(try responder.readMessage(try initiator.writeMessage()))
    }

    func testPrologueMismatchFails() throws {
        let a = DeviceKeyPair(), b = DeviceKeyPair()
        var initiator = try NoiseKKHandshake(role: .initiator, localStatic: a, remoteStatic: b.publicKey, prologue: Data("session-1".utf8))
        var responder = try NoiseKKHandshake(role: .responder, localStatic: b, remoteStatic: a.publicKey, prologue: Data("session-2".utf8))
        XCTAssertThrowsError(try responder.readMessage(try initiator.writeMessage()))
    }

    func testOutOfTurnIsRejected() throws {
        let a = DeviceKeyPair(), b = DeviceKeyPair()
        var responder = try NoiseKKHandshake(role: .responder, localStatic: b, remoteStatic: a.publicKey, prologue: Data())
        XCTAssertThrowsError(try responder.writeMessage())
        XCTAssertThrowsError(try responder.transportKeys())
    }

    func testPublicKeyCodableAndFingerprint() throws {
        let key = DeviceKeyPair().publicKey
        let decoded = try JSONDecoder().decode(DevicePublicKey.self, from: JSONEncoder().encode(key))
        XCTAssertEqual(decoded, key)
        XCTAssertEqual(key.fingerprint.count, 14)
        XCTAssertThrowsError(try DevicePublicKey(rawRepresentation: Data(count: 5)))
    }
}
