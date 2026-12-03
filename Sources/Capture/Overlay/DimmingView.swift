import AppKit

/// Screen-space mask shared by the region and scrolling selectors.
final class DimmingView: NSView {
    nonisolated static let defaultCornerRadius: CGFloat = 0
    var selectionRect: CGRect = .zero {
        didSet {
            guard selectionRect != oldValue else { return }
            let common = selectionRect.intersection(oldValue)
            // Both holes are transparent here, including when their corners
            // are rounded. Only the exposed edges need fresh veil pixels.
            let interior = common.isEmpty ? CGRect.null : common.insetBy(dx: holeCornerRadius + 1, dy: holeCornerRadius + 1)
            for rect in [oldValue, selectionRect] where !rect.isEmpty {
                invalidate(rect.insetBy(dx: -1, dy: -1), excluding: interior)
            }
        }
    }
    var holeCornerRadius: CGFloat = defaultCornerRadius { didSet { needsDisplay = true } }
    var dimAlpha: CGFloat = 0.5 { didSet { needsDisplay = true } }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var mask: NSBezierPath {
        let path = NSBezierPath(rect: bounds)
        guard !selectionRect.isEmpty else { return path }
        let r = max(0, min(holeCornerRadius, selectionRect.width / 2, selectionRect.height / 2))
        path.append(NSBezierPath(roundedRect: selectionRect, xRadius: r, yRadius: r))
        path.windingRule = .evenOdd
        return path
    }

    func covers(_ point: CGPoint) -> Bool { mask.contains(point) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(dimAlpha).setFill()
        mask.fill()
    }
}

// Keep the perimeter as separate dirty rectangles. Unioning them also marks
// all the unchanged pixels in the middle of a large selection for repaint.
extension NSView {
    func invalidate(_ rect: CGRect, excluding interior: CGRect) {
        guard !rect.isEmpty else { return }
        let common = rect.intersection(interior)
        guard !common.isEmpty else { setNeedsDisplay(rect); return }
        let strips = [CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: common.minY - rect.minY),
                      CGRect(x: rect.minX, y: common.maxY, width: rect.width, height: rect.maxY - common.maxY),
                      CGRect(x: rect.minX, y: common.minY, width: common.minX - rect.minX, height: common.height),
                      CGRect(x: common.maxX, y: common.minY, width: rect.maxX - common.maxX, height: common.height)]
        for strip in strips where !strip.isEmpty { setNeedsDisplay(strip) }
    }
}
