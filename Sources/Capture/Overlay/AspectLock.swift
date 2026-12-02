import CoreGraphics

/// iShot's number-key aspect lock. The mapping is taken verbatim from iShot's
/// localized help text (0=Free, 1=1:1 … 9=4:3), and the maths is pure so the
/// ratio can be verified without a window server.
enum AspectLock {
    /// Width ÷ height for each digit.
    static let ratios: [Int: CGFloat] = [
        1: 1.0,          // 1:1
        2: 2.0 / 3.0,    // 2:3
        3: 3.0 / 4.0,    // 3:4
        4: 4.0 / 5.0,    // 4:5
        5: 5.0 / 7.0,    // 5:7
        6: 9.0 / 16.0,   // 9:16
        7: 16.0 / 9.0,   // 16:9
        8: 3.0 / 2.0,    // 3:2
        9: 4.0 / 3.0     // 4:3
    ]

    static func ratio(for digit: Int) -> CGFloat? {
        ratios[digit]
    }

    /// Adjust the moving corner of a new box so the rectangle has `ratio`
    /// (width ÷ height) while keeping the anchor fixed and the drag direction.
    static func adjust(
        anchor: CGPoint,
        point: CGPoint,
        ratio: CGFloat
    ) -> CGPoint {
        guard ratio > 0 else { return point }
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        var width = abs(dx)
        var height = abs(dy)

        if width > height * ratio {
            height = width / ratio
        } else {
            width = height * ratio
        }

        return CGPoint(
            x: anchor.x + (dx < 0 ? -width : width),
            y: anchor.y + (dy < 0 ? -height : height)
        )
    }

    /// Resize an existing rectangle to `ratio`, anchored at its top-left corner
    /// and clamped to `bounds` without flipping.
    static func fit(
        _ rect: CGRect, ratio: CGFloat, within bounds: CGRect,
        pixelSide: CGFloat = SelectionBorderView.minimumSide
    ) -> CGRect {
        guard ratio > 0, !rect.isEmpty, !bounds.isEmpty else { return rect }
        let minWidth = max(pixelSide, pixelSide * ratio)
        let availableWidth = min(bounds.maxX - rect.minX, (bounds.maxY - rect.minY) * ratio)
        let width = min(max(minWidth, min(rect.width, availableWidth)), bounds.width, bounds.height * ratio)
        let height = width / ratio
        return CGRect(
            x: min(max(rect.minX, bounds.minX), bounds.maxX - width),
            y: min(max(rect.minY, bounds.minY), bounds.maxY - height),
            width: width, height: height
        )
    }
}
