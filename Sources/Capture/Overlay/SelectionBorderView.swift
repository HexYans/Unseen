import AppKit

/// The eight grab points of a selection, named by their position rather than
/// by an index — the previous implementation mixed these up, which is why
/// dragging one handle sometimes resized the opposite edge.
enum BorderHandle: CaseIterable, Hashable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var movesLeftEdge: Bool {
        switch self {
        case .topLeft, .left, .bottomLeft: true
        default: false
        }
    }

    var movesRightEdge: Bool {
        switch self {
        case .topRight, .right, .bottomRight: true
        default: false
        }
    }

    var movesBottomEdge: Bool {
        switch self {
        case .bottomLeft, .bottom, .bottomRight: true
        default: false
        }
    }

    var movesTopEdge: Bool {
        switch self {
        case .topLeft, .top, .topRight: true
        default: false
        }
    }
}

/// Pixel measurements of the selection outline at 2× backing scale.
enum SelectionBorderStyle {
    static let borderColor = NSColor(srgbRed: 0.87, green: 0.87, blue: 0.87, alpha: 1)
    static let plateColor = NSColor(name: nil) { appearance in
        LightAppearance.usesLight(appearance) ? LightAppearance.glass
            : NSColor(srgbRed: 0.17, green: 0.17, blue: 0.17, alpha: 1)
    }
    static let plateInk = NSColor(name: nil) { appearance in
        LightAppearance.usesLight(appearance) ? NSColor(srgbRed: 0.18, green: 0.18, blue: 0.18, alpha: 1) : .white
    }
    static let borderWidth: CGFloat = 1

    static func strokeOutline(_ rect: CGRect, radius: CGFloat = 0) {
        // A centred stroke would paint over a one-pixel row or column.
        let outline = min(rect.width, rect.height) <= 2 * borderWidth
            ? rect.insetBy(dx: -borderWidth / 2, dy: -borderWidth / 2) : rect
        let r = min(radius, outline.width / 2, outline.height / 2)
        let path = NSBezierPath(roundedRect: outline, xRadius: r, yRadius: r)
        borderColor.setStroke()
        path.lineWidth = borderWidth
        path.stroke()
    }

    /// The edge handles remain available for resizing. The four visible grips
    /// sit outside the crop so they never obscure the pixels being selected.
    static func drawCornerGrips(_ rect: CGRect) {
        borderColor.setFill()
        let thickness: CGFloat = 4
        let length = min(18.5, min(rect.width, rect.height) / 2)
        for left in [true, false] {
            for bottom in [true, false] {
                let x = left ? rect.minX - 3.5 : rect.maxX + 3.5
                let y = bottom ? rect.minY - 3.5 : rect.maxY + 3.5
                CGRect(x: left ? x : x - length, y: bottom ? y : y - thickness,
                       width: length, height: thickness).fill()
                CGRect(x: left ? x : x - thickness, y: bottom ? y : y - length,
                       width: thickness, height: length).fill()
            }
        }
    }
}

final class SelectionBorderView: NSView {
    enum Style {
        /// Normal region selection: border + eight handles.
        case selection
        case locked
        /// Window-mode hover highlight: a tinted rectangle without handles.
        case highlight
    }

    nonisolated static let minimumSide: CGFloat = 1
    nonisolated static func minimumSide(forScale scale: CGFloat) -> CGFloat {
        minimumSide / max(1, scale)
    }

    var pixelScale: CGFloat = 1
    var pixelSide: CGFloat { Self.minimumSide(forScale: window?.backingScaleFactor ?? pixelScale) }

    static let handleRadius: CGFloat = 5
    static let handleHitRadius: CGFloat = 9

    var cornerRadius: CGFloat = 0 { didSet { needsDisplay = true } }

    var style: Style = .selection {
        didSet {
            guard style != oldValue else { return }
            needsDisplay = true
        }
    }

    private(set) var selectionRect: CGRect = .zero

    /// The handle currently being dragged, for cursor feedback and debugging.
    private(set) var activeHandle: BorderHandle?

    private enum DragMode {
        case idle
        case creating(anchor: CGPoint)
        case moving(start: CGPoint, original: CGRect)
        case resizing(handle: BorderHandle, original: CGRect)
    }

    private var dragMode: DragMode = .idle

    /// True only while the current drag is creating a brand-new box (as
    /// opposed to moving or resizing an existing one). The OCR entry point uses
    /// this to tell "user finished drawing a region" from "user nudged it".
    private(set) var isCreatingSelection = false

    /// Bounds the interaction is clamped to. Set on every `beginInteraction`.
    private var interactionBounds: CGRect = .zero

    override var isOpaque: Bool { false }

    // The overlay root owns event routing; see the type comment.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: - State

