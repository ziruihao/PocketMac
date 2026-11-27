import XCTest
@testable import PocketMacProtocol

final class ReliableInputTests: XCTestCase {
    private let keyDown = InputEvent.key(code: MacKeyCode.a, isDown: true, modifiers: [])
    private let keyUp = InputEvent.key(code: MacKeyCode.a, isDown: false, modifiers: [])

    func testUnreliableEventsAreNotTracked() {
        var sender = ReliableInputSender()
        let env = sender.envelope(for: .mouseMove(dx: 1, dy: 1), nowMicros: 0)
        XCTAssertEqual(env.delivery, .unreliable)
        XCTAssertEqual(sender.pendingCount, 0)
    }

    func testRetransmitsUntilAcknowledged() {
        var sender = ReliableInputSender(retransmitIntervalMicros: 40_000)
        let first = sender.envelope(for: keyDown, nowMicros: 0)
        let second = sender.envelope(for: keyUp, nowMicros: 0)
        XCTAssertEqual(first.delivery, .reliable(sequence: 0))
        XCTAssertEqual(second.delivery, .reliable(sequence: 1))

        XCTAssertEqual(sender.due(nowMicros: 10_000), [])
        XCTAssertEqual(sender.due(nowMicros: 40_000), [first, second])
        XCTAssertEqual(sender.due(nowMicros: 50_000), [], "timer restarts after retransmit")

        sender.acknowledge(nextExpected: 1)
        XCTAssertEqual(sender.due(nowMicros: 100_000), [second])
        sender.acknowledge(nextExpected: 2)
        XCTAssertEqual(sender.pendingCount, 0)
    }

    func testReceiverDeliversInOrderExactlyOnce() {
        var receiver = OrderedReliableReceiver()
        let e0 = InputEvent.key(code: 1, isDown: true, modifiers: [])
        let e1 = InputEvent.key(code: 1, isDown: false, modifiers: [])
        let e2 = InputEvent.text("x")

        XCTAssertEqual(receiver.receive(sequence: 1, event: e1), [], "held back behind the gap")
        XCTAssertEqual(receiver.receive(sequence: 2, event: e2), [])
        XCTAssertEqual(receiver.receive(sequence: 0, event: e0), [e0, e1, e2])
        XCTAssertEqual(receiver.receive(sequence: 1, event: e1), [], "duplicate")
        XCTAssertEqual(receiver.nextExpected, 3)
    }

    func testEndToEndOverLossyLink() {
        var sender = ReliableInputSender(retransmitIntervalMicros: 10)
        var receiver = OrderedReliableReceiver()
        let events = (0..<20).map { InputEvent.key(code: UInt16($0), isDown: $0 % 2 == 0, modifiers: []) }
        var delivered: [InputEvent] = []
        var now: UInt64 = 0

        func transmit(_ env: InputEnvelope, drop: Bool) {
            guard !drop, case let .reliable(seq) = env.delivery else { return }
            delivered += receiver.receive(sequence: seq, event: env.event)
            sender.acknowledge(nextExpected: receiver.nextExpected)
        }

        for (i, event) in events.enumerated() {
            transmit(sender.envelope(for: event, nowMicros: now), drop: i % 3 == 0)
        }
        while sender.pendingCount > 0 {
            now += 10
            for env in sender.due(nowMicros: now) { transmit(env, drop: false) }
        }
        XCTAssertEqual(delivered, events)
    }
}
