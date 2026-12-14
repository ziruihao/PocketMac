import XCTest
import PocketMacProtocol

final class ScrollMomentumTests: XCTestCase {
    private func flick(lift: Double = 0.085) -> ScrollMomentum {
        var glide = ScrollMomentum()
        for i in 0...8 {
            glide.sample(dx: 0, dy: -10, time: Double(i) / 100)
        }
        glide.release(time: lift)
        return glide
    }

    func testPauseAndSlowDragDoNotCoast() {
        XCTAssertFalse(flick(lift: 0.18).running)
        var glide = ScrollMomentum()
        glide.sample(dx: 4, dy: 0, time: 0)
        glide.sample(dx: 1, dy: 0, time: 0.03)
        glide.release(time: 0.04)
        XCTAssertFalse(glide.running)
    }

    func testTouchStopsOnce() {
        var glide = flick()
        XCTAssertNotNil(glide.frame(time: 0.1))
        XCTAssertEqual(glide.stop(), .scroll(dx: 0, dy: 0, phase: .momentumEnded))
        XCTAssertNil(glide.stop())
        XCTAssertNil(glide.frame(time: 0.12))
    }

    func testDistanceAndPhases() {
        func distance(hz: Int) -> Float {
            var glide = flick()
            var phases: [ScrollPhase] = []
            var total: Float = 0
            for frame in 1...(2 * hz) {
                let time = 0.085 + Double(frame) / Double(hz)
                if case let .scroll(dx, dy, phase) = glide.frame(time: time) {
                    XCTAssertEqual(dx, 0)
                    XCTAssertLessThanOrEqual(dy, 0)
                    total -= dy
                    phases.append(phase)
                }
            }
            XCTAssertFalse(glide.running)
            XCTAssertEqual(phases.first, .momentumBegan)
            XCTAssertEqual(phases.last, .momentumEnded)
            XCTAssertTrue(phases.dropFirst().dropLast().allSatisfy { $0 == .momentumChanged })
            XCTAssertGreaterThan(total, 150)
            return total
        }
        XCTAssertEqual(distance(hz: 60), distance(hz: 120), accuracy: 1)
    }
}
