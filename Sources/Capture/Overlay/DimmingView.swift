import AppKit

/// Screen-space mask shared by the region and scrolling selectors.
final class DimmingView: NSView {
    nonisolated static let defaultCornerRadius: CGFloat = 0
    var selectionRect: CGRect = .zero { didSet { if oldValue != selectionRect { needsDisplay = true } } }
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
