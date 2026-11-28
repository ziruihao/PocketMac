import XCTest
@testable import PocketMacProtocol

final class TrackpadInterpreterTests: XCTestCase {
    private func finger(_ id: Int, _ x: Double, _ y: Double) -> TrackpadContact {
        TrackpadContact(id: id, x: x, y: y)
    }

    func testTapAndDoubleTap() {
        var pad = TrackpadInterpreter()
        XCTAssertEqual(pad.handle(contacts: [finger(1, 4, 4)], time: 0).events, [])
        XCTAssertEqual(pad.handle(contacts: [], time: 0.1).events, [
            .mouseButton(.left, isDown: true, clickCount: 1),
            .mouseButton(.left, isDown: false, clickCount: 1),
        ])
        _ = pad.handle(contacts: [finger(1, 4, 4)], time: 0.2)
        XCTAssertEqual(pad.handle(contacts: [], time: 0.25).events, [
            .mouseButton(.left, isDown: true, clickCount: 2),
            .mouseButton(.left, isDown: false, clickCount: 2),
        ])
    }

    func testSlowPressDoesNotClick() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0)], time: 0)
        XCTAssertEqual(pad.handle(contacts: [], time: 0.5).events, [])
    }

    func testMoveDoesNotClick() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0)], time: 0)
        let moved = pad.handle(contacts: [finger(1, 40, 0)], time: 0.05)
        let accelerated = PointerAcceleration().apply(dx: 40, dy: 0, elapsedSeconds: 0.05)
        XCTAssertEqual(moved.events, [
            .mouseMove(dx: Float(accelerated.dx * 1.6), dy: Float(accelerated.dy * 1.6)),
        ])
        XCTAssertEqual(pad.handle(contacts: [], time: 0.1).events, [])
    }

    func testLongPressDrags() {
        var pad = TrackpadInterpreter()
        let down = pad.handle(contacts: [finger(1, 10, 10)], time: 0)
        XCTAssertEqual(down.wakeAt, 0.28)
        XCTAssertEqual(pad.handle(contacts: [finger(1, 10, 10)], time: 0.28).events, [
            .mouseButton(.left, isDown: true, clickCount: 1),
        ])
        XCTAssertEqual(pad.handle(contacts: [finger(1, 25, 10)], time: 0.4).events, [
            .mouseMove(dx: 24, dy: 0),
        ])
        XCTAssertEqual(pad.handle(contacts: [], time: 0.5).events, [
            .mouseButton(.left, isDown: false, clickCount: 1),
        ])
    }

    func testTwoFingerTapRightClicks() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0), finger(2, 30, 0)], time: 0)
        XCTAssertEqual(pad.handle(contacts: [], time: 0.1).events, [
            .mouseButton(.right, isDown: true, clickCount: 1),
            .mouseButton(.right, isDown: false, clickCount: 1),
        ])
    }

    func testTwoFingerDragScrolls() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0), finger(2, 40, 0)], time: 0)
        XCTAssertEqual(
            pad.handle(contacts: [finger(1, 0, 30), finger(2, 40, 30)], time: 0.1).events,
            [.scroll(dx: 0, dy: 60, phase: .began)]
        )
        XCTAssertEqual(
            pad.handle(contacts: [finger(1, 0, 40), finger(2, 40, 40)], time: 0.2).events,
            [.scroll(dx: 0, dy: 20, phase: .changed)]
        )
        XCTAssertEqual(pad.handle(contacts: [], time: 0.3).events, [
            .scroll(dx: 0, dy: 0, phase: .ended),
        ])
    }

    func testPinchZoomsInsteadOfScrolling() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0), finger(2, 200, 0)], time: 0)
        XCTAssertEqual(
            pad.handle(contacts: [finger(1, 0, 0), finger(2, 300, 0)], time: 0.1).events,
            [
                .magnify(magnification: 0, phase: .began),
                .magnify(magnification: 0.5, phase: .changed),
            ]
        )
        XCTAssertEqual(pad.handle(contacts: [], time: 0.2).events, [
            .magnify(magnification: 0, phase: .ended),
        ])
    }

    func testThreeFingerSwipeUp() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 40), finger(2, 20, 40), finger(3, 40, 40)], time: 0)
        XCTAssertEqual(
            pad.handle(contacts: [finger(1, 0, 0), finger(2, 20, 0), finger(3, 40, 0)], time: 0.1).events,
            [.swipe(dx: 0, dy: -40, phase: .began)]
        )
    }

    func testFourFingerPinchIn() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [
            finger(1, 0, 0), finger(2, 120, 0), finger(3, 0, 120), finger(4, 120, 120),
        ], time: 0)
        let outcome = pad.handle(contacts: [
            finger(1, 30, 30), finger(2, 90, 30), finger(3, 30, 90), finger(4, 90, 90),
        ], time: 0.1)
        guard case let .dockPinch(delta, phase) = outcome.events.first else {
            return XCTFail("expected a dock pinch, got \(outcome.events)")
        }
        XCTAssertEqual(phase, .began)
        XCTAssertLessThan(delta, 0, "pinch-in closes the span")
        XCTAssertEqual(Double(delta), -60 * 2.squareRoot(), accuracy: 0.01)
        XCTAssertEqual(pad.handle(contacts: [], time: 0.2).events, [
            .dockPinch(delta: 0, phase: .ended),
        ])
    }

    func testFourFingerSpreadIsPinchOut() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [
            finger(1, 30, 30), finger(2, 90, 30), finger(3, 30, 90), finger(4, 90, 90),
        ], time: 0)
        let outcome = pad.handle(contacts: [
            finger(1, 0, 0), finger(2, 120, 0), finger(3, 0, 120), finger(4, 120, 120),
        ], time: 0.1)
        guard case let .dockPinch(delta, phase) = outcome.events.first else {
            return XCTFail("expected a dock pinch, got \(outcome.events)")
        }
        XCTAssertEqual(phase, .began)
        XCTAssertGreaterThan(delta, 0)
    }

    func testThreeFingerSwipe() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0), finger(2, 20, 0), finger(3, 40, 0)], time: 0)
        XCTAssertEqual(
            pad.handle(contacts: [finger(1, 40, 0), finger(2, 60, 0), finger(3, 80, 0)], time: 0.1).events,
            [.swipe(dx: 40, dy: 0, phase: .began)]
        )
        XCTAssertEqual(pad.handle(contacts: [], time: 0.2).events, [
            .swipe(dx: 0, dy: 0, phase: .ended),
        ])
    }

    func testLiftingAFingerEndsTheGestureWithoutAClick() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0), finger(2, 40, 0)], time: 0)
        _ = pad.handle(contacts: [finger(1, 0, 30), finger(2, 40, 30)], time: 0.1)
        XCTAssertEqual(pad.handle(contacts: [finger(1, 0, 30)], time: 0.2).events, [
            .scroll(dx: 0, dy: 0, phase: .ended),
        ])
        XCTAssertEqual(pad.handle(contacts: [], time: 0.3).events, [])
    }

    func testCancelAbortsATap() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0)], time: 0)
        XCTAssertEqual(pad.handle(contacts: [], time: 0.1, cancelled: true).events, [])
    }

    func testResetReleasesADrag() {
        var pad = TrackpadInterpreter()
        _ = pad.handle(contacts: [finger(1, 0, 0)], time: 0)
        _ = pad.handle(contacts: [finger(1, 0, 0)], time: 0.28)
        XCTAssertEqual(pad.reset().events, [
            .mouseButton(.left, isDown: false, clickCount: 1),
        ])
    }
}

