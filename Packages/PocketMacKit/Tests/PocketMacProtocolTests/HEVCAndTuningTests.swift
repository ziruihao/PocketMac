import Foundation
import XCTest
@testable import PocketMacProtocol

final class HEVCTests: XCTestCase {
    // HEVC NAL header: forbidden_zero(1) | type(6) | layer_id(6) | tid(3).
    private func nal(type: UInt8, body: [UInt8] = [0xAA, 0xBB]) -> Data {
        Data([type << 1, 0x01] + body)
    }

    func testNALTypeParsing() {
        XCTAssertEqual(HEVC.nalType(of: nal(type: 32)), HEVC.NALType.vps)
        XCTAssertEqual(HEVC.nalType(of: nal(type: 19)), 19)
        XCTAssertNil(HEVC.nalType(of: Data()))
    }

    func testLengthPrefixedRoundTrip() throws {
        let units = [nal(type: 32), nal(type: 33, body: Array(repeating: 7, count: 300)), nal(type: 1)]
        let stream = HEVC.lengthPrefixed(units)
        XCTAssertEqual(Array(stream.prefix(4)), [0, 0, 0, 4])
        XCTAssertEqual(try HEVC.split(lengthPrefixed: stream), units)
    }

    func testSplitHandlesSlicedData() throws {
        let units = [nal(type: 1), nal(type: 1, body: [9])]
        var padded = Data([0xFF, 0xFF])
        padded.append(HEVC.lengthPrefixed(units))
        let slice = padded.subdata(in: 2..<padded.count)[...]
        XCTAssertEqual(try HEVC.split(lengthPrefixed: Data(slice)), units)
        XCTAssertEqual(try HEVC.split(lengthPrefixed: padded.dropFirst(2)), units)
    }

    func testSplitWithShortLengthPrefix() throws {
        let data = Data([0x00, 0x02, 0x40, 0x01])
        XCTAssertEqual(try HEVC.split(lengthPrefixed: data, lengthSize: 2), [Data([0x40, 0x01])])
    }

    func testSplitRejectsCorruptStreams() {
        XCTAssertThrowsError(try HEVC.split(lengthPrefixed: Data([0, 0, 0, 9, 1, 2])))
        XCTAssertThrowsError(try HEVC.split(lengthPrefixed: Data([0, 0])))
        XCTAssertThrowsError(try HEVC.split(lengthPrefixed: Data([0, 0, 0, 0])))
    }

    func testPartitionSeparatesParameterSets() {
        let vps = nal(type: 32), sps = nal(type: 33), pps = nal(type: 34), idr = nal(type: 19)
        let (sets, slices) = HEVC.partition([vps, sps, pps, idr])
        XCTAssertEqual(sets, [vps, sps, pps])
        XCTAssertEqual(slices, [idr])
        XCTAssertTrue(HEVC.isCompleteParameterSetGroup(sets))
        XCTAssertFalse(HEVC.isCompleteParameterSetGroup([vps, sps]))
    }
}

final class TuningTests: XCTestCase {
    func testBitrateBacksOffOnLossAndProbesUp() {
        var c = BitrateController(minBitrate: 2_000_000, maxBitrate: 20_000_000, initial: 10_000_000)
        XCTAssertEqual(c.ingest(framesReceived: 50, framesDropped: 10), 7_500_000)
        XCTAssertNil(c.ingest(framesReceived: 60, framesDropped: 0))
        XCTAssertNil(c.ingest(framesReceived: 60, framesDropped: 0))
        XCTAssertEqual(c.ingest(framesReceived: 60, framesDropped: 0), 8_250_000)
        XCTAssertNil(c.ingest(framesReceived: 0, framesDropped: 0), "idle screen says nothing")
    }

    func testBitrateClamps() {
        var c = BitrateController(minBitrate: 1_000, maxBitrate: 1_050, initial: 5_000)
        XCTAssertEqual(c.current, 1_050)
        XCTAssertEqual(c.ingest(framesReceived: 1, framesDropped: 9), 1_000)
        XCTAssertNil(c.ingest(framesReceived: 1, framesDropped: 9), "already at the floor")
    }

    func testPointerAccelerationGrowsWithSpeed() {
        let accel = PointerAcceleration()
        let slow = accel.apply(dx: 1, dy: 0, elapsedSeconds: 1.0 / 60)
        let fast = accel.apply(dx: 40, dy: 0, elapsedSeconds: 1.0 / 60)
        XCTAssertGreaterThan(fast.dx / 40, slow.dx / 1)
        XCTAssertLessThanOrEqual(fast.dx / 40, accel.maxGain)
        XCTAssertEqual(accel.apply(dx: 0, dy: 0, elapsedSeconds: 0.01).dx, 0)
    }

    func testStreamGeometryFitsAndKeepsEvenDimensions() {
        let fit = StreamGeometry.fit(width: 3024, height: 1964, maxWidth: 1920, maxHeight: 1920)
        XCTAssertEqual(fit.width, 1920)
        XCTAssertEqual(fit.height % 2, 0)
        XCTAssertEqual(Double(fit.width) / Double(fit.height), 3024.0 / 1964.0, accuracy: 0.01)
        let noUpscale = StreamGeometry.fit(width: 1280, height: 801, maxWidth: 4000, maxHeight: 4000)
        XCTAssertEqual(noUpscale.width, 1280)
        XCTAssertEqual(noUpscale.height, 800)
    }
}

final class KeyboardLayoutTests: XCTestCase {
    func testEveryRowHasTheSameWidth() {
        for row in KeyboardLayout.laptop {
            XCTAssertEqual(row.reduce(0) { $0 + $1.width }, KeyboardLayout.rowWidth, accuracy: 0.001,
                           "row starting with \(row.first?.id ?? "?")")
        }
    }

    func testKeyCodesAndIDsAreUnique() {
        let keys = KeyboardLayout.laptop.flatMap { $0 }
        XCTAssertEqual(Set(keys.map(\.code)).count, keys.count)
        XCTAssertEqual(Set(keys.map(\.id)).count, keys.count)
    }

    func testLayoutHasMacModifiers() {
        let modifiers = Set(KeyboardLayout.laptop.flatMap { $0 }.compactMap(\.modifier).map(\.rawValue))
        for flag in [ModifierFlags.command, .option, .control, .shift, .capsLock] {
            XCTAssertTrue(modifiers.contains(flag.rawValue))
        }
    }

    func testShiftedLabels() {
        let keys = Dictionary(uniqueKeysWithValues: KeyboardLayout.laptop.flatMap { $0 }.map { ($0.id, $0) })
        XCTAssertEqual(keys["q"]?.displayLabel(shift: true), "Q")
        XCTAssertEqual(keys["1"]?.displayLabel(shift: true), "!")
        XCTAssertEqual(keys["tab"]?.displayLabel(shift: true), "⇥")
    }
}
