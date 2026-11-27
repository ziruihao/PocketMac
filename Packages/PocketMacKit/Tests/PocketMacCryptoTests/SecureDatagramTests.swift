import Foundation
import XCTest
@testable import PocketMacCrypto

final class SecureDatagramTests: XCTestCase {
    private let phone = DeviceKeyPair()
    private let mac = DeviceKeyPair()
    private let prologue = Data("PocketMac/1 session".utf8)

    private func establish() throws -> (client: SecureSession, host: SecureSession) {
        let initiator = try SecureLinkInitiator(localKey: phone, remoteKey: mac.publicKey, prologue: prologue)
        let responder = SecureLinkResponder(localKey: mac, remoteKey: phone.publicKey, prologue: prologue)
        let accepted = try responder.handleInitiation(initiator.initiationPacket)
        let host = try XCTUnwrap(accepted.newSession)
        let client = try initiator.handleResponse(accepted.response)
        XCTAssertEqual(client.handshakeHash, host.handshakeHash)
        return (client, host)
    }

    func testRoundTripBothDirections() throws {
        var (client, host) = try establish()
        let up = try client.seal(Data("hello".utf8))
        XCTAssertEqual(SecurePacketType.of(up), .transport)
        XCTAssertEqual(up.count, 5 + SecureSession.overhead)
        XCTAssertEqual(try host.open(up), Data("hello".utf8))
        XCTAssertEqual(try client.open(try host.seal(Data("ack".utf8))), Data("ack".utf8))
    }

    func testReplayAndTamperRejected() throws {
        var (client, host) = try establish()
        let packet = try client.seal(Data([1, 2, 3]))
        XCTAssertNoThrow(try host.open(packet))
        XCTAssertThrowsError(try host.open(packet), "replay")

        var tampered = try client.seal(Data([4, 5, 6]))
        tampered[tampered.count - 1] ^= 0x01
        XCTAssertThrowsError(try host.open(tampered))

        var counterChanged = try client.seal(Data([7]))
        counterChanged[8] ^= 0x01
        XCTAssertThrowsError(try host.open(counterChanged))
    }

    func testReorderedPacketsAccepted() throws {
        var (client, host) = try establish()
        let packets = try (0..<5).map { try client.seal(Data([UInt8($0)])) }
        for index in [4, 0, 3, 1, 2] {
            XCTAssertEqual(try host.open(packets[index]), Data([UInt8(index)]))
        }
    }

    func testRetransmittedInitiationKeepsSession() throws {
        let initiator = try SecureLinkInitiator(localKey: phone, remoteKey: mac.publicKey, prologue: prologue)
        let responder = SecureLinkResponder(localKey: mac, remoteKey: phone.publicKey, prologue: prologue)
        let first = try responder.handleInitiation(initiator.initiationPacket)
        let again = try responder.handleInitiation(initiator.initiationPacket)
        XCTAssertNotNil(first.newSession)
        XCTAssertNil(again.newSession)
        XCTAssertEqual(first.response, again.response)
    }

    func testUnknownInitiatorRejected() throws {
        let stranger = DeviceKeyPair()
        let initiator = try SecureLinkInitiator(localKey: stranger, remoteKey: mac.publicKey, prologue: prologue)
        let responder = SecureLinkResponder(localKey: mac, remoteKey: phone.publicKey, prologue: prologue)
        XCTAssertThrowsError(try responder.handleInitiation(initiator.initiationPacket))
    }

    func testReplayWindow() {
        var window = ReplayWindow()
        XCTAssertTrue(window.isFresh(5))
        window.mark(5)
        XCTAssertFalse(window.isFresh(5))
        XCTAssertTrue(window.isFresh(4))
        window.mark(4)
        XCTAssertFalse(window.isFresh(4))
        window.mark(5 + ReplayWindow.size)
        XCTAssertFalse(window.isFresh(5), "fell out of the window")
        XCTAssertTrue(window.isFresh(4 + ReplayWindow.size))
        window.mark(10_000)
        XCTAssertTrue(window.isFresh(9_999))
        XCTAssertFalse(window.isFresh(10_000 - ReplayWindow.size))
        XCTAssertFalse(window.isFresh(10_000))
    }
}
