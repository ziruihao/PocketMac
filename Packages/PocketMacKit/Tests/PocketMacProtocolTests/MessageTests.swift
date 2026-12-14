import Foundation
import XCTest
@testable import PocketMacProtocol

final class MessageTests: XCTestCase {
    private func roundTrip(_ message: Message, file: StaticString = #filePath, line: UInt = #line) throws {
        let decoded = try Message.decode(message.encode())
        XCTAssertEqual(decoded, message, file: file, line: line)
    }

    func testAllMessagesRoundTrip() throws {
        let viewport = Viewport(revision: 3, widthPoints: 393, heightPoints: 426, scale: 3)
        try roundTrip(.hello(Hello(maxStreamWidth: 2556, maxStreamHeight: 1179, deviceName: "Ziray’s iPhone Duo", viewport: viewport)))
        try roundTrip(.helloAck(HelloAck(sessionID: 0xDEADBEEF, streamWidth: 1920, streamHeight: 1200, viewportRevision: 3, hostName: "MacBook")))
        try roundTrip(.viewport(viewport))
        try roundTrip(.videoFragment(VideoFragment(
            frameID: 42, index: 3, count: 7, isKeyframe: true,
            timestampMicros: 123_456_789_012, payload: Data([1, 2, 3, 4, 5])
        )))
        try roundTrip(.keyframeRequest)
        try roundTrip(.inputAck(nextExpected: 99))
        try roundTrip(.ping(timestampMicros: .max))
        try roundTrip(.pong(timestampMicros: 1))
        try roundTrip(.report(ClientReport(framesReceived: 60, framesDropped: 2, roundTripMicros: 12_000)))
        try roundTrip(.bye)
        try roundTrip(.textInputFocus(focused: true, generation: 4))
        let current = Message.textInputFocus(focused: true, generation: 5, tools: true, canClear: true)
        try roundTrip(current)
        XCTAssertEqual(try Message.decode(current.encode().dropLast(2)), .textInputFocus(focused: true, generation: 5))
        try roundTrip(.textInputFocus(focused: false, generation: 0))
    }

    func testAllInputEventsRoundTrip() throws {
        let events: [InputEvent] = [
            .mouseMove(dx: -3.5, dy: 12.25),
            .mouseMoveAbsolute(x: 0.5, y: 1),
            .mouseButton(.right, isDown: true, clickCount: 2),
            .scroll(dx: 0, dy: -40, phase: .changed),
            .scroll(dx: 5, dy: -24, phase: .momentumBegan),
            .scroll(dx: 2, dy: -12, phase: .momentumChanged),
            .scroll(dx: 0, dy: 0, phase: .momentumEnded),
            .magnify(magnification: 0.25, phase: .began),
            .swipe(dx: -12, dy: 0, phase: .ended),
            .dockPinch(delta: -8, phase: .changed),
            .key(code: MacKeyCode.c, isDown: false, modifiers: [.command, .shift]),
            .text("héllo 👋"),
            .dictation("Hello!", generation: 15, first: true, submit: false),
            .clearRecentText(generation: 15),
        ]
        for event in events {
            try roundTrip(.input(InputEnvelope(delivery: .unreliable, event: event)))
            try roundTrip(.input(InputEnvelope(delivery: .reliable(sequence: 7), event: event)))
        }
    }

    func testHeaderLayoutIsStable() {
        let bytes = [UInt8](Message.keyframeRequest.encode())
        XCTAssertEqual(bytes, [0x50, 0x4D, PocketMacWire.version, 4])
        let ping = [UInt8](Message.ping(timestampMicros: 0x0102030405060708).encode())
        XCTAssertEqual(Array(ping[4...]), [1, 2, 3, 4, 5, 6, 7, 8], "integers are big-endian")
    }

