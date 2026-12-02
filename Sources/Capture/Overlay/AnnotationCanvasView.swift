import AppKit

/// Draws annotations for the overlay. It owns no gestures and no toolbar: the
/// overlay root routes already-converted local points into its `selectionRect`
/// / `annotations` / `draft` state.
///
/// The canvas is inserted **below** `SelectionBorderView` so the eight handles
/// always stay grabbable, and it is not hit-testable for the same reason the
/// veil is not — the root is the event router.
@MainActor
final class AnnotationCanvasView: NSView {
    /// Selection in this view's coordinates. Annotations are normalised to it,
    /// so changing the rect rescales them automatically.
    var selectionRect: CGRect = .zero {
        didSet {
            guard selectionRect != oldValue else { return }
            needsDisplay = true
        }
    }

    /// Committed annotations.
    var annotations: [Annotation] = [] {
        didSet { needsDisplay = true }
    }

    /// The stroke currently being dragged, drawn on top of the committed ones.
    var draft: Annotation? {
        didSet { needsDisplay = true }
    }

    /// Full-screen snapshot taken when the overlay opened. Only `.mosaic`
    /// samples it; every other annotation is pure vector. `nil` means the
    /// snapshot failed, and the canvas covers the redaction with an opaque fill.
    var mosaicBaseImage: CGImage? {
        didSet { needsDisplay = true }
    }

    /// The frozen viewport of a completed scroll capture fills the selection.
    var selectionImage: CGImage? {
        didSet { if selectionImage !== oldValue { needsDisplay = true } }
    }

    /// A region-only fallback from a failed export can be reused at the same selection.
    var recoveredRegion: (rect: CGRect, image: CGImage)? {
        didSet { needsDisplay = true }
    }

    /// Original document and the rows currently being edited in the viewport.
    var scrollDocument: (image: CGImage, rows: Range<Int>)? {
        didSet { needsDisplay = true }
    }

    /// Snapshot pixels per overlay point (`2×2` on Retina). Computed from the
    /// image and screen sizes, not assumed, because scaled displays can differ.
    var mosaicImageScale: CGSize = .zero {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: - Coordinate conversion (single source of truth)

    /// View point → normalised (0…1, top-left origin), clamped to the selection.
    static func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        guard rect.width > 0, rect.height > 0 else { return .zero }
        return CGPoint(
            x: min(max((point.x - rect.minX) / rect.width, 0), 1),
            y: min(max((rect.maxY - point.y) / rect.height, 0), 1)
        )
    }

    /// Normalised point → view point. The y flip lives here and nowhere else.
    static func viewPoint(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: rect.minX + point.x * rect.width,
            y: rect.maxY - point.y * rect.height
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard selectionRect.width >= 1, selectionRect.height >= 1 else { return }
        guard !annotations.isEmpty || draft != nil, let context = NSGraphicsContext.current?.cgContext else { return }

        // NSView is bottom-left origin. Move to the selection's top-left and
        // flip, which gives the renderer the y-down space it expects.
        context.saveGState()
        context.clip(to: selectionRect)
        context.translateBy(x: selectionRect.minX, y: selectionRect.maxY)
        context.scaleBy(x: 1, y: -1)

        var all = annotations
        let renderSize: CGSize
        let mosaic: MosaicSource?
        if let (image, rows) = scrollDocument, !rows.isEmpty {
            let rowsPerPoint = CGFloat(rows.count) / selectionRect.height
            let offset = CGFloat(rows.lowerBound) / CGFloat(rows.count)
            if let draft { all.append(draft.mappingY(offset: offset)) }
            let ratio = CGFloat(rows.count) / CGFloat(image.height)
            all = all.map { $0.mappingY(scale: ratio) }
            renderSize = CGSize(width: selectionRect.width, height: CGFloat(image.height) / rowsPerPoint)
            context.translateBy(x: 0, y: -CGFloat(rows.lowerBound) / rowsPerPoint)
            mosaic = MosaicSource.flattening(image: image, scale: CGFloat(image.width) / selectionRect.width)
        } else {
            if let draft { all.append(draft) }
            renderSize = selectionRect.size
            if let recoveredRegion, recoveredRegion.rect == selectionRect {
                mosaic = MosaicSource.flattening(image: recoveredRegion.image,
                                                 scale: CGFloat(recoveredRegion.image.width) / selectionRect.width)
            } else {
                mosaic = mosaicBaseImage.map { image in
                    MosaicSource.overlay(image: image, viewSize: bounds.size,
                                         imageScale: mosaicImageScale, selection: selectionRect)
                }
            }
        }
        AnnotationRenderer.draw(
            all,
            in: context,
            renderSize: renderSize,
            scale: 1,
            highlighterBlendMode: .normal,
            mosaic: mosaic
        )
        context.restoreGState()
    }
}
