import Foundation
import XCTest
@testable import PocketMacProtocol

final class VideoFramingTests: XCTestCase {
    private func frame(_ id: UInt32, key: Bool = false, size: Int = 3000) -> EncodedFrame {
        EncodedFrame(frameID: id, isKeyframe: key, timestampMicros: UInt64(id) * 16_667,
                     data: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &+ Int(id)) }))
    }

    private func deliver(_ f: EncodedFrame, to r: FrameReassembler, order: [Int]? = nil) -> FrameReassembler.Result {
        let fragments = VideoFragmenter.fragment(f, maxPayloadSize: 1000)
        var last: FrameReassembler.Result = .pending
        for i in order ?? Array(fragments.indices) {
            last = r.insert(fragments[i], arrivalMicros: 0)
        }
        return last
    }

    func testFragmentationSplitsAndCountsCorrectly() {
        let f = frame(1, size: 2500)
        let fragments = VideoFragmenter.fragment(f, maxPayloadSize: 1000)
        XCTAssertEqual(fragments.map(\.payload.count), [1000, 1000, 500])
        XCTAssertTrue(fragments.allSatisfy { $0.count == 3 && $0.frameID == 1 })
        XCTAssertEqual(fragments.map(\.index), [0, 1, 2])
    }

    func testEmptyFrameStillProducesOneFragment() {
        XCTAssertEqual(VideoFragmenter.fragment(frame(1, size: 0)).count, 1)
    }

    func testReassemblesOutOfOrderFragments() {
        let r = FrameReassembler()
        let f = frame(1, key: true)
        XCTAssertEqual(deliver(f, to: r, order: [2, 0, 1]), .frame(f))
        XCTAssertEqual(r.framesCompleted, 1)
    }

    func testDuplicateFragmentsAreIgnored() {
        let r = FrameReassembler()
        let fragments = VideoFragmenter.fragment(frame(1, key: true), maxPayloadSize: 1000)
        XCTAssertEqual(r.insert(fragments[0], arrivalMicros: 0), .pending)
        XCTAssertEqual(r.insert(fragments[0], arrivalMicros: 0), .ignored)
    }

    func testDropsDeltaFramesUntilFirstKeyframe() {
        let r = FrameReassembler()
        XCTAssertEqual(deliver(frame(1), to: r), .needsKeyframe)
        let key = frame(2, key: true)
        XCTAssertEqual(deliver(key, to: r), .frame(key))
        let delta = frame(3)
        XCTAssertEqual(deliver(delta, to: r), .frame(delta))
    }

    func testGapRequiresKeyframeAndRecovers() {
        let r = FrameReassembler()
        _ = deliver(frame(1, key: true), to: r)
        // Frame 2 is lost entirely.
        XCTAssertEqual(deliver(frame(3), to: r), .needsKeyframe)
        XCTAssertEqual(deliver(frame(4), to: r), .needsKeyframe, "stay blocked until a keyframe")
        let key = frame(5, key: true)
        XCTAssertEqual(deliver(key, to: r), .frame(key))
        XCTAssertFalse(r.awaitingKeyframe)
    }

    func testPartiallyReceivedOlderFrameCountsAsDropped() {
        let r = FrameReassembler()
        _ = deliver(frame(1, key: true), to: r)
        let partial = VideoFragmenter.fragment(frame(2), maxPayloadSize: 1000)
        XCTAssertEqual(r.insert(partial[0], arrivalMicros: 0), .pending)
        XCTAssertEqual(deliver(frame(3), to: r), .needsKeyframe)
        XCTAssertEqual(r.framesDropped, 2)
        // Late fragments for the abandoned frame are stale.
        XCTAssertEqual(r.insert(partial[1], arrivalMicros: 0), .ignored)
    }

    func testStalePendingFrameExpires() {
        let r = FrameReassembler()
        _ = deliver(frame(1, key: true), to: r)
        let partial = VideoFragmenter.fragment(frame(2), maxPayloadSize: 1000)
        _ = r.insert(partial[0], arrivalMicros: 1_000)
        XCTAssertFalse(r.expireStale(nowMicros: 50_000, timeoutMicros: 100_000))
        XCTAssertTrue(r.expireStale(nowMicros: 200_000, timeoutMicros: 100_000))
        XCTAssertTrue(r.awaitingKeyframe)
    }

    func testFrameIDWraparound() {
        let r = FrameReassembler()
        let a = frame(UInt32.max, key: true)
        XCTAssertEqual(deliver(a, to: r), .frame(a))
        let b = frame(0)
        XCTAssertEqual(deliver(b, to: r), .frame(b))
    }

    func testPendingOverflowEvictsOldest() {
        let r = FrameReassembler(maxPendingFrames: 2)
        _ = deliver(frame(1, key: true), to: r)
        for id in UInt32(2)...4 {
            _ = r.insert(VideoFragmenter.fragment(frame(id), maxPayloadSize: 1000)[0], arrivalMicros: 0)
        }
        XCTAssertEqual(r.framesDropped, 1)
        XCTAssertTrue(r.awaitingKeyframe)
    }

    func testSequenceNumberComparison() {
        XCTAssertTrue(SequenceNumber.isNewer(2, than: 1))
        XCTAssertFalse(SequenceNumber.isNewer(1, than: 2))
        XCTAssertFalse(SequenceNumber.isNewer(5, than: 5))
        XCTAssertTrue(SequenceNumber.isNewer(0, than: .max))
    }
}