    func testRejectsMalformedInput() {
        XCTAssertThrowsError(try Message.decode(Data())) { XCTAssertEqual($0 as? WireError, .truncated) }
        XCTAssertThrowsError(try Message.decode(Data([0x00, 0x00, 1, 1]))) { XCTAssertEqual($0 as? WireError, .badMagic) }
        XCTAssertThrowsError(try Message.decode(Data([0x50, 0x4D, 99, 1]))) {
            XCTAssertEqual($0 as? WireError, .unsupportedVersion(99))
        }
        XCTAssertThrowsError(try Message.decode(Data([0x50, 0x4D, 1, 1]))) {
            XCTAssertEqual($0 as? WireError, .unsupportedVersion(1), "v1 clients have no viewport")
        }
        XCTAssertThrowsError(try Message.decode(Data([0x50, 0x4D, PocketMacWire.version, 200]))) {
            XCTAssertEqual($0 as? WireError, .unknownMessageType(200))
        }

        let viewport = Viewport(revision: 0, widthPoints: 1, heightPoints: 1, scale: 2)
        var truncated = Message.hello(Hello(maxStreamWidth: 1, maxStreamHeight: 1, deviceName: "abc", viewport: viewport)).encode()
        truncated.removeLast()
        XCTAssertThrowsError(try Message.decode(truncated)) { XCTAssertEqual($0 as? WireError, .truncated) }

        var badFragment = ByteWriter()
        badFragment.write(PocketMacWire.magic)
        badFragment.write(PocketMacWire.version)
        badFragment.write(UInt8(3))
        badFragment.write(UInt32(1))
        badFragment.write(UInt16(5)) // index
        badFragment.write(UInt16(5)) // count: index must be < count
        badFragment.write(false)
        badFragment.write(UInt64(0))
        XCTAssertThrowsError(try Message.decode(badFragment.data)) { XCTAssertEqual($0 as? WireError, .invalidValue) }

        var nanMove = ByteWriter()
        nanMove.write(PocketMacWire.magic)
        nanMove.write(PocketMacWire.version)
        nanMove.write(UInt8(5))
        nanMove.write(false)
        nanMove.write(UInt32(0))
        nanMove.write(UInt8(1))
        nanMove.write(Float.nan)
        nanMove.write(Float(0))
        XCTAssertThrowsError(try Message.decode(nanMove.data)) { XCTAssertEqual($0 as? WireError, .invalidValue) }

        for bad in [
            Viewport(revision: 0, widthPoints: 0, heightPoints: 10, scale: 2),
            Viewport(revision: 0, widthPoints: 10, heightPoints: 10, scale: .nan),
            Viewport(revision: 0, widthPoints: 10, heightPoints: 10, scale: 0),
        ] {
            XCTAssertThrowsError(try Message.decode(Message.viewport(bad).encode())) {
                XCTAssertEqual($0 as? WireError, .invalidValue)
            }
        }
    }

    func testFragmentFitsInDatagram() {
        let fragment = VideoFragment(
            frameID: 1, index: 0, count: 1, isKeyframe: false, timestampMicros: 0,
            payload: Data(count: VideoFragmenter.maxPayloadSize)
        )
        XCTAssertEqual(Message.videoFragment(fragment).encode().count, PocketMacWire.maxDatagramSize)
    }

    func testReliabilityClassification() {
        XCTAssertFalse(InputEvent.mouseMove(dx: 1, dy: 1).requiresReliableDelivery)
        XCTAssertFalse(InputEvent.scroll(dx: 0, dy: 1, phase: .changed).requiresReliableDelivery)
        XCTAssertFalse(InputEvent.magnify(magnification: 0.1, phase: .changed).requiresReliableDelivery)
        XCTAssertFalse(InputEvent.swipe(dx: 1, dy: 0, phase: .began).requiresReliableDelivery)
        XCTAssertFalse(InputEvent.dockPinch(delta: -1, phase: .began).requiresReliableDelivery)
        XCTAssertTrue(InputEvent.mouseButton(.left, isDown: true, clickCount: 1).requiresReliableDelivery)
        XCTAssertTrue(InputEvent.key(code: 0, isDown: true, modifiers: []).requiresReliableDelivery)
        XCTAssertTrue(InputEvent.text("a").requiresReliableDelivery)
    }
}