    func setSelection(_ rect: CGRect) {
        let next = rect.standardized
        guard selectionRect != next else { return }
        for outline in [selectionRect, next] where !outline.isEmpty {
            // The grips extend 3.5 points outwards. Rounded corners can
            // also put stroke pixels further inside a square corner.
            let inset = max(5, cornerRadius + SelectionBorderStyle.borderWidth)
            invalidate(outline.insetBy(dx: -5, dy: -5), excluding: outline.insetBy(dx: inset, dy: inset))
        }
        selectionRect = next
    }

    func clearSelection() {
        setSelection(.zero)
        activeHandle = nil
        dragMode = .idle
        isCreatingSelection = false
    }

    /// Resize a selection to an explicit size, keeping its **centre** fixed.
    ///
    /// This is the geometry behind the editable size chip. iShot does not
    /// document an anchor, so centre anchoring is a product choice: the box the
    /// user framed stays where they framed it, and typing a number grows/shrinks
    /// symmetrically instead of dragging one edge across the content.
    ///
    /// Fit the requested dimensions inside the display and keep at least one
    /// backing pixel on each axis. At an edge the centre can shift to fit.
    static func centeredResize(
        _ rect: CGRect, to size: CGSize, within bounds: CGRect, pixelSide: CGFloat = minimumSide
    ) -> CGRect {
        guard !bounds.isEmpty else { return .zero }
        let width = min(max(size.width, pixelSide), bounds.width)
        let height = min(max(size.height, pixelSide), bounds.height)
        let centre = CGPoint(x: rect.midX, y: rect.midY)

        var result = CGRect(
            x: centre.x - width / 2,
            y: centre.y - height / 2,
            width: width,
            height: height
        )
        if result.maxX > bounds.maxX { result.origin.x = bounds.maxX - width }
        if result.maxY > bounds.maxY { result.origin.y = bounds.maxY - height }
        if result.minX < bounds.minX { result.origin.x = bounds.minX }
        if result.minY < bounds.minY { result.origin.y = bounds.minY }
        return result.standardized
    }

    var hasSelection: Bool {
        !selectionRect.isEmpty
    }

    // MARK: - Handle geometry

    /// The one place handle positions are computed. Everything else — drawing,
    /// hit testing, cursor feedback — reads this.
    func handleCentres(for rect: CGRect) -> [(handle: BorderHandle, point: CGPoint)] {
        BorderHandle.allCases.map { handle in
            (handle, centre(of: handle, in: rect))
        }
    }

    private func centre(of handle: BorderHandle, in rect: CGRect) -> CGPoint {
        let x: CGFloat
        switch handle {
        case .topLeft, .left, .bottomLeft: x = rect.minX
        case .top, .bottom: x = rect.midX
        case .topRight, .right, .bottomRight: x = rect.maxX
        }
        let y: CGFloat
        switch handle {
        case .topLeft, .top, .topRight: y = rect.maxY
        case .left, .right: y = rect.midY
        case .bottomLeft, .bottom, .bottomRight: y = rect.minY
        }
        return CGPoint(x: x, y: y)
    }

    /// Which handle, if any, is under `point`. Nearest wins so overlapping
    /// handles on a tiny selection behave predictably.
    func handle(at point: CGPoint) -> BorderHandle? {
        guard hasSelection else { return nil }
        // Reserve the central portion for moving a narrow selection even when
        // the eight normal hit targets overlap.
        let radius = Self.handleHitRadius
        if min(selectionRect.width, selectionRect.height) <= 2 * radius {
            let interior = selectionRect.insetBy(dx: min(radius, selectionRect.width / 4),
                                                dy: min(radius, selectionRect.height / 4))
            if interior.contains(point) { return nil }
        }
        var best: (handle: BorderHandle, distance: CGFloat)?
        for (handle, centre) in handleCentres(for: selectionRect) {
            let dx = point.x - centre.x
            let dy = point.y - centre.y
            let distance = dx * dx + dy * dy
            guard distance <= Self.handleHitRadius * Self.handleHitRadius else { continue }
            if best == nil || distance < best!.distance {
                best = (handle, distance)
            }
        }
        return best?.handle
    }

    // MARK: - Interaction

    /// Begin a drag at a point in this view's coordinates.
    ///
    /// Order matters: a handle wins over "inside", and "inside" wins over
    /// "outside = start a new selection". That ordering is what makes a corner
    /// drag resize instead of moving the whole rectangle.
    func beginInteraction(at point: CGPoint, screenBounds: CGRect) {
        interactionBounds = screenBounds
        activeHandle = nil
        isCreatingSelection = false

        guard style == .selection else {
            dragMode = .idle
            return
        }

        let clamped = clampToBounds(point)

        if hasSelection {
            if let handle = handle(at: point) {
                activeHandle = handle
                dragMode = .resizing(handle: handle, original: selectionRect)
                needsDisplay = true
                return
            }
            if selectionRect.contains(clamped) {
                dragMode = .moving(start: clamped, original: selectionRect)
                return
            }
        }

        // Outside the selection (or no selection yet) always means a new box,
        // even when a stale selection is still on screen.
        dragMode = .creating(anchor: clamped)
        isCreatingSelection = true
        setSelection(CGRect(origin: clamped, size: .zero))
    }