final class DockSwipeTrackerTests: XCTestCase {
    func testFingerRightIsNegativeSoTheDesktopFollows() {
        var tracker = DockSwipeTracker()
        let step = tracker.feed(dx: 40, dy: 0)
        XCTAssertEqual(step?.axis, .horizontal)
        XCTAssertEqual(step?.isFirst, true)
        XCTAssertEqual(step?.delta ?? 0, -40 / DockSwipeTracker.horizontalTravel, accuracy: 1e-9)
    }

    func testFingerUpIsMissionControl() {
        var tracker = DockSwipeTracker()
        let step = tracker.feed(dx: 0, dy: -40)
        XCTAssertEqual(step?.axis, .vertical)
        XCTAssertEqual(step?.delta ?? 0, -40 / DockSwipeTracker.verticalTravel, accuracy: 1e-9)
    }

    func testAnUpwardSwipeIsNotLockedSideways() {
        var tracker = DockSwipeTracker()
        XCTAssertNil(tracker.feed(dx: 6, dy: -6))
        let step = tracker.feed(dx: 2, dy: -30)
        XCTAssertEqual(step?.axis, .vertical)
        XCTAssertEqual(step?.isFirst, true)
        XCTAssertEqual(step?.delta ?? 0, -36 / DockSwipeTracker.verticalTravel, accuracy: 1e-9)
        let next = tracker.feed(dx: 1, dy: -18)
        XCTAssertEqual(next?.isFirst, false)
        XCTAssertEqual(next?.delta ?? 0, -18 / DockSwipeTracker.verticalTravel, accuracy: 1e-9)
    }

    func testPinchInIsPositive() {
        XCTAssertGreaterThan(DockSwipeTracker.pinch(separationChange: -60), 0)
        XCTAssertEqual(DockSwipeTracker.pinch(separationChange: -60), 60 / DockSwipeTracker.pinchTravel, accuracy: 1e-9)
    }
}

final class TextInputFocusTests: XCTestCase {
    func testTextRoles() {
        XCTAssertTrue(TextInputFocus.isTextInput(role: "AXTextField"))
        XCTAssertTrue(TextInputFocus.isTextInput(role: "AXTextArea"))
        XCTAssertTrue(TextInputFocus.isTextInput(role: "AXComboBox"))
        XCTAssertTrue(TextInputFocus.isTextInput(role: "AXGroup", subrole: "AXSearchField"))
        XCTAssertTrue(TextInputFocus.isTextInput(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(TextInputFocus.isTextInput(role: "AXButton"))
        XCTAssertFalse(TextInputFocus.isTextInput(role: "AXStaticText"))
        XCTAssertFalse(TextInputFocus.isTextInput(role: "AXWindow"))
    }
}
