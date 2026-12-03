import AppKit
import QuartzCore

/// A single moving layer carries the guides and cursor image. Moving it does
/// not rasterize the strokes or wait for the capture view's next draw pass.
class CrosshairView: NSView {
    enum Axes { case both, horizontal, vertical }

    static let coreWidth: CGFloat = 1.2
    static let haloWidth: CGFloat = 2.8

    var point: CGPoint? { didSet { if point != oldValue { moveGuides() } } }
    var frozenRect: CGRect? { didSet { if frozenRect != oldValue { updateStyleAndPosition() } } }
    var isFrozen: Bool { frozenRect != nil }
    var trackingAxes: Axes = .both { didSet { if trackingAxes != oldValue { updateStyleAndPosition() } } }
    var showsTrackingCursor = true { didSet { if showsTrackingCursor != oldValue { updateStyleAndPosition() } } }
    var exclusionRects: [CGRect] = [] { didSet { if exclusionRects != oldValue { updateMask() } } }

    private let clipLayer = CALayer()
    private let guides = CALayer()
    private let horizontal = CAShapeLayer()
    private let vertical = CAShapeLayer()
    private let cursorImage = CALayer()
    private let cutouts = CAShapeLayer()
    private let horizontalCore = CAShapeLayer()
    private let verticalCore = CAShapeLayer()

    var hasTrackingCursorImage: Bool { !cursorImage.bounds.isEmpty && cursorImage.contents != nil }

    var guideLayerForTesting: CALayer { guides }
    var cursorLayerForTesting: CALayer { cursorImage }
    var guideClipLayerForTesting: CALayer { clipLayer }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = CALayer()
        wantsLayer = true
        clipLayer.masksToBounds = true
        layer?.addSublayer(clipLayer)
        guides.anchorPoint = .zero
        guides.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        clipLayer.addSublayer(guides)
        for (outline, core) in [(horizontal, horizontalCore), (vertical, verticalCore)] {
            outline.fillColor = nil
            outline.lineWidth = Self.haloWidth
            core.fillColor = nil
            core.lineWidth = Self.coreWidth
            outline.addSublayer(core)
            guides.addSublayer(outline)
        }
        guides.addSublayer(cursorImage)
        updateScale()
        updateGeometry()
        updateStyleAndPosition()
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { updateScale() }
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? 1
        let cursor = NSCursor.crosshair
        let image = cursor.image
        let size = image.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [horizontal, vertical, horizontalCore, verticalCore, cutouts] { layer.contentsScale = scale }
        cursorImage.contentsScale = image.recommendedLayerContentsScale(scale)
        cursorImage.contents = image.layerContents(forContentsScale: cursorImage.contentsScale)
        cursorImage.bounds = CGRect(origin: .zero, size: size)
        // NSCursor.hotSpot counts down from the image's top left; our overlay
        // and its layer tree both use bottom-left view coordinates.
        if size.width > 0, size.height > 0 {
            cursorImage.anchorPoint = CGPoint(x: cursor.hotSpot.x / size.width, y: 1 - cursor.hotSpot.y / size.height)
        }
        cursorImage.position = .zero
        CATransaction.commit()
    }

    private func updateGeometry() {
        guard clipLayer.bounds != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipLayer.bounds = bounds
        clipLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Extending by one full screen on either side of the hotspot means
        // the paths remain valid wherever the cursor moves, even at an edge.
        let band = ceil(Self.haloWidth) + 2
        for (outline, core, alongX) in [(horizontal, horizontalCore, true), (vertical, verticalCore, false)] {
            let size = alongX ? CGSize(width: 2 * bounds.width, height: band) : CGSize(width: band, height: 2 * bounds.height)
            outline.bounds = CGRect(origin: .zero, size: size)
            outline.position = .zero
            core.frame = outline.bounds
            let path = CGMutablePath()
            path.move(to: alongX ? CGPoint(x: 0, y: size.height / 2) : CGPoint(x: size.width / 2, y: 0))
            path.addLine(to: alongX ? CGPoint(x: size.width, y: size.height / 2) : CGPoint(x: size.width / 2, y: size.height))
            outline.path = path
            core.path = path
        }
        updateMask()
        CATransaction.commit()
    }

    private func updateMask() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if exclusionRects.isEmpty {
            clipLayer.mask = nil
        } else {
            var visible = CGPath(rect: bounds, transform: nil)
            for rect in exclusionRects where !rect.isEmpty {
                visible = visible.subtracting(CGPath(rect: rect, transform: nil))
            }
            cutouts.frame = bounds
            cutouts.bounds = bounds
            cutouts.path = visible
            clipLayer.mask = cutouts
        }
        CATransaction.commit()
    }

    private func updateStyleAndPosition() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        horizontal.isHidden = !isFrozen && trackingAxes == .vertical
        vertical.isHidden = !isFrozen && trackingAxes == .horizontal
        cursorImage.isHidden = isFrozen || !showsTrackingCursor
        let outline = CGColor(gray: 0, alpha: isFrozen ? 0.36 : 0.34)
        let core = CGColor(gray: 1, alpha: isFrozen ? 0.90 : 0.78)
        horizontal.strokeColor = outline
        vertical.strokeColor = outline
        horizontalCore.strokeColor = core
        verticalCore.strokeColor = core
        moveGuides()
        CATransaction.commit()
    }

    private func moveGuides() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateGeometry()
        guides.isHidden = point == nil
        if let point { guides.position = Self.intersection(at: point, frozenRect: frozenRect) }
        CATransaction.commit()
    }

    private static func intersection(at point: CGPoint, frozenRect: CGRect?) -> CGPoint {
        guard let rect = frozenRect, !rect.isEmpty else { return point }
        return CGPoint(x: abs(point.x - rect.maxX) <= abs(point.x - rect.minX) ? rect.maxX : rect.minX,
                       y: abs(point.y - rect.maxY) < abs(point.y - rect.minY) ? rect.maxY : rect.minY)
    }

    static func segments(point: CGPoint, in bounds: CGRect, frozenRect: CGRect?, axes: Axes = .both) -> [(CGPoint, CGPoint)] {
        let center = intersection(at: point, frozenRect: frozenRect)
        let vertical = (CGPoint(x: center.x, y: bounds.minY), CGPoint(x: center.x, y: bounds.maxY))
        let horizontal = (CGPoint(x: bounds.minX, y: center.y), CGPoint(x: bounds.maxX, y: center.y))
        if frozenRect == nil, axes == .horizontal { return [horizontal] }
        if frozenRect == nil, axes == .vertical { return [vertical] }
        return [vertical, horizontal]
    }
}