    func continueInteraction(to point: CGPoint) {
        let clamped = clampToBounds(point)

        switch dragMode {
        case .creating(let anchor):
            setSelection(creationRect(from: anchor, to: clamped))
        case .moving(let start, let original):
            setSelection(movedRect(original, from: start, to: clamped))
        case .resizing(let handle, let original):
            setSelection(resizedRect(original, handle: handle, to: clamped))
        case .idle:
            break
        }
    }

    func endInteraction(at point: CGPoint) {
        continueInteraction(to: point)
        dragMode = .idle
        activeHandle = nil
        isCreatingSelection = false
        needsDisplay = true
    }

    /// Read the moving edges from the actual crop, after any minimum-size or screen bounds were applied.
    func guidePoint(at pointer: CGPoint) -> CGPoint {
        guard hasSelection else { return pointer }
        let rect = selectionRect
        switch dragMode {
        case .creating(let anchor):
            return CGPoint(x: pointer.x < anchor.x ? rect.minX : rect.maxX,
                           y: pointer.y < anchor.y ? rect.minY : rect.maxY)
        case .resizing(let handle, _):
            var point = pointer
            if handle.movesLeftEdge { point.x = rect.minX }
            if handle.movesRightEdge { point.x = rect.maxX }
            if handle.movesBottomEdge { point.y = rect.minY }
            if handle.movesTopEdge { point.y = rect.maxY }
            return point
        case .idle, .moving:
            return pointer
        }
    }

    /// Exposed for the synthetic-event self test: the whole gesture at once.
    func performDrag(from start: CGPoint, to end: CGPoint, in screenBounds: CGRect) {
        beginInteraction(at: start, screenBounds: screenBounds)
        continueInteraction(to: end)
        endInteraction(at: end)
    }

    // MARK: - Drag maths

    private func movedRect(_ original: CGRect, from start: CGPoint, to point: CGPoint) -> CGRect {
        var rect = original
        rect.origin.x += point.x - start.x
        rect.origin.y += point.y - start.y
        // Keep the *whole* rectangle on screen without changing its size.
        let maxX = max(interactionBounds.minX, interactionBounds.maxX - rect.width)
        let maxY = max(interactionBounds.minY, interactionBounds.maxY - rect.height)
        rect.origin.x = min(max(rect.origin.x, interactionBounds.minX), maxX)
        rect.origin.y = min(max(rect.origin.y, interactionBounds.minY), maxY)
        return rect
    }

    private func resizedRect(_ original: CGRect, handle: BorderHandle, to point: CGPoint) -> CGRect {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        // Edge handles only touch one axis. `min`/`max` clamp the moving edge
        // against the opposite edge, so overshooting stops at one pixel instead
        // of swapping the two edges (the old "selection flips inside out" bug).
        if handle.movesLeftEdge {
            minX = max(interactionBounds.minX, min(point.x, maxX - pixelSide))
        }
        if handle.movesRightEdge {
            maxX = min(interactionBounds.maxX, max(point.x, minX + pixelSide))
        }
        if handle.movesBottomEdge {
            minY = max(interactionBounds.minY, min(point.y, maxY - pixelSide))
        }
        if handle.movesTopEdge {
            maxY = min(interactionBounds.maxY, max(point.y, minY + pixelSide))
        }

        return CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        ).standardized
    }

    private func creationRect(from anchor: CGPoint, to point: CGPoint) -> CGRect {
        guard anchor != point, !interactionBounds.isEmpty else { return .zero }
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        let width = min(interactionBounds.width, max(abs(dx), pixelSide))
        let height = min(interactionBounds.height, max(abs(dy), pixelSide))
        let x = dx < 0 ? anchor.x - width : anchor.x
        let y = dy < 0 ? anchor.y - height : anchor.y
        return CGRect(
            x: min(max(x, interactionBounds.minX), interactionBounds.maxX - width),
            y: min(max(y, interactionBounds.minY), interactionBounds.maxY - height),
            width: width, height: height
        )
    }

    private func clampToBounds(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, interactionBounds.minX), interactionBounds.maxX),
            y: min(max(point.y, interactionBounds.minY), interactionBounds.maxY)
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard hasSelection else { return }
        SelectionBorderStyle.strokeOutline(selectionRect, radius: cornerRadius)
        if style == .selection { SelectionBorderStyle.drawCornerGrips(selectionRect) }
    }
}
