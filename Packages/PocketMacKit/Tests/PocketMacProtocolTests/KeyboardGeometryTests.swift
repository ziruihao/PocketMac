import XCTest
@testable import PocketMacProtocol

final class KeyboardGeometryTests: XCTestCase {
    private let geometry = KeyboardGeometry(width: 382, height: 240, spacing: 4)

    func testEveryRowSpansTheFullWidth() {
        for row in geometry.frames {
            XCTAssertEqual(row.first?.x ?? -1, 0, accuracy: 0.001)
            XCTAssertEqual(row.last?.maxX ?? -1, 382, accuracy: 0.001)
        }
        XCTAssertEqual(geometry.frames.last?.first?.maxY ?? -1, 240, accuracy: 0.001)
    }

    func testKeyCentersHitThemselves() {
        for (r, row) in geometry.rows.enumerated() {
            for (c, key) in row.enumerated() {
                let f = geometry.frames[r][c]
                XCTAssertEqual(geometry.key(atX: f.midX, y: f.midY)?.id, key.id)
            }
        }
    }

    func testGapsResolveToAnAdjacentKey() {
        let q = geometry.frame(forKeyID: "q")!
        let w = geometry.frame(forKeyID: "w")!
        XCTAssertEqual(geometry.key(atX: q.maxX + 1, y: q.midY)?.id, "q")
        XCTAssertEqual(geometry.key(atX: w.x - 1, y: q.midY)?.id, "w")

        let a = geometry.frame(forKeyID: "a")!
        XCTAssertNotNil(geometry.key(atX: a.midX, y: a.y - 1))
    }

    func testSwipeUpOnAKeyDismissesTheKeyboard() {
        XCTAssertTrue(KeyboardDismissGesture.isSwipeUp(dx: 0, dy: -40))
        XCTAssertTrue(KeyboardDismissGesture.isSwipeUp(dx: 20, dy: -40))
        XCTAssertFalse(KeyboardDismissGesture.isSwipeUp(dx: 0, dy: -20))
        XCTAssertFalse(KeyboardDismissGesture.isSwipeUp(dx: 50, dy: -40))
        XCTAssertFalse(KeyboardDismissGesture.isSwipeUp(dx: 0, dy: 40))
    }

    func testNaturalHeightKeepsKeysRoughlySquare() {
        let width = 382.0
        let spacing = 4.0
        let height = KeyboardLayout.naturalHeight(width: width, spacing: spacing)
        let geometry = KeyboardGeometry(width: width, height: height, spacing: spacing)
        let letter = geometry.frame(forKeyID: "a")!
        XCTAssertEqual(letter.height, letter.width, accuracy: 0.5)
        XCTAssertLessThan(height, width * 0.5)
    }

    func testEdgesClampAndFarOutsideMisses() {
        XCTAssertEqual(geometry.key(atX: -2, y: 1)?.id, "esc")
        XCTAssertEqual(geometry.key(atX: 384, y: 239)?.id, "right")
        XCTAssertNil(geometry.key(atX: -20, y: 10))
        XCTAssertNil(geometry.key(atX: 10, y: 300))
    }

    func testCharacterKeysGetPreviews() {
        let keys = Dictionary(uniqueKeysWithValues: KeyboardLayout.laptop.flatMap { $0 }.map { ($0.id, $0) })
        for id in ["q", "1", "/", "`", "\\"] { XCTAssertTrue(keys[id]!.isCharacterKey, id) }
        for id in ["esc", "space", "shift-left", "command-left", "left", "return", "delete", "caps"] {
            XCTAssertFalse(keys[id]!.isCharacterKey, id)
        }
    }
}
