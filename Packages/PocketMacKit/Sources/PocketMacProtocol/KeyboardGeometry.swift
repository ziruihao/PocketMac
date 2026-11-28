/// Axis-aligned rectangle in points, independent of CoreGraphics so the
/// keyboard geometry can be tested on any platform.
public struct KeyRect: Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

/// Lays out `KeyboardLayout` rows in a given size and maps touch points to
/// keys. Gaps between keys belong to the nearest key, so a fast, slightly
/// off-target tap still lands on something.
public struct KeyboardGeometry {
    public let rows: [[KeySpec]]
    public let spacing: Double
    public let width: Double
    public let height: Double
    /// Frames in row-major order, parallel to `rows`.
    public let frames: [[KeyRect]]

    public init(rows: [[KeySpec]] = KeyboardLayout.laptop, width: Double, height: Double, spacing: Double) {
        self.rows = rows
        self.spacing = spacing
        self.width = width
        self.height = height

        let rowCount = Double(max(rows.count, 1))
        let rowHeight = max((height - spacing * (rowCount - 1)) / rowCount, 1)
        frames = rows.enumerated().map { rowIndex, row in
            let units = row.reduce(0) { $0 + $1.width }
            let available = width - spacing * Double(max(row.count - 1, 0))
            let y = Double(rowIndex) * (rowHeight + spacing)
            var x = 0.0
            return row.map { key in
                let w = max(available * key.width / max(units, 1), 1)
                defer { x += w + spacing }
                return KeyRect(x: x, y: y, width: w, height: rowHeight)
            }
        }
    }

    public func frame(forKeyID id: String) -> KeyRect? {
        for (r, row) in rows.enumerated() {
            if let c = row.firstIndex(where: { $0.id == id }) { return frames[r][c] }
        }
        return nil
    }

    /// The key under a point, or nil when the point is more than one gap
    /// outside the keyboard.
    public func key(atX x: Double, y: Double) -> KeySpec? {
        guard !rows.isEmpty,
              x >= -spacing, x <= width + spacing,
              y >= -spacing, y <= height + spacing else { return nil }

        let rowIndex = frames.firstIndex { y < ($0.first?.maxY ?? 0) + spacing / 2 } ?? frames.count - 1
        let rowFrames = frames[rowIndex]
        guard !rowFrames.isEmpty else { return nil }
        let column = rowFrames.firstIndex { x < $0.maxX + spacing / 2 } ?? rowFrames.count - 1
        return rows[rowIndex][column]
    }
}

/// A key press that then moves up dismisses the on-screen keyboard.
/// `dy` grows toward the bottom of the phone.
public enum KeyboardDismissGesture {
    /// Upward travel, in points, before a press becomes a dismiss.
    public static let minimumUpwardTravel = 36.0

    public static func isSwipeUp(dx: Double, dy: Double) -> Bool {
        dy <= -minimumUpwardTravel && abs(dy) > abs(dx)
    }
}
